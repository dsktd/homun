;;; widgetry-scene.el --- Display widgets from data: bar, ring, spark, pulse -*- lexical-binding: t; -*-

;; This is free and unencumbered software released into the public domain.

;;; Commentary:

;; A scene is data an agent may write, one sexp, read and never evaluated:
;;
;;   (scene (bar   :label "Build" :value 0.42 :bind "stage.build.p")
;;          (ring  :label "Tests" :value 12 :max 40 :colour ok)
;;          (spark :label "fps" :values (58 60 44 60) :max 60 :colour warn)
;;          (pulse :label "agent" :colour error))
;;
;; Also: gauge (a dial, its needle and a :target tick), arc (a thick arc that pulses at
;; its end), area (a filled chart that scrolls), trail (a line with a glowing head),
;; heat (a strip of samples, cold to hot) and slots (a dot per sample, breathing when
;; above zero).  :rows (1 to 4) makes the picture that many lines high.
;;
;; Each node is a fixed kind of a catalog; its keys are numbers, short strings and
;; colour names.  `widgetry-scene-read' turns the text into nodes, or nil.
;;
;; The model (`widgetry-scene-node', `widgetry-scene-target', `widgetry-scene-advance',
;; `widgetry-scene-blocks', `widgetry-scene-amount') knows nothing of drawing.  The
;; widget `widgetry-scene' draws one node as one line: its label, a picture over block
;; characters, its amount.  The picture comes from one of three backends:
;;
;;   gpu   (Neomacs, always) a shader surface; the WGSL is a constant of
;;         this file per kind, the node only gives numbers to its uniforms.
;;   svg   an SVG image without text (Android draws no SVG text, shapes it does).
;;   text  the block characters themselves.
;;
;; The buffer always holds the text form, so search, copy and a reader that draws
;; nothing see the values.  A new value eases in over `widgetry-scene-tween' seconds
;; on one shared timer that runs only while something moves; a pulse moves on the
;; renderer's clock.  `widgetry-scene-publish' sets every node bound (`:bind') to a
;; topic.  The widget takes focus like any widgetry widget; RET or a click says its
;; value, w copies it.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'color)
(require 'neomoon-sched)
(require 'widgetry-core)
(require 'widgetry-click)
(require 'widgetry-backdrop)

(declare-function neomacs-surface-create "neomacs-surface")
(declare-function neomacs-surface-set-uniform "neomacs-surface")
(declare-function neomacs-surface-destroy "neomacs-surface")

(defvar widgetry-scene-backend nil
  "The backend to draw with: `gpu', `svg', `text', or nil for the best one here.")

(defvar widgetry-scene-svg t "Nil to draw no SVG pictures: text where there is no GPU.")

(defvar widgetry-scene-tween 0.35 "Seconds a value takes to reach a new target.")

(defvar widgetry-scene-fps '((gpu . 60) (svg . 30)) "Steps a second of a moving value.")

(defconst widgetry-scene-limits '(:nodes 16 :label 40 :unit 8 :samples 24 :source 4000 :width (2 . 60))
  "What a scene may hold; a scene beyond them is not read.")

(defconst widgetry-scene-kinds '(bar ring spark pulse gauge arc area trail heat slots bars)
  "The kinds of node.")

(defconst widgetry-scene-series '(spark area trail heat slots bars)
  "The kinds that show their samples, `:values', the newest last.")

(defconst widgetry-scene-keys '(:id :label :value :values :max :unit :colour :width :bind :target :rows)
  "The keys a node may have.")

(defconst widgetry-scene-colours
  '((accent . link) (ok . success) (warn . warning) (error . error) (dim . shadow) (text . default))
  "Colour names a node may use, each the foreground of a face.")

(defface widgetry-scene-label '((t (:inherit default))) "Face of a scene node's label." :group 'widgetry)

(defface widgetry-scene-focus '((t (:inherit highlight)))
  "Face of the label of the scene node at point." :group 'widgetry)

;;;; The model

(define-error 'widgetry-scene-invalid "Not a scene")

(cl-defstruct (widgetry-scene-node (:constructor widgetry-scene-node--make) (:copier nil))
  kind id label colour width max unit bind mark (rows 1)
  (value 0.0)                           ; the share shown now, 0.0 to 1.0
  (from 0.0) (to 0.0) t0                ; the tween under way: T0 nil at rest
  samples                               ; a spark's shares, oldest first
  (motion 0.0))                         ; 1.0 at the start of a move, 0.0 at rest

(defun widgetry-scene--share (number max)
  "NUMBER of MAX as a share from 0.0 to 1.0."
  (unless (and (numberp number) (not (isnan (float number))))
    (signal 'widgetry-scene-invalid (list "not a number" number)))
  (max 0.0 (min 1.0 (/ (float number) max))))

(defun widgetry-scene--limit (key) (plist-get widgetry-scene-limits key))

(defun widgetry-scene--node (form)
  "The node of FORM, (KIND KEY VALUE...), or a `widgetry-scene-invalid' error."
  (pcase-let ((`(,kind . ,plist) (if (consp form) form (list form))))
    (unless (and (memq kind widgetry-scene-kinds) (proper-list-p plist) (cl-evenp (length plist)))
      (signal 'widgetry-scene-invalid (list "node" form)))
    (cl-loop for key in plist by #'cddr
             unless (memq key widgetry-scene-keys)
             do (signal 'widgetry-scene-invalid (list "key" key)))
    (let* ((m (plist-get plist :max))
           (max (if (and (numberp m) (> m 0) (< m 1e15)) (float m) 1.0))
           (label (or (plist-get plist :label) ""))
           (unit (or (plist-get plist :unit) ""))
           (width (or (plist-get plist :width) (pcase kind ((or 'ring 'pulse) 2) ('gauge 8) ('arc 6) (_ 16))))
           (rows (or (plist-get plist :rows) (pcase kind ((or 'ring 'pulse) 3) (_ 1))))
           (mark (plist-get plist :target))
           (values (plist-get plist :values))
           (colour (or (plist-get plist :colour) 'accent))
           (bind (plist-get plist :bind)))
      (unless (and (stringp label) (<= (length label) (widgetry-scene--limit :label))
                   (stringp unit) (<= (length unit) (widgetry-scene--limit :unit))
                   (symbolp (plist-get plist :id)) (assq colour widgetry-scene-colours)
                   (integerp width) (memq rows '(1 2 3 4))
                   (<= (car (widgetry-scene--limit :width)) width (cdr (widgetry-scene--limit :width)))
                   (or (null bind) (and (stringp bind) (string-match-p "\\`[[:alnum:]._-]\\{1,64\\}\\'" bind)))
                   (proper-list-p values) (<= (length values) (widgetry-scene--limit :samples)))
        (signal 'widgetry-scene-invalid (list "node" form)))
      (let ((share (widgetry-scene--share (or (plist-get plist :value) 0) max)))
        (widgetry-scene-node--make
         :kind kind :id (plist-get plist :id) :label label :colour colour :width width :max max
         :unit unit :bind bind :value share :from share :to share :rows rows
         :mark (and mark (widgetry-scene--share mark max))
         :samples (mapcar (lambda (v) (widgetry-scene--share v max)) values))))))

(defun widgetry-scene-parse (form)
  "The nodes of the scene FORM, (scene NODE...).
Signal `widgetry-scene-invalid' when it is not one."
  (unless (and (eq (car-safe form) 'scene) (proper-list-p form)
               (<= 1 (length (cdr form)) (widgetry-scene--limit :nodes)))
    (signal 'widgetry-scene-invalid (list "scene" form)))
  (mapcar #'widgetry-scene--node (cdr form)))

(defun widgetry-scene-read (source)
  "The nodes of the scene written in the string SOURCE, read as data, or nil.
SOURCE is one form, (scene NODE...), or the nodes alone."
  (condition-case nil
      (when (<= (length source) (widgetry-scene--limit :source))
        (let ((read-circle nil) (start 0) forms)
          (while (string-match-p "[^ \t\n]" source start)
            (pcase-let ((`(,form . ,end) (read-from-string source start)))
              (push form forms)
              (setq start end)))
          (setq forms (nreverse forms))
          (widgetry-scene-parse (if (and (= (length forms) 1) (eq (car-safe (car forms)) 'scene))
                                    (car forms)
                                  (cons 'scene forms)))))
    (error nil)))

(defun widgetry-scene-target (node number &optional now)
  "Give NODE the new NUMBER (of its `:max') at time NOW; return non-nil when it
should ease there, nil when it is there already.  A spark takes NUMBER as its
newest sample; with NOW nil the value jumps."
  (let ((share (widgetry-scene--share number (widgetry-scene-node-max node))))
    (if (memq (widgetry-scene-node-kind node) widgetry-scene-series)
        (let ((samples (append (widgetry-scene-node-samples node) (list share))))
          (setf (widgetry-scene-node-samples node)
                (last samples (min (widgetry-scene-node-width node) (widgetry-scene--limit :samples))))
          ;; with a time the samples slide one step left: motion runs from 1.0 to 0.0
          (when (and now (cdr samples))
            (setf (widgetry-scene-node-from node) (widgetry-scene-node-value node)
                  (widgetry-scene-node-to node) share
                  (widgetry-scene-node-t0 node) now (widgetry-scene-node-motion node) 1.0)))
      (setf (widgetry-scene-node-from node) (widgetry-scene-node-value node)
            (widgetry-scene-node-to node) share)
      (if (and now (/= share (widgetry-scene-node-value node)))
          (setf (widgetry-scene-node-t0 node) now (widgetry-scene-node-motion node) 1.0)
        (setf (widgetry-scene-node-value node) share (widgetry-scene-node-t0 node) nil
              (widgetry-scene-node-motion node) 0.0)
        nil))))

(defun widgetry-scene-advance (node now &optional tween)
  "Move NODE toward its target for the time NOW over TWEEN seconds (default
`widgetry-scene-tween'), easing out; non-nil while it still moves."
  (when-let* ((t0 (widgetry-scene-node-t0 node)))
    (let* ((x (min 1.0 (max 0.0 (/ (- now t0) (or tween widgetry-scene-tween)))))
           (eased (- 1.0 (expt (- 1.0 x) 3))))
      (setf (widgetry-scene-node-value node)
            (+ (widgetry-scene-node-from node)
               (* eased (- (widgetry-scene-node-to node) (widgetry-scene-node-from node))))
            (widgetry-scene-node-motion node) (- 1.0 x))
      (if (< x 1.0) t (setf (widgetry-scene-node-t0 node) nil)))))

(defun widgetry-scene-blocks (node &optional width)
  "The block characters of NODE at its target, WIDTH cells (default its own)."
  (let ((share (widgetry-scene-node-to node)) (width (or width (widgetry-scene-node-width node))))
    (pcase (widgetry-scene-node-kind node)
      ((or 'bar 'gauge 'arc) (let ((on (round (* share width))))
              (concat (make-string on ?▰) (make-string (- width on) ?▱))))
      ;; ○◔◕●: the quarter steps the phone's fonts have (◑ is missing there)
      ('ring (string (aref "○◔◕●" (round (* share 3)))))
      ('pulse "●")
      (kind (let ((samples (last (widgetry-scene-node-samples node) width))
                  (steps (pcase kind ('heat " ░▒▓█") ('slots "○●") (_ "▁▂▃▄▅▆▇█"))))
              (concat (mapconcat (lambda (v) (string (aref steps (round (* v (1- (length steps)))))))
                                 samples "")
                      (make-string (max 0 (- width (length samples))) ?\s)))))))

(defun widgetry-scene-amount (node)
  "The value of NODE in words: a percentage, or the amount of its `:max'."
  (let* ((max (widgetry-scene-node-max node))
         (share (if (memq (widgetry-scene-node-kind node) widgetry-scene-series)
                    (or (car (last (widgetry-scene-node-samples node))) 0.0)
                  (widgetry-scene-node-to node)))
         (unit (widgetry-scene-node-unit node)))
    (pcase (widgetry-scene-node-kind node)
      ('pulse "")
      ('slots (let ((s (widgetry-scene-node-samples node)))
                (format "%d/%d" (seq-count (lambda (v) (> v 0)) s) (length s))))
      ((guard (= max 1.0)) (format "%3d%%" (round (* 100 share))))
      ((or 'spark 'area 'trail 'heat 'bars) (format "%d%s" (round (* share max)) unit))
      (_ (format "%d/%d%s" (round (* share max)) (round max) unit)))))

;;;; Backends

(defun widgetry-scene-backend-for (&optional frame)
  "The backend for FRAME: `widgetry-scene-backend', else the best one there."
  (or widgetry-scene-backend
      ;; Neomacs always draws shader surfaces; SVG is for GNU Emacs and the phone
      (cond ((and (fboundp 'neomacs-surface-create) (display-graphic-p frame))
             'gpu)
            ((and widgetry-scene-svg (display-graphic-p frame) (image-type-available-p 'svg)) 'svg)
            (t 'text))))

(defun widgetry-scene--rgb (colour)
  "The face colour name COLOUR as a list of three numbers from 0 to 65535."
  (or (color-values (or (face-foreground (alist-get colour widgetry-scene-colours) nil 'default)
                        "#888888"))
      '(34952 34952 34952)))

;; The gpu backend: uniform c is the colour (linear), p the kind's numbers:
;;   bar, ring  p.x the share, p.y the motion (a sheen at the moving end)
;;   spark      p.x the number of samples; d0..d5 hold up to 24 samples
;;   bars       the same samples as columns, the newest breathing
;; Nothing of a scene is ever spliced into the source.

(defconst widgetry-scene--wgsl-common
  "fn rbox(at: vec2<f32>, lo: vec2<f32>, hi: vec2<f32>) -> f32 {
  let half = (hi - lo) * 0.5;
  let r = min(half.x, half.y);
  let q = abs(at - (lo + hi) * 0.5) - half + vec2<f32>(r);
  return length(max(q, vec2<f32>(0.0))) + min(max(q.x, q.y), 0.0) - r;
}
fn cover(d: f32) -> f32 { return smoothstep(0.7, -0.7, d); }
fn paint(a: f32, light: f32) -> vec4<f32> {
  return vec4<f32>(min(u_c().rgb + vec3<f32>(light), vec3<f32>(1.0)) * a, a);
}
fn tint(t: f32) -> vec3<f32> {
  let c = u_c().rgb;
  return mix(c * 0.3 + vec3<f32>(0.02, 0.0, 0.05), min(c * 1.25 + vec3<f32>(0.12), vec3<f32>(1.0)), t);
}
fn over(under: vec4<f32>, rgb: vec3<f32>, a: f32) -> vec4<f32> {
  return vec4<f32>(rgb * a, a) + under * (1.0 - a);
}
fn glow(d: f32, r: f32) -> f32 { return exp(-max(d, 0.0) / r); }
// a tight core glow and a wide soft one, the look of a bloom pass
fn bloom(d: f32, r: f32) -> f32 { return 0.65 * glow(d, r) + 0.35 * glow(d, r * 4.0); }
// the board-fx halo: a slow breath
fn breath() -> f32 { return 0.5 + 0.5 * sin(u.iTime * 1.4); }
// the board-fx running bar: a light that runs along 0..1 and starts again
fn runner(t: f32) -> f32 { return smoothstep(0.18, 0.0, abs(t - fract(u.iTime * 0.8))); }
fn segment(at: vec2<f32>, a: vec2<f32>, b: vec2<f32>) -> f32 {
  let ab = b - a;
  let h = clamp(dot(at - a, ab) / max(dot(ab, ab), 0.0001), 0.0, 1.0);
  return length(at - a - ab * h);
}
fn dial(at: vec2<f32>, span: f32) -> f32 {
  return clamp((atan2(at.x, at.y) + span * 0.5) / span, 0.0, 1.0);
}
")

(defconst widgetry-scene--wgsl-series
  "fn sample(i: i32) -> f32 {
  var d = array<vec4<f32>, 6>(u_d0(), u_d1(), u_d2(), u_d3(), u_d4(), u_d5());
  let k = clamp(i, 0, 23);
  return d[k / 4][k % 4];
}
fn ypos(v: f32, h: f32) -> f32 { return 3.0 + v * (h - 6.0); }
fn cap(n: i32) -> i32 { return max(n, i32(u_p().w)); }
fn curve(at: vec2<f32>, n: i32, res: vec2<f32>, shift: f32) -> vec2<f32> {
  let sx = (res.x - 4.0) / f32(max(cap(n) - 1, 1));
  let off = f32(cap(n) - n) + shift;
  let i = clamp(i32(floor((at.x - 2.0) / sx - off)), 0, n - 2);
  var d = 1000.0;
  var line = 0.0;
  for (var k = max(i - 1, 0); k <= min(i + 1, n - 2); k = k + 1) {
    let a = vec2<f32>(2.0 + (f32(k) + off) * sx, ypos(sample(k), res.y));
    let b = vec2<f32>(2.0 + (f32(k + 1) + off) * sx, ypos(sample(k + 1), res.y));
    d = min(d, segment(at, a, b));
    if (k == i) {
      let x = clamp((at.x - a.x) / sx, 0.0, 1.0);
      line = mix(a.y, b.y, x * x * (3.0 - 2.0 * x));
    }
  }
  return vec2<f32>(d, line);
}
"
  "Helpers of the kinds that read samples d0..d5.")

(defconst widgetry-scene--wgsl
  '((bar . "fn mainImage(fragCoord: vec2<f32>) -> vec4<f32> {
  let res = u.iResolution.xy;
  let p = u_p();
  let lo = vec2<f32>(1.0, res.y * 0.3);
  let hi = vec2<f32>(res.x - 1.0, res.y * 0.7);
  let track = cover(rbox(fragCoord, lo, hi));
  let end = max(lo.x + (hi.y - lo.y), mix(lo.x, hi.x, p.x));
  let fill = cover(rbox(fragCoord, lo, vec2<f32>(end, hi.y))) * step(0.004, p.x);
  let sheen = p.y * 0.4 * smoothstep(res.y * 1.5, 0.0, abs(fragCoord.x - end + res.y * 0.4));
  let run = 0.3 * runner((fragCoord.x - lo.x) / max(end - lo.x, 1.0)) * fill;
  let dend = length(fragCoord - vec2<f32>(end - (hi.y - lo.y) * 0.5, res.y * 0.5));
  let halo = step(0.004, p.x) * (0.35 + 0.25 * breath()) * bloom(dend - (hi.y - lo.y) * 0.5, 1.5);
  var col = paint(max(track * 0.22, fill), sheen * fill + run);
  return over(col, tint(1.0), halo * (1.0 - fill));
}")
    (ring . "fn mainImage(fragCoord: vec2<f32>) -> vec4<f32> {
  let res = u.iResolution.xy;
  let p = u_p();
  let at = fragCoord - res * 0.5;
  let radius = min(res.x, res.y) * 0.5 - 1.5;
  let thick = max(1.5, radius * 0.22);
  let band = cover(abs(length(at) - (radius - thick)) - thick);
  let turn = fract(atan2(at.x, at.y) / 6.2831853 + 1.0);
  let lit = smoothstep(0.004, -0.004, turn - p.x) * step(0.004, p.x);
  let sheen = p.y * 0.4 * smoothstep(0.08, 0.0, abs(turn - p.x));
  let run = 0.3 * runner(turn / max(p.x, 0.004)) * lit;
  let halo = step(0.004, p.x) * (0.3 + 0.2 * breath()) * bloom(abs(length(at) - (radius - thick)) - thick, 1.5);
  return over(paint(band * max(0.22, lit), sheen * lit + run * band), tint(1.0), halo * lit * (1.0 - band));
}")
    (spark . "fn mainImage(fragCoord: vec2<f32>) -> vec4<f32> {
  let res = u.iResolution.xy;
  let n = i32(u_p().x);
  if (n < 2) { return vec4<f32>(0.0); }
  let step_x = (res.x - 4.0) / f32(n - 1);
  let i = clamp(i32(floor((fragCoord.x - 2.0) / step_x)), 0, n - 2);
  var d = 1000.0;
  var under = 0.0;
  for (var k = max(i - 1, 0); k <= min(i + 1, n - 2); k = k + 1) {
    let a = vec2<f32>(2.0 + f32(k) * step_x, 2.5 + sample(k) * (res.y - 5.0));
    let b = vec2<f32>(2.0 + f32(k + 1) * step_x, 2.5 + sample(k + 1) * (res.y - 5.0));
    d = min(d, segment(fragCoord, a, b));
    if (k == i) {
      let line = mix(a.y, b.y, clamp((fragCoord.x - a.x) / step_x, 0.0, 1.0));
      under = step(fragCoord.y, line) * 0.16 * (fragCoord.y / res.y + 0.3);
    }
  }
  let line = cover(d - 0.9);
  let run = 0.35 * runner(fragCoord.x / res.x) * line;
  let halo = (0.3 + 0.2 * breath()) * bloom(d - 0.9, 1.5);
  return over(paint(max(line, under), run), tint(1.0), halo * (1.0 - line));
}")
    (pulse . "fn mainImage(fragCoord: vec2<f32>) -> vec4<f32> {
  let res = u.iResolution.xy;
  let half = min(res.x, res.y) * 0.5;
  let r = length(fragCoord - res * 0.5) / half;
  let k = breath();
  let core = smoothstep(0.5, 0.4, r);
  let halo = (0.35 + 0.3 * k) * bloom((r - 0.45) * half, 1.5);
  return over(paint(core * (0.7 + 0.3 * k), 0.0), tint(1.0), halo * (1.0 - core));
}")
    (gauge . "fn mainImage(fragCoord: vec2<f32>) -> vec4<f32> {
  let res = u.iResolution.xy;
  let p = u_p();
  let span = 4.18879;
  let o = vec2<f32>(res.x * 0.5, res.y * 0.38);
  let r = min(res.x * 0.48, res.y * 0.6) - 1.5;
  let at = fragCoord - o;
  let t = dial(at, span);
  let inside = smoothstep(span * 0.5 + 0.02, span * 0.5 - 0.02, abs(atan2(at.x, at.y)));
  let band = cover(abs(length(at) - r * 0.82) - r * 0.11) * inside;
  let lit = band * smoothstep(0.006, -0.006, t - p.x);
  let breathe = 0.85 + 0.15 * sin(u.iTime * 3.0);
  let dband = abs(length(at) - r * 0.82) - r * 0.11;
  let litz = inside * smoothstep(0.006, -0.006, t - p.x);
  var col = vec4<f32>(tint(0.0) * band * 0.5, band * 0.5);
  col = over(col, tint(t), (0.3 + 0.2 * breath()) * bloom(dband, r * 0.05) * litz * (1.0 - band));
  col = over(col, tint(t) + vec3<f32>(0.35 * runner(t / max(p.x, 0.01))), lit);
  let na = (p.x - 0.5) * span + p.y * 0.06 * sin(u.iTime * 24.0);
  let tip = o + vec2<f32>(sin(na), cos(na)) * r * 0.95;
  let dn = segment(fragCoord, o, tip);
  col = over(col, tint(1.0), 0.6 * bloom(dn - 1.0, r * 0.06) * breathe);
  col = over(col, vec3<f32>(1.0), cover(dn - 0.9));
  col = over(col, tint(1.0), cover(length(at) - r * 0.12));
  if (p.z >= 0.0) {
    let ta = (p.z - 0.5) * span;
    let dir = vec2<f32>(sin(ta), cos(ta));
    let dt = segment(fragCoord, o + dir * r * 0.62, o + dir * r * 1.02);
    col = over(col, vec3<f32>(0.95, 0.95, 1.0), cover(dt - 0.8) * 0.9);
  }
  return col;
}")
    (arc . "fn mainImage(fragCoord: vec2<f32>) -> vec4<f32> {
  let res = u.iResolution.xy;
  let p = u_p();
  let span = 5.23599;
  let at = fragCoord - res * vec2<f32>(0.5, 0.47);
  let r = min(res.x, res.y) * 0.5 - 2.0;
  let th = max(2.0, r * 0.2);
  let mid = r - th;
  let t = dial(at, span);
  let inside = smoothstep(span * 0.5 + 0.02, span * 0.5 - 0.02, abs(atan2(at.x, at.y)));
  let band = cover(abs(length(at) - mid) - th) * inside;
  let lit = band * smoothstep(0.004, -0.004, t - p.x);
  let sweep = fract(u.iTime * 0.35);
  let shine = 0.35 * smoothstep(0.12, 0.0, abs(t - sweep * p.x)) * lit;
  let litz = inside * smoothstep(0.004, -0.004, t - p.x);
  let dband = abs(length(at) - mid) - th;
  var col = vec4<f32>(tint(0.0) * band * 0.45, band * 0.45);
  col = over(col, tint(t / max(p.x, 0.01)), (0.3 + 0.2 * breath()) * bloom(dband, th * 0.3) * litz * (1.0 - band));
  col = over(col, tint(t / max(p.x, 0.01)) + vec3<f32>(shine), lit);
  let ea = (p.x - 0.5) * span;
  let end = vec2<f32>(sin(ea), cos(ea)) * mid;
  let ph = fract(u.iTime * 0.9);
  let de = length(at - end);
  let ringd = abs(de - th * (1.0 + 2.2 * ph)) - 0.8;
  col = over(col, tint(1.0), step(0.01, p.x) * ((1.0 - ph) * 0.8 * cover(ringd) + 0.6 * glow(de - th, th)));
  return col;
}")
    (area . "fn mainImage(fragCoord: vec2<f32>) -> vec4<f32> {
  let res = u.iResolution.xy;
  let p = u_p();
  let n = i32(p.x);
  if (n < 2) { return vec4<f32>(0.0); }
  let shift = smoothstep(0.0, 1.0, p.y);
  let sx = (res.x - 4.0) / f32(cap(n) - 1);
  let c = curve(fragCoord, n, res, shift);
  let grid = 0.08 * cover(abs(fract((fragCoord.x - 2.0) / sx - shift + 0.5) - 0.5) * sx - 0.5);
  let under = smoothstep(c.y + 0.7, c.y - 0.7, fragCoord.y);
  let h = fragCoord.y / max(c.y, 1.0);
  let shimmer = 0.25 * smoothstep(0.15, 0.0, abs(fract(fragCoord.x / res.x - u.iTime * 0.12) - 0.5));
  var col = vec4<f32>(vec3<f32>(grid), grid);
  col = over(col, tint(fragCoord.x / res.x) * (0.6 + shimmer), under * (0.15 + 0.55 * h * h));
  col = over(col, tint(1.0), (0.4 + 0.15 * breath()) * bloom(c.x - 1.0, 1.5));
  col = over(col, tint(0.6 + 0.4 * fragCoord.x / res.x), cover(c.x - 0.9));
  return col;
}")
    (trail . "fn mainImage(fragCoord: vec2<f32>) -> vec4<f32> {
  let res = u.iResolution.xy;
  let p = u_p();
  let n = i32(p.x);
  if (n < 2) { return vec4<f32>(0.0); }
  let shift = smoothstep(0.0, 1.0, p.y);
  let c = curve(fragCoord, n, res, shift);
  let age = clamp(fragCoord.x / res.x, 0.0, 1.0);
  let fade = age * age;
  var col = vec4<f32>(0.0);
  col = over(col, tint(age), 0.45 * fade * bloom(c.x - 1.0, 1.5));
  col = over(col, tint(age), cover(c.x - 0.6 - 0.8 * fade) * (0.15 + 0.85 * fade));
  let head = vec2<f32>(res.x - 2.0, ypos(p.z, res.y));
  let dh = length(fragCoord - head);
  let beat = 0.75 + 0.25 * sin(u.iTime * 5.0);
  col = over(col, tint(1.0), 0.8 * beat * bloom(dh - 2.0, 2.0));
  col = over(col, vec3<f32>(1.0), cover(dh - 2.0));
  return col;
}")
    (heat . "fn heat(v: f32) -> vec3<f32> {
  let a = vec3<f32>(0.02, 0.05, 0.25);
  let b = vec3<f32>(0.0, 0.55, 0.6);
  let c = vec3<f32>(0.95, 0.8, 0.1);
  let d = vec3<f32>(0.95, 0.12, 0.08);
  if (v < 0.33) { return mix(a, b, v / 0.33); }
  if (v < 0.66) { return mix(b, c, (v - 0.33) / 0.33); }
  return mix(c, d, (v - 0.66) / 0.34);
}
fn mainImage(fragCoord: vec2<f32>) -> vec4<f32> {
  let res = u.iResolution.xy;
  let n = i32(u_p().x);
  if (n < 1) { return vec4<f32>(0.0); }
  let f = fragCoord.x / res.x * f32(cap(n)) - 0.5 - f32(cap(n) - n);
  let i = i32(floor(f));
  let x = clamp(f - f32(i), 0.0, 1.0);
  let v = mix(sample(clamp(i, 0, n - 1)), sample(clamp(i + 1, 0, n - 1)), x * x * (3.0 - 2.0 * x));
  let cw = res.x / f32(cap(n));
  let seam = cover(abs(fract(fragCoord.x / cw) - 0.5) * cw - cw * 0.5 + 0.6) * 0.25;
  let a = cover(rbox(fragCoord, vec2<f32>(1.0, res.y * 0.18), vec2<f32>(res.x - 1.0, res.y * 0.82)));
  let edge = 1.0 - 0.35 * abs(fragCoord.y / res.y - 0.5);
  let box = rbox(fragCoord, vec2<f32>(1.0, res.y * 0.18), vec2<f32>(res.x - 1.0, res.y * 0.82));
  let run = 0.25 * runner(fragCoord.x / res.x) * a;
  let halo = v * (0.3 + 0.2 * breath()) * bloom(box, 1.5) * (1.0 - a);
  let lit = min(heat(v) * edge * (1.0 - seam) + vec3<f32>(run), vec3<f32>(1.0));
  return vec4<f32>(lit * a + heat(v) * halo, max(a, halo));
}")
    (slots . "fn mainImage(fragCoord: vec2<f32>) -> vec4<f32> {
  let res = u.iResolution.xy;
  let n = i32(u_p().x);
  if (n < 1) { return vec4<f32>(0.0); }
  let cw = res.x / f32(n);
  let i = i32(floor(fragCoord.x / cw));
  let o = vec2<f32>((f32(i) + 0.5) * cw, res.y * 0.5);
  let r = min(cw, res.y) * 0.34;
  let d = length(fragCoord - o);
  let v = sample(i);
  if (v <= 0.0) {
    return paint(cover(abs(d - r) - 0.7) * 0.5, 0.0);
  }
  let k = 0.5 + 0.5 * sin(u.iTime * 2.2 - f32(i) * 0.6);
  var col = vec4<f32>(0.0);
  col = over(col, tint(0.7 + 0.3 * v), 0.7 * k * bloom(d - r, r * 0.3));
  col = over(col, tint(0.75 + 0.25 * k) + vec3<f32>(0.25 * (1.0 - d / r)), cover(d - r * (0.85 + 0.15 * k)));
  return col;
}")
    (bars . "fn mainImage(fragCoord: vec2<f32>) -> vec4<f32> {
  let res = u.iResolution.xy;
  let n = i32(u_p().x);
  if (n < 1) { return vec4<f32>(0.0); }
  let cw = res.x / f32(cap(n));
  let j = i32(floor(fragCoord.x / cw));
  let i = j - (cap(n) - n);
  if (i < 0) { return vec4<f32>(0.0); }
  let v = sample(i);
  let lo = vec2<f32>(f32(j) * cw + cw * 0.12, 1.0);
  let hi = vec2<f32>(f32(j + 1) * cw - cw * 0.12, max(2.5, 1.0 + v * (res.y - 3.0)));
  let d = rbox(fragCoord, lo, hi);
  let fill = cover(d);
  let newest = select(0.0, 1.0, i == n - 1);
  let run = 0.3 * runner(fragCoord.x / res.x) * fill;
  let halo = (0.2 + newest * (0.15 + 0.25 * breath())) * bloom(d, 1.5) * step(0.004, v);
  let col = paint(fill * (0.55 + 0.45 * v), run + 0.25 * newest * breath() * fill);
  return over(col, tint(0.6 + 0.4 * v), halo * (1.0 - fill));
}"))
  "The fragment shader of each kind, constant.")

(defun widgetry-scene--linear (colour)
  "COLOUR as [R G B 1.0], linear."
  (vconcat (mapcar (lambda (v) (expt (/ v 65535.0) 2.2)) (widgetry-scene--rgb colour)) [1.0]))

(defun widgetry-scene--p (node)
  "The numbers of NODE, the value of its uniform p."
  (if (memq (widgetry-scene-node-kind node) widgetry-scene-series)
      (vector (float (length (widgetry-scene-node-samples node))) (widgetry-scene-node-motion node)
              (widgetry-scene-node-value node)
              (float (min (widgetry-scene-node-width node) (widgetry-scene--limit :samples))))
    (vector (widgetry-scene-node-value node) (widgetry-scene-node-motion node)
            (or (widgetry-scene-node-mark node) -1.0) 0.0)))

(defun widgetry-scene--slots (node)
  "The samples of NODE as uniforms d0..d5 of four, zero filled."
  (let* ((samples (last (widgetry-scene-node-samples node) 24))
         (all (vconcat samples (make-vector (- 24 (length samples)) 0.0))))
    (cl-loop for i below 6
             collect (cons (intern (format "d%d" i)) (seq-subseq all (* 4 i) (* 4 (1+ i)))))))

(defun widgetry-scene--surface (node w h)
  "A new shader surface of NODE, W by H pixels."
  (let* ((kind (widgetry-scene-node-kind node)) (series (memq kind widgetry-scene-series)))
    (apply #'neomacs-surface-create
           :width w :height h
           :shader (concat widgetry-scene--wgsl-common (and series widgetry-scene--wgsl-series)
                           (alist-get kind widgetry-scene--wgsl))
           :uniforms `((c . ,(widgetry-scene--linear (widgetry-scene-node-colour node)))
                       (p . ,(widgetry-scene--p node))
                       ,@(and series (widgetry-scene--slots node)))
           ;; :animate defaults to t, a frame for ever: only the kinds that live on the clock
           (pcase kind
             ((or 'pulse 'bar 'ring 'spark 'heat) '(:animate t :fps 30))
             (_ '(:animate t :fps 60))))))

(defun widgetry-scene-svg (node w h)
  "The SVG source of NODE as it is now, W by H pixels, with no text."
  (let* ((fill (apply #'format "#%02x%02x%02x"
                      (mapcar (lambda (v) (ash v -8)) (widgetry-scene--rgb (widgetry-scene-node-colour node)))))
         (v (widgetry-scene-node-value node))
         (kind (widgetry-scene-node-kind node))
         (body
          (pcase (widgetry-scene-node-kind node)
            ('bar (let* ((y (* h 0.3)) (bh (* h 0.4)) (r (/ bh 2)))
                    (concat (format "<rect x='1' y='%.1f' width='%d' height='%.1f' rx='%.1f' fill='%s' opacity='.22'/>"
                                    y (max 1 (- w 2)) bh r fill)
                            (if (< v 0.004) ""
                              (format "<rect x='1' y='%.1f' width='%.1f' height='%.1f' rx='%.1f' fill='%s'/>"
                                      y (max bh (* v (- w 2))) bh r fill)))))
            ('ring (let* ((r (- (/ (min w h) 2.0) 1.5)) (thick (max 1.5 (* r 0.22)))
                          (rr (- r thick)) (round (* 2 float-pi rr)))
                     (format "<g transform='translate(%.1f %.1f) rotate(-90)' fill='none' stroke='%s' stroke-width='%.1f'><circle r='%.1f' opacity='.22'/><circle r='%.1f' stroke-dasharray='%.2f %.2f'/></g>"
                             (/ w 2.0) (/ h 2.0) fill (* 2 thick) rr rr (* v round) round)))
            ('pulse (format "<circle cx='%.1f' cy='%.1f' r='%.1f' fill='%s'/>"
                            (/ w 2.0) (/ h 2.0) (* 0.22 (min w h)) fill))
            ((or 'gauge 'arc)
             (let* ((r (- (/ (min w (* 1.6 h)) 2.0) 2)) (rr (* r 0.8)) (span (if (eq kind 'gauge) 240 300))
                    (len (* 2 float-pi rr (/ span 360.0))) (a (* float-pi (/ (- (* v span) (/ span 2.0)) 180.0))))
               (concat (format "<g transform='translate(%.1f %.1f) rotate(%d)' fill='none' stroke='%s' stroke-width='%.1f'><circle r='%.1f' opacity='.22' stroke-dasharray='%.2f 999'/><circle r='%.1f' stroke-dasharray='%.2f 999'/></g>"
                               (/ w 2.0) (/ h 2.0) (- 90 (/ span 2)) fill (* 0.3 r) rr len rr (* v len))
                       (if (eq kind 'arc) ""
                         (format "<line x1='%.1f' y1='%.1f' x2='%.1f' y2='%.1f' stroke='%s' stroke-width='1.5'/>"
                                 (/ w 2.0) (/ h 2.0) (+ (/ w 2.0) (* r (sin a))) (- (/ h 2.0) (* r (cos a))) fill)))))
            ('heat (let* ((s (widgetry-scene-node-samples node)) (cw (/ (float w) (max 1 (length s)))))
                     (cl-loop for x in s for i from 0
                              concat (format "<rect x='%.1f' y='%.1f' width='%.1f' height='%.1f' fill='hsl(%d,85%%,%d%%)'/>"
                                             (* i cw) (* h 0.2) (+ cw 0.5) (* h 0.6)
                                             (round (- 230 (* 230 x))) (round (+ 25 (* 30 x)))))))
            ('bars (let* ((s (widgetry-scene-node-samples node)) (n (length s))
                          (cw (/ (float w) (max 1 (widgetry-scene-node-width node) n))) (x0 (- w (* n cw))))
                     (cl-loop for x in s for i from 0
                              for bh = (max 1.5 (* x (- h 3)))
                              concat (format "<rect x='%.1f' y='%.1f' width='%.1f' height='%.1f' rx='1' fill='%s'/>"
                                             (+ x0 (* i cw) (* 0.12 cw)) (- h 1 bh) (* 0.76 cw) bh fill))))
            ('slots (let*((s (widgetry-scene-node-samples node)) (cw (/ (float w) (max 1 (length s)))))
                      (cl-loop for x in s for i from 0
                               concat (format "<circle cx='%.1f' cy='%.1f' r='%.1f' %s/>"
                                              (* (+ i 0.5) cw) (/ h 2.0) (* 0.3 (min cw h))
                                              (if (> x 0) (format "fill='%s'" fill)
                                                (format "fill='none' stroke='%s' opacity='.5'" fill))))))
            (kind (let* ((samples (widgetry-scene-node-samples node)) (n (length samples))
                         (dx (/ (- w 4.0) (max 1 (1- n))))
                         (points (cl-loop for s in samples for i from 0
                                          collect (format "%.1f,%.1f" (+ 2 (* i dx)) (- h 2.5 (* s (- h 5.0)))))))
                    (concat
                     (if (and (eq kind 'area) points)
                         (format "<polygon fill='%s' opacity='.3' points='2,%d %s %.1f,%d'/>"
                                 fill h (string-join points " ") (- w 2.0) h)
                       "")
                     (format "<polyline fill='none' stroke='%s' stroke-width='1.8' stroke-linejoin='round' points='%s'/>"
                             fill (string-join points " "))
                     (if (and (eq kind 'trail) points)
                         (pcase-let ((`(,x ,y) (split-string (car (last points)) ",")))
                           (format "<circle cx='%s' cy='%s' r='2.5' fill='%s'/>" x y fill))
                       "")))))))
    (format "<svg xmlns='http://www.w3.org/2000/svg' width='%d' height='%d'>%s</svg>" w h body)))

;;;; The widget

(defvar widgetry-scene-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "RET") #'widgetry-scene-describe)
    (define-key map [mouse-1] #'widgetry-scene-describe)
    (define-key map (kbd "w") #'widgetry-scene-copy)
    map)
  "Keymap of a scene node: RET or a click says its value, w copies it.")
(widgetry-click-bind widgetry-scene-map)

(define-widget 'widgetry-scene 'item
  "One node of a scene: label, picture, amount.  Display only."
  :format "%v"
  :node nil
  :label-width nil
  :widgetry-type '(scene)
  :value-create #'widgetry-scene--create
  :redraw #'widgetry-scene--redraw
  :parts #'widgetry-scene--parts)

(defvar widgetry-scene--bound (make-hash-table :test #'equal) "Topic to the widgets bound to it.")
(defvar widgetry-scene--last (make-hash-table :test #'equal) "Topic to its last published number.")
(defvar widgetry-scene--moving nil "The widgets whose value is on its way.")

(defun widgetry-scene--cells (widget)
  "The cells of WIDGET's picture: its width, less when the window is narrower."
  (let ((node (widget-get widget :node)))
    (if (memq (widgetry-scene-node-kind node) '(ring pulse))
        2
      (widgetry-fit-cells widget (widgetry-scene-node-width node)
                          (+ 2 (widget-get widget :label-width) 8)))))

(defun widgetry-scene--parts (widget)
  "The look of WIDGET as text, for `widgetry-shown'."
  (let ((node (widget-get widget :node)))
    (list (list (concat (widgetry-scene-node-label node) " "
                        (widgetry-scene-blocks node (widgetry-scene--cells widget)) " "
                        (widgetry-scene-amount node))
                'widgetry-scene-label))))

(defun widgetry-scene--create (widget)
  "Insert WIDGET: label, block characters under the picture, amount."
  (let* ((node (widget-get widget :node))
         (width (or (widget-get widget :label-width) (string-width (widgetry-scene-node-label node))))
         (start (point)))
    (widget-put widget :label-width width)
    (insert (propertize (truncate-string-to-width (widgetry-scene-node-label node) width nil ?\s)
                        'face 'widgetry-scene-label)
            " ")
    (let ((picture (make-overlay (point) (point)))
          (amount (progn (insert " ") (make-overlay (point) (point))))
          (overlay (make-overlay start (point) nil t nil)))
      (overlay-put overlay 'evaporate t)
      (overlay-put overlay 'button widget)
      (overlay-put overlay 'widgetry widget)
      (overlay-put overlay 'keymap widgetry-scene-map)
      (overlay-put overlay 'pointer 'hand)
      (overlay-put overlay 'help-echo "RET: value, w: copy")
      (widget-put widget :widgetry-overlay overlay)
      (widget-put widget :picture picture)
      (widget-put widget :amount amount)
      (widget-put widget :label-end (copy-marker (+ start width)))
      (widget-put widget :backend (widgetry-scene-backend-for (widgetry--frame (current-buffer))))
      (when-let* ((topic (widgetry-scene-node-bind node)))
        (when-let* ((n (gethash topic widgetry-scene--last)))
          (ignore-errors (widgetry-scene-target node n)))
        (push widget (gethash topic widgetry-scene--bound)))
      (widgetry-scene--retext widget)
      (goto-char (overlay-end overlay)))))

(defun widgetry-scene--live-p (widget)
  "Non-nil while WIDGET is drawn in a buffer; else its surface is freed."
  (or (when-let* ((o (widget-get widget :widgetry-overlay))) (overlay-buffer o))
      (progn (when-let* ((s (widget-get widget :surface)))
               (widget-put widget :surface nil)
               (ignore-errors (neomacs-surface-destroy s)))
             nil)))

(defun widgetry-scene--replace (overlay text)
  "Put TEXT in place of what OVERLAY covers, and cover it.
Nothing when TEXT is there already."
  (let ((start (overlay-start overlay)))
    (unless (equal-including-properties text (buffer-substring start (overlay-end overlay)))
      (goto-char start)
      (delete-region start (overlay-end overlay))
      (insert text)
      (move-overlay overlay start (point)))))

(defun widgetry-scene--amount-width (node)
  "The cells NODE's amount takes at its widest.
So a new value never moves the line."
  (let ((max (widgetry-scene-node-max node)) (unit (widgetry-scene-node-unit node)))
    (pcase (widgetry-scene-node-kind node)
      ('pulse 0)
      ('slots (let ((n (length (number-to-string (widgetry-scene-node-width node))))) (1+ (* 2 n))))
      ((guard (= max 1.0)) 4)
      ((or 'spark 'area 'trail 'heat 'bars) (+ (length (format "%d" (round max))) (string-width unit)))
      (_ (+ 1 (* 2 (length (format "%d" (round max)))) (string-width unit))))))

(defun widgetry-scene--retext (widget)
  "Write WIDGET's block characters and amount, then draw its picture."
  (when-let* ((overlay (widget-get widget :widgetry-overlay))
              (buffer (overlay-buffer overlay)))
    (with-current-buffer buffer
      (let ((inhibit-read-only t) (inhibit-modification-hooks t)
            (modified (buffer-modified-p)) (node (widget-get widget :node))
            (start (overlay-start overlay)))
        (save-excursion
          (let ((cells (widgetry-scene--cells widget)))
            (widget-put widget :shown-cells cells)
            (widgetry-scene--replace (widget-get widget :picture) (widgetry-scene-blocks node cells)))
          (widgetry-scene--replace (widget-get widget :amount)
                                   (propertize (string-pad (widgetry-scene-amount node)
                                                           (widgetry-scene--amount-width node) nil t)
                                               'face 'shadow))
          (move-overlay overlay start (overlay-end (widget-get widget :amount))))
        (set-buffer-modified-p modified)))
    (widgetry-scene--redraw widget)))

(defun widgetry-scene--pixels (widget)
  "(WIDTH . HEIGHT) of WIDGET's picture."
  (let* ((frame (widgetry--frame (current-buffer)))
         (cw (frame-char-width frame)) (ch (frame-char-height frame)))
    (let* ((node (widget-get widget :node)) (h (* ch (widgetry-scene-node-rows node))))
      ;; a ring or pulse is one character of text but a square picture of its row
      (cons (if (memq (widgetry-scene-node-kind node) '(ring pulse))
                h
              (* cw (length (widgetry-scene-blocks node (widget-get widget :shown-cells)))))
            h))))

(defun widgetry-scene--picture (widget)
  "The display of WIDGET's picture now, nil for text."
  (let ((node (widget-get widget :node)))
    (pcase (widget-get widget :backend)
      ('gpu (pcase-let ((`(,w . ,h) (widgetry-scene--pixels widget)))
              (unless (equal (widget-get widget :surface-size) (cons w h))
                (when-let* ((old (widget-get widget :surface))) (ignore-errors (neomacs-surface-destroy old)))
                (widget-put widget :surface
                            (condition-case err (widgetry-scene--surface node w h)
                              (error (display-warning
                                      'widgetry-scene
                                      (format "The %s shader failed, showing text: %S"
                                              (widgetry-scene-node-kind node) err)
                                      :error)
                                     nil)))
                (widget-put widget :surface-size (cons w h)))
              (when-let* ((s (widget-get widget :surface))) `(surface :id ,s :width ,w :height ,h))))
      ('svg (pcase-let ((`(,w . ,h) (widgetry-scene--pixels widget)))
              (create-image (widgetry-scene-svg node w h) 'svg t :ascent 'center :scale 1.0))))))

(defun widgetry-scene--redraw (widget)
  "Draw WIDGET's picture and focus as they are now.  Its `:redraw' function."
  (when-let* ((overlay (widget-get widget :widgetry-overlay))
              ((overlay-buffer overlay)))
    (with-current-buffer (overlay-buffer overlay)
      (unless (eql (widget-get widget :shown-cells) (widgetry-scene--cells widget))
        (widgetry-scene--retext widget))
      (let ((inhibit-read-only t) (modified (buffer-modified-p)))
        (put-text-property (overlay-start overlay) (widget-get widget :label-end) 'face
                           (if (widget-get widget :focus) 'widgetry-scene-focus 'widgetry-scene-label))
        (set-buffer-modified-p modified))
      (let ((picture (widget-get widget :picture)))
        (if (and (eq (widget-get widget :backend) 'gpu) (widget-get widget :surface)
                 (equal (widget-get widget :surface-size) (widgetry-scene--pixels widget)))
            (widgetry-scene--uniforms widget)
          (overlay-put picture 'display (widgetry-scene--picture widget)))))))

(defun widgetry-scene--uniforms (widget)
  "Send WIDGET's numbers and colour to its surface."
  (let ((node (widget-get widget :node)) (s (widget-get widget :surface)))
    (neomacs-surface-set-uniform s 'c (widgetry-scene--linear (widgetry-scene-node-colour node)))
    (when (memq (widgetry-scene-node-kind node) widgetry-scene-series)
      (pcase-dolist (`(,name . ,value) (widgetry-scene--slots node))
        (neomacs-surface-set-uniform s name value)))
    (neomacs-surface-set-uniform s 'p (widgetry-scene--p node))))

(defun widgetry-scene--tick ()
  "One step of every moving widget; the timer ends with the last of them."
  (let ((now (float-time)))
    (setq widgetry-scene--moving
          (seq-filter (lambda (w)
                        (and (widgetry-scene--live-p w)
                             (prog1 (widgetry-scene-advance (widget-get w :node) now)
                               (widgetry-scene--redraw w))))
                      widgetry-scene--moving)))
  (unless widgetry-scene--moving
    (neomoon-sched-cancel 'widgetry-scene)))

(defun widgetry-scene-set (widget number)
  "Move WIDGET to NUMBER (of its `:max'), easing where pictures are drawn."
  (let* ((backend (widget-get widget :backend))
         (moves (widgetry-scene-target (widget-get widget :node) number
                                       (and (not (eq backend 'text)) (float-time)))))
    (widgetry-scene--retext widget)
    (when moves
      (cl-pushnew widget widgetry-scene--moving)
      (unless (neomoon-sched-next-time 'widgetry-scene)
        (neomoon-sched-every (/ 1.0 (alist-get backend widgetry-scene-fps 30))
                             #'widgetry-scene--tick 'widgetry-scene)))))

(defun widgetry-scene-publish (topic number)
  "Give NUMBER to every scene node bound to TOPIC.
Anything but a number is ignored."
  (when (and (numberp number) (not (isnan (float number))))
    (puthash topic number widgetry-scene--last)
    (let ((live (seq-filter #'widgetry-scene--live-p (gethash topic widgetry-scene--bound))))
      (if live (puthash topic live widgetry-scene--bound) (remhash topic widgetry-scene--bound))
      (dolist (widget live) (widgetry-scene-set widget number)))))

(defun widgetry-scene-adjust (topic &rest props)
  "Change the nodes bound to TOPIC in place, their size kept: PROPS :target, a
number (of `:max') for the tick, :values, a list of numbers for all of a
series, :colour, a colour name, or :label, a string kept to the label's cells.
Anything else is ignored."
  (let ((target (plist-get props :target)) (values (plist-get props :values))
        (colour (plist-get props :colour)) (label (plist-get props :label)))
    (dolist (widget (seq-filter #'widgetry-scene--live-p (gethash topic widgetry-scene--bound)))
      (let ((node (widget-get widget :node)))
        (ignore-errors
          (when (numberp target)
            (setf (widgetry-scene-node-mark node) (widgetry-scene--share target (widgetry-scene-node-max node))))
          (when (and (proper-list-p values) values (seq-every-p #'numberp values)
                     (memq (widgetry-scene-node-kind node) widgetry-scene-series))
            (let ((shares (last (mapcar (lambda (v) (widgetry-scene--share v (widgetry-scene-node-max node))) values)
                                (min (widgetry-scene-node-width node) (widgetry-scene--limit :samples)))))
              (setf (widgetry-scene-node-samples node) shares
                    (widgetry-scene-node-value node) (car (last shares))
                    (widgetry-scene-node-to node) (car (last shares)))))
          (when (assq colour widgetry-scene-colours)
            (setf (widgetry-scene-node-colour node) colour))
          (when (and (stringp label) (<= (length label) (widgetry-scene--limit :label))
                     (not (equal label (widgetry-scene-node-label node))))
            (setf (widgetry-scene-node-label node) label)
            (widgetry-scene--relabel widget)))
        (widgetry-scene--retext widget)))))

(defun widgetry-scene--relabel (widget)
  "Write WIDGET's label again over its cells, which keep their number."
  (when-let* ((overlay (widget-get widget :widgetry-overlay)) (buffer (overlay-buffer overlay)))
    (with-current-buffer buffer
      (let ((inhibit-read-only t) (inhibit-modification-hooks t) (modified (buffer-modified-p))
            (start (overlay-start overlay)) (end (widget-get widget :label-end)))
        (save-excursion
          (goto-char start)
          (insert (propertize (truncate-string-to-width
                               (widgetry-scene-node-label (widget-get widget :node))
                               (widget-get widget :label-width) nil ?\s)
                              'face 'widgetry-scene-label))
          (delete-region (point) end)
          (move-overlay overlay start (overlay-end overlay)))
        (set-buffer-modified-p modified)))))

(defun widgetry-scene-insert (nodes &optional indent)
  "Insert the scene NODES at point, one line each after INDENT, labels aligned.
Return their widgets."
  (let ((width (apply #'max (mapcar (lambda (n) (string-width (widgetry-scene-node-label n))) nodes))))
    (mapcar (lambda (node)
              (insert (or indent ""))
              (prog1 (widget-create 'widgetry-scene :node node :label-width width)
                (insert "\n")))
            nodes)))

(defun widgetry-scene--at (event)
  "The scene widget at point, or under the mouse EVENT."
  (let ((pos (if (mouse-event-p event) (posn-point (event-start event)) (point))))
    (or (when-let* ((w (and pos (widget-at pos)))) (and (widget-get w :node) w))
        (user-error "No scene node here"))))

(defun widgetry-scene-text (widget)
  "WIDGET as one line of text: label and amount."
  (let ((node (widget-get widget :node)))
    (string-trim (format "%s %s" (widgetry-scene-node-label node) (widgetry-scene-amount node)))))

(defun widgetry-scene-describe (&optional event)
  "Say the value of the scene node at point, or under the mouse EVENT."
  (interactive (list last-nonmenu-event))
  (let ((widget (widgetry-scene--at event)))
    (message "%s%s" (widgetry-scene-text widget)
             (if-let* ((b (widgetry-scene-node-bind (widget-get widget :node)))) (format "  (live: %s)" b) ""))))

(defun widgetry-scene-copy (&optional event)
  "Copy the value of the scene node at point, or under the mouse EVENT."
  (interactive (list last-nonmenu-event))
  (let ((text (widgetry-scene-text (widgetry-scene--at event))))
    (kill-new text)
    (message "Copied: %s" text)))

;;;; Cards: real text in a rounded box face, and a shader chip beside its title

;; Text-heavy widgets (key caps, the progress grid, stage kit layouts, diagrams) keep
;; their text as buffer text in Neomacs: each box is a face with a rounded `:box' in its
;; colour, and its title has a small chip before it, a shader dot with the shared look
;; (bloom, breath while under way, a runner round its rim).  GNU Emacs and the phone
;; keep their SVG.

(defconst widgetry-scene--wgsl-chip
  "fn mainImage(fragCoord: vec2<f32>) -> vec4<f32> {
  let res = u.iResolution.xy;
  let p = u_p();
  let at = fragCoord - res * 0.5;
  let r = min(res.x, res.y) * 0.22 * (1.0 + 0.12 * p.x * breath());
  let d = length(at) - r;
  let fill = cover(d);
  var col = over(vec4<f32>(0.0), tint(1.0), (0.35 + 0.3 * p.x * breath()) * bloom(d, 1.5) * (1.0 - fill));
  col = over(col, u_c().rgb, fill);
  let turn = (atan2(at.y, at.x) + 3.14159265) / 6.2831853;
  let rim = cover(abs(d - 2.0) - 0.8) * p.y * runner(turn);
  col = over(col, vec3<f32>(1.0), 0.8 * rim);
  // the card's wash (uniform b) under the dot, so no square of the default background shows
  return over(vec4<f32>(0.0), u_b().rgb, p.z) * (1.0 - col.a) + col;
}"
  "The fragment shader of a card's chip: p.x 1.0 to breathe, p.y 1.0 for a runner,
p.z 1.0 to lay the card's wash, uniform b, under the dot.")

(defvar widgetry-scene--chips (make-hash-table :test #'equal)
  "The chip displays made so far, by (RGB DOING SIZE): few enough to keep.")

(defun widgetry-scene-cards-p (&optional frame)
  "Non-nil when FRAME draws cards: text in rounded box faces with shader chips."
  (eq (widgetry-scene-backend-for frame) 'gpu))

(defun widgetry-scene--colour-name (colour)
  "COLOUR, a `widgetry-scene-colours' name or a colour string, as a string."
  (if (stringp colour) colour
    (or (face-foreground (alist-get colour widgetry-scene-colours) nil 'default) "#888888")))

(defun widgetry-scene-card-face (colour &optional fill state group)
  "The face of a card in COLOUR (a `widgetry-scene-colours' name or a colour
string): a rounded box in it, and a faint wash of it under the text when FILL.
With `neomacs-backdrop' the wash also gets the `:backdrop' of STATE (see
`widgetry-backdrop-for-state'), the rows of one card sharing the key GROUP."
  (let ((c (widgetry-scene--colour-name colour))
        (bg (face-background 'default nil t)))
    `(:box (:line-width -1 :color ,c :corner-radius 5)
           ,@(and fill (color-defined-p c) (color-defined-p bg)
                  (append (list :background
                                (apply #'color-rgb-to-hex
                                       (append (cl-mapcar (lambda (a b) (+ (* 0.85 a) (* 0.15 b)))
                                                          (color-name-to-rgb bg) (color-name-to-rgb c))
                                               '(2))))
                          (widgetry-scene--backdrop c state group))))))

(defun widgetry-scene--backdrop (colour state group)
  "The plist (:backdrop SPEC) for COLOUR and STATE; nil without the feature."
  (when-let* ((spec (widgetry-backdrop-spec (widgetry-backdrop-for-state state) colour group)))
    (list :backdrop spec)))

(defun widgetry-scene-card-body (colour &optional state group)
  "The face of the body rows of a card in COLOUR: its wash, with the backdrop
of STATE and GROUP where `neomacs-backdrop' is available."
  (cl-loop for (k v) on (widgetry-scene-card-face colour t state group) by #'cddr
           unless (eq k :box) append (list k v)))

(defun widgetry-scene-chip (colour &optional state washed)
  "The display of a shader chip in COLOUR, a glowing dot one line high and two
columns wide; STATE `doing' breathes and runs.  WASHED, for a chip on a card
filled with COLOUR's wash, paints that wash behind the dot.  Nil, after an
error warning, when the shader fails."
  (let* ((w (* 2 (frame-char-width))) (h (frame-char-height))
         (rgb (or (color-values (widgetry-scene--colour-name colour)) '(34952 34952 34952)))
         (doing (eq state 'doing))
         (bg (and washed (color-values (plist-get (widgetry-scene-card-face colour t) :background))))
         (key (list rgb doing w h bg)))
    (or (gethash key widgetry-scene--chips)
        (condition-case err
            (let ((id (neomacs-surface-create
                       :width w :height h :animate doing :fps 30
                       :shader (concat widgetry-scene--wgsl-common widgetry-scene--wgsl-chip)
                       :uniforms `((c . ,(vconcat (mapcar (lambda (v) (expt (/ v 65535.0) 2.2)) rgb)
                                                  [1.0]))
                                   (p . ,(vector (if doing 1.0 0.0) (if doing 1.0 0.0) (if bg 1.0 0.0) 0.0))
                                   (b . ,(vconcat (mapcar (lambda (v) (expt (/ v 65535.0) 2.2))
                                                          (or bg '(0 0 0)))
                                                  [1.0]))))))
              (puthash key `(surface :id ,id :width ,w :height ,h :ascent center)
                       widgetry-scene--chips))
          (error (display-warning 'widgetry-scene (format "The chip shader failed: %S" err) :error)
                 nil)))))

(defun widgetry-scene-chip-string (colour &optional state washed)
  "Two spaces showing the chip of COLOUR and STATE (on a wash of COLOUR when
WASHED), then a space, where cards are drawn, so `string-width' is its width;
\"\" elsewhere."
  (if-let* (((widgetry-scene-cards-p)) (chip (widgetry-scene-chip colour state washed)))
      (concat (propertize "  " 'display chip) " ")
    ""))

(defvar widgetry-scene--grids 0
  "The grids drawn so far: with a card's number, the group key of its backdrop.")

(defun widgetry-scene-cards-grid (boxes w rows &optional marks)
  "ROWS lines W columns wide of BOXES, each (LABEL X Y BW BH [COLOUR [SUB]])
in cells: a wash of COLOUR (default `accent') over the box, its label centred in
a rounded box face after a chip, SUB dim under it; a column and a row between
boxes stay blank.  MARKS, each (TEXT X Y), are written into cells no box
covers: the edges between boxes, as text."
  (let ((cells (cl-loop repeat rows collect (make-vector w nil)))
        (grid (cl-incf widgetry-scene--grids))
        (card 0)
        (put (lambda (cells text x y x1)
               (when (< -1 y (length cells))
                 (cl-loop for i below (length text) for c from x below x1
                          do (aset (nth y cells) c (substring text i (1+ i))))))))
    (pcase-dolist (`(,label ,x ,y ,bw ,bh ,colour ,sub) boxes)
      (let* ((colour (or colour 'accent))
             (group (list 'widgetry-card grid (cl-incf card)))
             (wash (widgetry-scene-card-body colour nil group))
             (x0 (max 0 x)) (y0 (max 0 y))
             (x1 (min w (+ x bw (if (>= (+ x bw) w) 0 -1))))
             (y1 (min rows (+ y bh (if (>= (+ y bh) rows) 0 -1))))
             (chip (widgetry-scene-chip-string colour nil t))
             (text (concat chip (propertize (format " %s " label) 'face (list 'bold (widgetry-scene-card-face colour t nil group)))))
             (text (truncate-string-to-width text (max 0 (- x1 x0))))
             (tx (+ x0 (max 0 (/ (- (- x1 x0) (string-width text)) 2))))
             (ty (+ y0 (/ (max 0 (- y1 y0 (if sub 2 1))) 2))))
        (cl-loop for r from y0 below y1
                 do (cl-loop for c from x0 below x1
                             do (aset (nth r cells) c (propertize " " 'face wash))))
        (funcall put cells text tx ty x1)
        (when (and sub (< (1+ ty) y1))
          (let ((s (truncate-string-to-width sub (max 0 (- x1 x0)))))
            (funcall put cells (propertize s 'face (list 'shadow wash))
                     (+ x0 (max 0 (/ (- (- x1 x0) (string-width s)) 2))) (1+ ty) x1)))))
    (pcase-dolist (`(,text ,x ,y) marks)
      (when (and (< -1 x w) (< -1 y rows) (null (aref (nth y cells) x)))
        (funcall put cells text x y w)))
    (mapcar (lambda (line) (mapconcat (lambda (s) (or s " ")) line "")) cells)))

(provide 'widgetry-scene)
;;; widgetry-scene.el ends here
