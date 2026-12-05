;;; widgetry-gpu.el --- Widgets drawn by GPU shader surfaces -*- lexical-binding: t; -*-

;; This is free and unencumbered software released into the public domain.

;;; Commentary:

;; On an Emacs with `neomacs-surface' (Neomacs), every widget kind (buttons of each
;; confirm kind, links, secrets, text fields, chips, checks, selectors, toggles,
;; sliders, vectors and meters) can draw through a shader surface instead of a
;; fresh SVG per frame.  The SVG of the widget at rest (no hover, press or fill) is
;; the surface's texture; the hover, the press, the hold and drag fills and the
;; armed outline are uniforms the shader mixes over it.  A new value is a new
;; texture, made once per change.  So a moving widget costs a uniform
;; write per step, and an idle one nothing: no timer of its own, no image.
;;
;; Everything else stays as it is: the buffer text, the overlay, its keymap and
;; the widget's own state and timers; hit-testing reads the overlay, never pixels
;; of the surface.  Set `widgetry-gpu' non-nil to use it; with it nil, or for any
;; other widget or state (a spinner, a wrapped row of chips), the
;; SVG or text drawing of `widgetry-display' runs unchanged.

;;; Code:

(require 'widgetry-core)
(require 'cl-lib)
(require 'widgetry-button)
(require 'widgetry-chips)
(require 'widgetry-buttons)
(require 'widgetry-link)
(require 'widgetry-secret)
(require 'widgetry-text)
(require 'widgetry-vector)
(require 'widgetry-meter)

(declare-function neomacs-surface-create "neomacs-surface")
(declare-function neomacs-surface-set-uniform "neomacs-surface")
(declare-function neomacs-surface-destroy "neomacs-surface")

(defvar widgetry-gpu (fboundp (quote neomacs-surface-create))
  "Non-nil to draw `widgetry-gpu-kinds' by shader surfaces; on with Neomacs.")

(defconst widgetry-gpu-kinds
  '((widgetry-button . widgetry-gpu--button)
    (widgetry-link . widgetry-gpu--button)
    (widgetry-secret . widgetry-gpu--button)
    (widgetry-text . widgetry-gpu--button)
    (widgetry-toggle . widgetry-gpu--plain)
    (widgetry-slider . widgetry-gpu--plain)
    (widgetry-slider-x . widgetry-gpu--plain)
    (widgetry-slider-y . widgetry-gpu--plain)
    (widgetry-slider-z . widgetry-gpu--plain)
    (widgetry-meter . widgetry-gpu--plain)
    (widgetry-selector . widgetry-gpu--selector)
    (widgetry-chips . widgetry-gpu--chips)
    (widgetry-check . widgetry-gpu--chips)
    (widgetry-buttons . widgetry-gpu--buttons)
    (widgetry-buttons-segment . widgetry-gpu--segment))
  "Widget types drawn on the GPU, each with its function of the widget giving
its state as a plist (`:parts' at rest, `:hover', `:span', `:press', `:fill',
`:ready', `:fill-colour'), or nil to draw it as usual for now.")

;;;; State of each kind

(defun widgetry-gpu--at-rest (widget owner thunk)
  "Call THUNK with WIDGET unpressed, unfilled and unlit (OWNER holds its hover)."
  (let ((saved (mapcar (lambda (k) (cons k (widget-get widget k)))
                       '(:pressed :glow :ready :flash :motion :focus)))
        (fill (widget-get widget :fill))
        (hover (widget-get owner :hover-alist)))
    (unwind-protect
        (progn (dolist (k '(:pressed :glow :ready :flash :motion :focus)) (widget-put widget k nil))
               (when fill (widget-put widget :fill 0.0))
               (widget-put owner :hover-alist nil)
               (funcall thunk))
      (pcase-dolist (`(,k . ,v) saved) (widget-put widget k v))
      (when fill (widget-put widget :fill fill))
      (widget-put owner :hover-alist hover))))

(defun widgetry-gpu--drag (widget)
  "The signed fill of a drag button WIDGET (below 0 from the right), its hover hint
included, as `widgetry-button--parts' draws it."
  (let ((fill (or (widget-get widget :fill) 0.0)))
    (if (and (zerop fill) (eq (widgetry-button--style widget) 'motion))
        (- (* 0.3 (sin (* float-pi (or (widget-get widget :motion) 0.0)))))
      fill)))

(defun widgetry-gpu--button (widget)
  "A button of any kind: hover, press, hold or drag fill and armed are uniforms."
  (let ((kind (widgetry-button--kind widget))
        (owner (or (widget-get widget :group) widget))
        (fill-face (widget-get widget :fill-face)))
    (unless (or (eq (widget-get widget :status) 'pending)
                (widget-get widget :disabled) (widgetry-inert-p widget))
      (widget-put widget :drawn-state (widgetry-button--state widget))
      (list :parts (let ((widgetry-button--as-active t))
                     (widgetry-gpu--at-rest
                      widget owner (lambda () (funcall (widget-get widget :parts) widget))))
            :border (widgetry-gpu--border widget)
            :hover (if (widgetry-gpu--inactive-p widget) 0.0
                     (widgetry-hover-phase owner (if (widget-get widget :group) widget t)))
            :press (if (or (widget-get widget :pressed) (widget-get widget :flash)) 1.0 0.0)
            :fill (if (eq kind 'hold) (or (car (widget-get widget :glow)) 0.0) 0.0)
            :drag (if (eq kind 'drag) (widgetry-gpu--drag widget) 0.0)
            :ready (if (widget-get widget :ready) 1.0 0.0)
            :ripple (widgetry-gpu--ripple widget)
            :fill-colour (or (and (facep fill-face) (face-background fill-face nil t))
                             (widgetry-theme-colour 'error))))))

(defun widgetry-gpu--inactive-p (widget)
  "Non-nil when WIDGET is a button in a window that is not focused."
  (let ((widgetry-button--as-active nil))
    (not (widgetry-button-active-p widget))))

(defun widgetry-gpu--border (widget)
  "The alpha, 0.0 to 1.0, of WIDGET's focus border, easing toward its target a
step per call.  Focus is this one uniform, never another texture and never the
text colour; while it moves, a short timer draws the next step, and an idle
widget has none."
  (let* ((target (if (or widgetry-no-keyboard (widgetry-gpu--inactive-p widget)) 0.0 1.0))
         (dim (or (widget-get widget :border-alpha) target))
         (next (cond ((< (abs (- target dim)) 0.01) target)
                     ((< dim target) (min target (+ dim 0.2)))
                     (t (max target (- dim 0.2))))))
    (widget-put widget :border-alpha next)
    (unless (= next target)
      ;; Bare timers in this file: widgetry stands alone (no neomoon-sched) and they step an animation
      (run-with-timer 0.03 nil
                      (lambda ()
                        (let ((holder (widgetry-gpu--holder widget)))
                          (when-let* ((overlay (widget-get holder :widgetry-overlay))
                                      ((overlay-buffer overlay)))
                            (widgetry-redraw holder))))))
    next))

(defconst widgetry-gpu-ripple-time 0.3
  "Seconds the ripple of a pressed button takes to spread and fade.")

(defun widgetry-gpu--ripple (widget)
  "(X Y PROGRESS) of WIDGET's ripple, shares of its width and height, or nil.
The flash's own frames redraw it, so it needs no timer of its own."
  (when-let* ((ripple (widget-get widget :ripple))
              (p (/ (- (float-time) (nth 2 ripple)) widgetry-gpu-ripple-time))
              ((< p 1.0)))
    (list (nth 0 ripple) (nth 1 ripple) p)))

(defun widgetry-gpu--plain (widget)
  "A widget lit as a whole (a toggle): its own parts, the hover a uniform."
  (unless (widget-get widget :flash)
    (list :parts (funcall (widget-get widget :parts) widget)
          :hover (widgetry-hover-phase widget))))

(defun widgetry-gpu--selector (widget)
  "A selector: as `widgetry-gpu--plain', but drawn as usual while dragged."
  (when (zerop (or (widget-get widget :fill) 0.0))
    (widgetry-gpu--plain widget)))

(defun widgetry-gpu--span (parts from to frame)
  "The share (X0 . X1) of the image of PARTS that their text FROM..TO covers."
  (let* ((cells (mapcar (lambda (p) (widgetry--cells (car p) frame)) parts))
         (total (float (max 1 (apply #'+ cells))))
         (at (lambda (offset)
               (cl-loop with x = 0.0
                        for part in parts for n in cells
                        for size = (length (car part))
                        when (<= offset size)
                        return (+ x (* n (/ offset (float (max 1 size)))))
                        do (setq x (+ x n) offset (- offset size))
                        finally return x))))
    (cons (/ (funcall at from) total) (/ (funcall at to) total))))

(defun widgetry-gpu--chips (widget)
  "Chips: the lit chip's span and phase are uniforms; a wrapped row draws as usual."
  (let* ((parts (widgetry-gpu--at-rest
                 widget widget (lambda () (funcall (widget-get widget :parts) widget))))
         (lit (car (sort (copy-sequence (widget-get widget :hover-alist))
                         (lambda (a b) (> (cdr a) (cdr b)))))))
    (unless (seq-some (lambda (p) (plist-get (nth 4 p) :break)) parts)
      (list :parts parts
            :hover (if lit (cdr lit) 0.0)
            :span (when (integerp (car lit))
                    (let ((start (nth (car lit) (widgetry-chips--starts widget)))
                          (choice (nth (car lit) (widget-get widget :choices))))
                      (widgetry-gpu--span parts start
                                          (+ start (length (widgetry-chips--label widget choice)))
                                          (widgetry--frame (current-buffer)))))))))

;; A button row is one image: the row and its segments share one surface,
;; the lit segment's span a uniform.

(defun widgetry-gpu--segment (segment)
  "A segment of a button row: as `widgetry-gpu--button', lit over its own span."
  (when-let* ((state (widgetry-gpu--button segment)))
    (let* ((group (widget-get segment :group))
           (widths (widgetry-buttons--widths group))
           (index (cl-position segment (widget-get group :segments)))
           (start (apply #'+ (seq-take widths index))))
      (plist-put state :span
                 (widgetry-gpu--span (plist-get state :parts) start (+ start (nth index widths))
                                     (widgetry--frame (current-buffer)))))))

(defun widgetry-gpu--buttons (group)
  "A button row: drawn as its lit segment, else its first, would be."
  (when-let* ((segments (widget-get group :segments)))
    (widgetry-gpu--segment
     (or (car (car (sort (seq-filter (lambda (h) (memq (car h) segments))
                                     (copy-sequence (widget-get group :hover-alist)))
                         (lambda (a b) (> (cdr a) (cdr b))))))
         (car segments)))))

(defun widgetry-gpu--holder (widget)
  "The widget keeping the surface of WIDGET: its row, for a row's segment."
  (if (eq (car widget) 'widgetry-buttons-segment) (widget-get widget :group) widget))

;;;; The shader

(defconst widgetry-gpu--shader "
fn sdbox(p: vec2<f32>, b: vec2<f32>, r: f32) -> f32 {
  let q = abs(p) - b + vec2<f32>(r);
  return length(max(q, vec2<f32>(0.0))) + min(max(q.x, q.y), 0.0) - r;
}
fn mainImage(fragCoord: vec2<f32>) -> vec4<f32> {
  let res = u.iResolution.xy;
  let z = u.iResolution.z;
  let uv = vec2<f32>(fragCoord.x / res.x, 1.0 - fragCoord.y / res.y);
  let s = u_s();
  let lift = s.x * z;
  let base = textureSample(iChannel0, iChannel0Sampler,
                           vec2<f32>(uv.x, uv.y + lift / res.y));
  let under = textureSample(iChannel0, iChannel0Sampler, uv).a;
  let span = u_r();
  var col = base.rgb;
  let lit = step(span.x, uv.x) * step(uv.x, span.y);
  col = mix(col, cfg(), 0.18 * s.x * lit);
  col = mix(col, caccent(), 0.28 * s.y);
  if (uv.x < s.z) {
    col = mix(col, cfill(), 0.10);
    if (fragCoord.y < max(2.0 * z, round(0.12 * res.y))) { col = cfill(); }
  }
  if (span.z != 0.0) {
    let edge = select(1.0 + span.z, span.z, span.z > 0.0) * res.x;
    let inside = select(step(edge, fragCoord.x), step(fragCoord.x, edge), span.z > 0.0);
    col = mix(col, cfill(), 0.55 * inside);
    col = mix(col, cfg(), 0.5 * (1.0 - smoothstep(0.0, 1.5 * z, abs(fragCoord.x - edge))));
  }
  let d = sdbox(fragCoord - res * 0.5, res * 0.5 - vec2<f32>(0.75 * z), RADIUS * z);
  col = mix(col, cfill(), s.w * (1.0 - smoothstep(0.0, 1.5 * z, abs(d))));
  let w = u_w();
  if (w.z > 0.0) {
    let far = length(max(w.xy * res, res - w.xy * res));
    let dist = length(fragCoord - w.xy * res);
    let edge = 1.0 - smoothstep(w.z * far - 1.5 * z, w.z * far, dist);
    col = mix(col, cfg(), 0.22 * (1.0 - w.z) * edge);
  }
  let shade = 0.35 * s.x * under * (1.0 - base.a);
  col = mix(col, caccent(), span.w * 0.8 * (1.0 - smoothstep(0.0, 1.5 * z, abs(d))));
  let a = base.a + shade;
  return vec4<f32>(col * base.a / max(a, 0.0001), a);
}"
  "The one widget shader: the texture at rest, lit (x) over the span, pressed (y),
filled to (z) with a track along the bottom, outlined when armed (w), filled
by a drag to r.z (from the right below 0) with a lit leading edge.  Lit, it
rises a pixel over a shadow of its own shape, inside its surface; a ripple of
w (x y progress) spreads from a press.")

(defun widgetry-gpu--colours (fill)
  "The colours the shader is built with: the theme's, FILL for the fill."
  (list (cons "fg" (widgetry-theme-colour 'default))
        (cons "accent" (widgetry-theme-colour 'link))
        (cons "fill" (or fill (widgetry-theme-colour 'link)))))

(defun widgetry-gpu--source (colours)
  "The shader source with COLOURS baked in, linear."
  (concat
   (mapconcat (pcase-lambda (`(,name . ,hex))
                (pcase-let ((`(,r ,g ,b) (color-name-to-rgb hex)))
                  (format "fn c%s() -> vec3<f32> { return pow(vec3<f32>(%.4f, %.4f, %.4f), vec3<f32>(2.2)); }\n"
                          name r g b)))
              colours "")
   (string-replace "RADIUS" (format "%.1f" widgetry-corner-radius) widgetry-gpu--shader)))

;;;; Drawing

(defun widgetry-gpu--size (parts frame)
  "Width and height in pixels of the image of PARTS on FRAME (as the SVG has)."
  (list (* (frame-char-width frame)
           (apply #'+ (mapcar (lambda (p) (widgetry--cells (car p) frame)) parts)))
        (frame-char-height frame)))

(defun widgetry-gpu--uniforms (state)
  "The uniforms of STATE."
  (let ((span (or (plist-get state :span) '(0.0 . 1.0)))
        (ripple (plist-get state :ripple)))
    `((s . ,(vector (float (or (plist-get state :hover) 0.0))
                    (float (or (plist-get state :press) 0.0))
                    (float (or (plist-get state :fill) 0.0))
                    (float (or (plist-get state :ready) 0.0))))
      (r . ,(vector (float (car span)) (float (cdr span))
                    (float (or (plist-get state :drag) 0.0))
                    (float (or (plist-get state :border) 0.0))))
      (w . ,(if ripple
                (vector (float (nth 0 ripple)) (float (nth 1 ripple))
                        (max 0.001 (float (nth 2 ripple))) 0.0)
              (vector 0.0 0.0 0.0 0.0))))))

;; A redraw of a node makes new widgets and drops the old with their overlays,
;; and nothing tells their surfaces: the one owner of a surface's life is this
;; list, swept whenever another is made.

(defvar widgetry-gpu--surfaces nil
  "Every surface made here that is not destroyed: (OVERLAY . ID).")

(defvar widgetry-gpu--failed nil "The widget kinds whose shader failed, each warned about once.")

(defconst widgetry-gpu-retire-time 0.3
  "Seconds a replaced surface stays alive, so redisplay shows its successor first.")

(defun widgetry-gpu--sweep ()
  "Destroy the surfaces whose overlay is gone from its buffer."
  (setq widgetry-gpu--surfaces
        (seq-filter (pcase-lambda (`(,overlay . ,id))
                      (or (overlay-buffer overlay)
                          (progn (ignore-errors (neomacs-surface-destroy id)) nil)))
                    widgetry-gpu--surfaces)))

(defun widgetry-gpu-display (widget frame)
  "The display of WIDGET on FRAME as a shader surface, or nil to draw it as usual.
The surface is made again only when its texture or colours change; otherwise
this sets its uniforms and gives back the display it already has."
  (when-let* ((widgetry-gpu)
              ((widgetry-graphic-p frame))
              (kind (alist-get (car widget) widgetry-gpu-kinds))
              (state (funcall kind widget)))
    (let* ((holder (widgetry-gpu--holder widget))
           (parts (plist-get state :parts))
           (image (widgetry-svg parts frame))
           (colours (widgetry-gpu--colours (plist-get state :fill-colour)))
           (key (list image colours))
           (uniforms (widgetry-gpu--uniforms state)))
      (if (equal key (widget-get holder :gpu-key))
          (let ((id (widget-get holder :gpu-surface)))
            (pcase-dolist (`(,name . ,value) uniforms)
              (neomacs-surface-set-uniform id name value)))
        (pcase-let ((`(,w ,h) (widgetry-gpu--size parts frame))
                    (old (widget-get holder :gpu-surface)))
          (when-let* ((id (condition-case err
                              (neomacs-surface-create :width w :height h :channel0 image
                                                      :shader (widgetry-gpu--source colours)
                                                      :animate nil
                                                      :uniforms uniforms)
                            (error (unless (memq (car widget) widgetry-gpu--failed)
                                     (push (car widget) widgetry-gpu--failed)
                                     (display-warning
                                      'widgetry-gpu
                                      (format "The %s shader failed, drawing it as usual: %S" (car widget) err)
                                      :error))
                                   (widget-put holder :gpu-display nil)
                                   (widget-put holder :gpu-key nil)
                                   nil))))
            ;; The old surface is still the one on screen until redisplay shows
            ;; the new one: destroying it now blanks a frame (a toggled box).
            (when old
              (run-with-timer widgetry-gpu-retire-time nil
                              (lambda () (ignore-errors (neomacs-surface-destroy old))))
              (setq widgetry-gpu--surfaces
                    (assq-delete-all (widget-get holder :widgetry-overlay) widgetry-gpu--surfaces)))
            (push (cons (widget-get holder :widgetry-overlay) id) widgetry-gpu--surfaces)
            (widgetry-gpu--sweep)
            (widget-put holder :gpu-surface id)
            (widget-put holder :gpu-key key)
            (widget-put holder :gpu-display
                        (list 'surface :id id :width w :height h :ascent 'center)))))
      (widget-get holder :gpu-display))))

(setq widgetry-gpu-function #'widgetry-gpu-display)

(provide 'widgetry-gpu)
;;; widgetry-gpu.el ends here
