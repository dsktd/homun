;;; neomoon-board-fx.el --- Shader glyphs for the board and the activity feed -*- lexical-binding: t; -*-

;; This is free and unencumbered software released into the public domain.

;;; Commentary:

;; On Neomacs with `neomoon-neomacs-fx' on, three small glyphs are shader surfaces
;; that move on the GPU, with no Elisp tick:
;;
;;  - `pulse': the board's dot of a running agent, breathing softly;
;;  - `glow': the dot of an agent waiting for an answer, a slow halo;
;;  - `bar': the left edge of a running entry of the activity feed, a thin bar
;;    with a light that runs down it.
;;
;; A glyph is only handed out for a live state.  When the state settles the caller
;; draws its plain text mark again, so nothing animates at rest; Neomacs pauses a
;; surface that is offscreen.  The colour is the face's own foreground, so the
;; contrast is the text's.  On GNU Emacs, on the phone or with the switch off,
;; `neomoon-board-fx-glyph' returns nil and the caller keeps its text.  The file
;; has no timer but the one-shot that destroys a replaced surface.

;;; Code:

(require 'neomoon-sched)

(require 'seq)

(declare-function neomacs-surface-create "neomacs-surface")
(declare-function neomacs-surface-destroy "neomacs-surface")
(declare-function neomoon-has "neomoon-host")
(defvar neomoon-neomacs-fx)

(defconst neomoon-board-fx--shaders
  '((pulse . "fn mainImage(fragCoord: vec2<f32>) -> vec4<f32> {
  let p = (fragCoord / u.iResolution.xy - vec2<f32>(0.5)) * 2.0;
  let k = 0.5 + 0.5 * sin(u.iTime * 2.4);
  let a = smoothstep(0.62, 0.5, length(p)) * k;
  return vec4<f32>(cfg() * a, a);
}")
    (glow . "fn mainImage(fragCoord: vec2<f32>) -> vec4<f32> {
  let p = (fragCoord / u.iResolution.xy - vec2<f32>(0.5)) * 2.0;
  let r = length(p);
  let k = 0.5 + 0.5 * sin(u.iTime * 1.4);
  let core = smoothstep(0.5, 0.4, r);
  let halo = smoothstep(1.0, 0.4, r) * 0.45 * k;
  let a = max(core, halo);
  return vec4<f32>(cfg() * a, a);
}")
    (bar . "fn mainImage(fragCoord: vec2<f32>) -> vec4<f32> {
  let uv = fragCoord / u.iResolution.xy;
  let run = fract(u.iTime * 0.8);
  let light = smoothstep(0.35, 0.0, abs(uv.y - run));
  let a = 0.55 + 0.45 * light;
  return vec4<f32>(cfg() * a, a);
}"))
  "Fragment shaders of the animated glyphs, each a function of `iTime'.")

(defconst neomoon-board-fx--gutter-shader
  "fn mainImage(fragCoord: vec2<f32>) -> vec4<f32> {
  let uv = fragCoord / u.iResolution.xy;
  let x = abs(uv.x - 0.5) * 2.0;
  let y = abs(uv.y - 0.5) * 2.0;
  let a = smoothstep(1.0, 0.7, x) * smoothstep(1.0, 0.92, y) * LEVEL;
  return vec4<f32>(cfg() * a, a);
}"
  "A rounded bar of the board's gutter, LEVEL bright.
It holds still, so it costs nothing at rest.")

(defconst neomoon-board-fx--led-shader
  "fn mainImage(fragCoord: vec2<f32>) -> vec4<f32> {
  let p = (fragCoord / u.iResolution.xy - vec2<f32>(0.5)) * 2.0;
  let r = length(p);
  let lvl = LEVEL;
  let lens = smoothstep(0.56, 0.50, r);
  let shade = 1.0 - 0.45 * smoothstep(0.1, 0.55, r);
  let bloom = smoothstep(1.0, 0.45, r) * 0.38 * lvl * (1.0 - lens);
  let hi = smoothstep(0.17, 0.0, length(p - vec2<f32>(-0.17, -0.2))) * (0.35 + 0.5 * lvl) * lens;
  let a = clamp(lens * (0.35 + 0.65 * lvl) + bloom + hi, 0.0, 1.0);
  let c = cfg() * (shade * lens * (0.5 + 0.9 * lvl) + bloom * 1.2) + vec3<f32>(hi);
  let f = FADE;
  return vec4<f32>(min(c, vec3<f32>(a)) * f, a * f);
}"
  "A status LED: a glowing lens with a rim shade, a soft bloom and a highlight.
LEVEL is its brightness, steady lit or dim (unlit); FADE its opacity, which
breathes down to fully off for a running one.")

(defconst neomoon-board-fx--led-kinds
  '((led-run "1.0" "(0.5 + 0.5 * sin(u.iTime * 2.4))") (led-lit "1.0" "1.0") (led-dim "0.12" "1.0"))
  "The LED kinds, each with its LEVEL and FADE; only `led-run' moves.")

(defconst neomoon-board-fx--led-states
  '((running led-run widgetry-status-pending) (done led-lit widgetry-status-done)
    (failed led-lit widgetry-status-failed) (waiting led-lit warning)
    (queued led-dim shadow))
  "A board state to its LED: the kind and the face whose foreground is the colour.
Done is green, failed red and waiting amber by those faces.")

(defvar neomoon-board-fx--surfaces nil
  "The live surfaces: a list of ((KIND COLOUR WIDTH HEIGHT) . ID).")

(defvar neomoon-board-fx--failed nil
  "The kinds whose shader failed, each warned about once.")

(defun neomoon-board-fx--gpu-p ()
  "Non-nil when a glyph can be a shader surface."
  (and (bound-and-true-p neomoon-neomacs-fx) (fboundp 'neomacs-surface-create)
       (display-graphic-p) (require 'neomoon-host nil t) (neomoon-has 'gpu-fx)))

(defun neomoon-board-fx--destroy-later (id)
  "Destroy surface ID a moment later, so redisplay can show its successor first."
  (neomoon-sched-after-idle 0 (lambda () (ignore-errors (neomacs-surface-destroy id))) (cons 'fx-destroy id) :wait 0.3))

(defun neomoon-board-fx--still-p (kind)
  "Non-nil for a KIND that does not animate: the gutter's bars and the steady LEDs."
  (memq kind '(gutter-dim gutter-lit led-lit led-dim)))

(defun neomoon-board-fx--many-p (kind)
  "Non-nil for a KIND that comes in many colours at once: none retires another."
  (or (neomoon-board-fx--still-p kind) (eq kind 'led-run)))

(defun neomoon-board-fx--shader (kind)
  "The fragment shader source of KIND, apart from its colour."
  (cond ((memq kind '(gutter-dim gutter-lit))
         (string-replace "LEVEL" (if (eq kind 'gutter-lit) "1.0" "0.4") neomoon-board-fx--gutter-shader))
        ((assq kind neomoon-board-fx--led-kinds)
         (pcase-let ((`(,level ,fade) (alist-get kind neomoon-board-fx--led-kinds)))
           (string-replace "FADE" fade (string-replace "LEVEL" level neomoon-board-fx--led-shader))))
        (t (alist-get kind neomoon-board-fx--shaders))))

(defun neomoon-board-fx--surface (kind colour width height)
  "The id of the surface of KIND, COLOUR, WIDTH by HEIGHT; made if missing.
A surface of KIND at another colour or size is retired, and one whose shader
changed (a live reload) is replaced."
  (let ((key (list kind colour width height (sxhash-equal (neomoon-board-fx--shader kind)))))
    (or (cdr (assoc key neomoon-board-fx--surfaces))
        (when-let* ((rgb (color-name-to-rgb colour))
                    (id (condition-case err
                          (neomacs-surface-create
                           :width width :height height :animate (not (neomoon-board-fx--still-p kind))
                           :shader (concat (format "fn cfg() -> vec3<f32> { return pow(vec3<f32>(%.4f, %.4f, %.4f), vec3<f32>(2.2)); }\n"
                                                   (nth 0 rgb) (nth 1 rgb) (nth 2 rgb))
                                           (neomoon-board-fx--shader kind)))
                        (error (unless (memq kind neomoon-board-fx--failed)
                                 (push kind neomoon-board-fx--failed)
                                 (display-warning 'neomoon-board-fx
                                                  (format "The %s glyph shader failed, showing text: %S" kind err)
                                                  :error))
                               nil))))
          ;; Many-colour kinds retire only their own colour and size at an older shader.
          (dolist (old (seq-filter (lambda (s) (and (eq (car (car s)) kind)
                                                    (or (not (neomoon-board-fx--many-p kind))
                                                        (equal (butlast (car s)) (butlast key)))))
                                   neomoon-board-fx--surfaces))
            (setq neomoon-board-fx--surfaces (delq old neomoon-board-fx--surfaces))
            (neomoon-board-fx--destroy-later (cdr old)))
          (push (cons key id) neomoon-board-fx--surfaces)
          id))))

(defun neomoon-board-fx-glyph (kind face)
  "A one-cell string drawn by a surface of KIND in the colour of FACE, or nil.
KIND is `pulse', `glow' or `bar'.  nil means: draw your text mark."
  (when (neomoon-board-fx--gpu-p)
    (let* ((colour (let ((c (ignore-errors (face-foreground face nil t))))
                     (if (and c (color-name-to-rgb c)) c "#ffffff")))
           (h (if (eq kind 'bar) (frame-char-height) (frame-char-width)))
           (w (if (eq kind 'bar) (max 2 (/ (frame-char-width) 3)) h)))
      (when-let* ((id (neomoon-board-fx--surface kind colour w h)))
        (propertize " " 'display
                    (list 'surface :id id :width w :height h :ascent 'center))))))

(defun neomoon-board-fx-led (state)
  "A one-cell LED string for the board STATE, or nil: draw the text dot.
STATE is `running' (breathing), `done' (steady green), `failed' (steady red),
`waiting' (steady amber) or `queued' (unlit).  The surface is a lens with a
bloom and a highlight; a steady one costs no animation."
  (when-let* (((neomoon-board-fx--gpu-p))
              (spec (alist-get state neomoon-board-fx--led-states))
              (colour (let ((c (ignore-errors (face-foreground (cadr spec) nil t))))
                        (if (and c (color-name-to-rgb c)) c "#ffffff")))
              (size (max 8 (frame-char-width)))
              (id (neomoon-board-fx--surface (car spec) colour size size)))
    (propertize " " 'display (list 'surface :id id :width size :height size :ascent 'center))))

(defun neomoon-board-fx-gutter (colour lit)
  "A margin display spec of the gutter bar in COLOUR, LIT or dim, or nil.
nil means: draw your text bar.  The bar is a still surface (no animation
demand); the caller keeps the click map and help text on the string that
carries the spec."
  (when (and (neomoon-board-fx--gpu-p) (stringp colour) (color-name-to-rgb colour))
    (let ((w (max 3 (/ (frame-char-width) 4))) (h (frame-char-height)))
      (when-let* ((id (neomoon-board-fx--surface (if lit 'gutter-lit 'gutter-dim) colour w h)))
        `((margin left-margin) (surface :id ,id :width ,w :height ,h :ascent center))))))

(defvar claude-board-pulse-strength)
(declare-function neomoon-region-fx-add "neomoon-region-fx")
(declare-function neomoon-region-fx-rect "neomoon-region-fx")

(defvar neomoon-board-fx--rects nil "(KEY . HASH): region rects by window and row.")

(defun neomoon-board-fx--rect (win beg end)
  "The region rect of WIN over BEG to END, cached until the text or view changes."
  (let ((key (list (buffer-chars-modified-tick) win (ignore-errors (window-start win)))))
    (unless (equal key (car neomoon-board-fx--rects))
      (setq neomoon-board-fx--rects (cons key (make-hash-table :test #'equal))))
    (let ((hash (cdr neomoon-board-fx--rects)) (id (list win beg end)))
      (or (gethash id hash)
          (puthash id (neomoon-region-fx-rect win beg (max beg (1- end))) hash)))))

(defun neomoon-board-fx-row-pulse (beg end)
  "Pulse the lines BEG to END of this buffer on the GPU, in each window.
A `pulse' region effect in the accent colour, over the row's rect; it starts
in the same call as the agent's wisp pulse, so the two beat together.
Non-nil when drawn."
  (when-let* (((require 'neomoon-region-fx nil t))
              (rgb (or (ignore-errors (color-name-to-rgb (face-foreground 'font-lock-keyword-face nil t)))
                       '(1.0 1.0 1.0))))
    (let ((drawn nil))
      (dolist (win (get-buffer-window-list nil nil t))
        (when-let* ((rect (neomoon-board-fx--rect win beg end))
                    ((neomoon-region-fx-add 'pulse rect (apply #'vector rgb) :duration 0.5
                                            :strength (or (bound-and-true-p claude-board-pulse-strength) 0.18))))
          (setq drawn t)))
      drawn)))

(provide 'neomoon-board-fx)
;;; neomoon-board-fx.el ends here
