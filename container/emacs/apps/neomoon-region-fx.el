;;; neomoon-region-fx.el --- Region effects: rects of the frame lit, pulsed or dimmed on the GPU -*- lexical-binding: t; -*-

;; This is free and unencumbered software released into the public domain.

;;; Commentary:

;; One small layer of the frame shader (`neomoon-gpu-fx'): up to `neomoon-region-fx-slots' rects in
;; frame pixels, each with an effect kind, a colour, a start and an end.  Elisp writes a rect once
;; (two uniform vec4s) when an effect begins and once when it ends; the shader animates it from
;; its start time, so nothing is pushed per frame, and with no effect live the shader is gone and
;; the frame costs what it did before.
;;
;;   (neomoon-region-fx-add KIND RECT RGB &key duration strength)  ->  handle, or nil
;;   (neomoon-region-fx-release HANDLE)                            ends a `hold' effect
;;   (neomoon-region-fx-rect WINDOW BEG END)                       the frame rect of a buffer range
;;
;; KIND is `glow' (RGB laid over the rect, STRENGTH fading to nothing over DURATION), `pulse' (the
;; same, rising fast first) or `hold' (RGB, a background, drawn over the rect darker toward its
;; corners until released: a dim with a vignette).  RECT is (X Y W H) in frame pixels.  The handle
;; is nil whenever the layer cannot draw (GNU Emacs, no GPU, a Neomacs that allows only 8 uniform
;; vec4s, all slots busy): the caller then does what it did before, with overlays.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'neomoon-gpu-fx)
(require 'neomoon-sched)

(declare-function neomacs-frame-shader-set-uniform "neomacs-surface")

(defconst neomoon-region-fx-slots 14 "Rects at a time (28 vec4s: with wisp 8 and label 3 the shader stays within 40).")
(defconst neomoon-region-fx--kinds '((glow . 1) (pulse . 2) (hold . 3)))
(defconst neomoon-region-fx--rest 0.6 "Seconds after its end that a slot stays taken (a hold fades out).")
(defvar neomoon-region-fx--live (make-vector neomoon-region-fx-slots nil)
  "Slot -> its live effect.
A plist :slot :rect :kind :rgb :strength :start :end (`float-time').")

(defun neomoon-region-fx--source ()
  "The layer's WGSL: one `region' per slot."
  (concat "
fn region(p: vec2<f32>, s: f32, a: vec4<f32>, b: vec4<f32>, base: vec4<f32>) -> vec4<f32> {
  let kind = floor(b.z / 262144.0);
  if (kind < 0.5) { return base; }
  let code = b.z - kind * 262144.0;
  let rgb = vec3<f32>(code - floor(code / 64.0) * 64.0,
                      floor(code / 64.0) - floor(code / 4096.0) * 64.0,
                      floor(code / 4096.0)) / 63.0;
  let q = p - a.xy * s;
  let size = a.zw * s;
  if (q.x < 0.0 || q.y < 0.0 || q.x > size.x || q.y > size.y) { return base; }
  let t = u.iTime - b.x;
  let x = t / max(b.y - b.x, 0.001);
  let live = x >= 0.0 && x < 1.0;
  var e = 0.0;
  if (kind < 1.5) { e = select(0.0, (1.0 - x) * (1.0 - x), live); }
  else if (kind < 2.5) { e = select(0.0, (1.0 - x) * min(1.0, x / 0.12), live); }
  else { e = clamp(t / 0.5, 0.0, 1.0) * clamp((b.y - u.iTime) / 0.5, 0.0, 1.0); }
  var k = b.w * e;
  if (kind > 2.5) {
    let uv = q / size - vec2<f32>(0.5, 0.5);
    k = k * (0.75 + 0.25 * clamp(dot(uv, uv) * 3.0, 0.0, 1.0));
  }
  return vec4<f32>(mix(base.rgb, rgb, k), base.a);
}

fn layer_regions(p: vec2<f32>, base: vec4<f32>) -> vec4<f32> {
  let s = max(u.iResolution.z, 1.0);
  var c = base;\n"
          (mapconcat (lambda (i) (format "  c = region(p, s, u_ra%d(), u_rb%d(), c);\n" i i))
                     (number-sequence 0 (1- neomoon-region-fx-slots)) "")
          "  return c;\n}\n"))

(defun neomoon-region-fx--inits ()
  "Every slot empty."
  (cl-loop for i below neomoon-region-fx-slots
           append (list (cons (intern (format "ra%d" i)) [0 0 0 0])
                        (cons (intern (format "rb%d" i)) [0 0 0 0]))))

(setf (alist-get 'regions neomoon-gpu-fx--layers)
      (cons (neomoon-region-fx--source) (neomoon-region-fx--inits)))

(defun neomoon-region-fx--pack (kind rgb)
  "KIND (a symbol) and RGB (three floats) as one integer float.
Three 6-bit channels, then the kind."
  (float (+ (cl-loop for ch below 3 for scale = 1 then (* scale 64)
                     sum (* scale (round (* 63 (max 0.0 (min 1.0 (aref rgb ch)))))))
            (* 262144 (cdr (assq kind neomoon-region-fx--kinds))))))

(defun neomoon-region-fx--write (e)
  "Write effect E's uniforms, or clear its slot's when E has ended.
Signals when the shader is gone."
  (let* ((i (plist-get e :slot)) (o neomoon-gpu-fx--origin))
    (neomacs-frame-shader-set-uniform (intern (format "ra%d" i))
                                      (if (plist-get e :gone) [0 0 0 0] (apply #'vector (plist-get e :rect))))
    (neomacs-frame-shader-set-uniform
     (intern (format "rb%d" i))
     (if (plist-get e :gone) [0 0 0 0]
       (vector (- (plist-get e :start) o) (- (plist-get e :end) o)
               (neomoon-region-fx--pack (plist-get e :kind) (plist-get e :rgb))
               (plist-get e :strength))))))

(defun neomoon-region-fx--live-list ()
  (delq nil (append neomoon-region-fx--live nil)))

(defun neomoon-region-fx--reset ()
  "Forget every effect and release the layer."
  (fillarray neomoon-region-fx--live nil)
  (neomoon-sched-cancel 'region-fx-sweep)
  (neomoon-gpu-fx-stop 'regions))

(defun neomoon-region-fx--sweep ()
  "Free the effects that ended; with none left, release the layer."
  (let ((now (float-time)))
    (dolist (e (neomoon-region-fx--live-list))
      (when (> now (+ (plist-get e :end) neomoon-region-fx--rest))
        (aset neomoon-region-fx--live (plist-get e :slot) nil)
        (condition-case nil (neomoon-region-fx--write (plist-put (copy-sequence e) :gone t))
          (error nil))))
    (unless (neomoon-region-fx--live-list) (neomoon-region-fx--reset))))

(defun neomoon-region-fx--rebase (_delta)
  "The shader's clock restarted: write every live effect again."
  (dolist (e (neomoon-region-fx--live-list))
    (condition-case nil (neomoon-region-fx--write e) (error nil))))
(add-hook 'neomoon-gpu-fx-install-hook #'neomoon-region-fx--rebase)

(defun neomoon-region-fx-available-p ()
  "Non-nil where `neomoon-region-fx-add' can draw."
  (and (neomoon-gpu-fx-regions-p) (neomoon-gpu-fx-available-p)))

(defun neomoon-region-fx-add (kind rect rgb &rest props)
  "Start an effect of KIND over RECT (X Y W H, frame pixels) in RGB.
Return a handle, or nil: nothing was drawn, so do it the old way.
PROPS: `:duration' seconds (default 1; a `hold' ends only by
`neomoon-region-fx-release'), `:strength' 0 to 1 (default 0.3), `:delay'
seconds before it starts (default 0)."
  (when (and (neomoon-region-fx-available-p) rect (> (nth 2 rect) 0) (> (nth 3 rect) 0))
    (when-let* ((i (seq-position neomoon-region-fx--live nil)))
      (let* ((now (+ (float-time) (or (plist-get props :delay) 0.0)))
             (e (list :slot i :rect rect :kind kind :rgb rgb
                      :strength (float (or (plist-get props :strength) 0.3))
                      :start now
                      :end (if (eq kind 'hold) (+ now 1e6) (+ now (or (plist-get props :duration) 1.0))))))
        (condition-case nil
            (progn
              (neomoon-gpu-fx-start 'regions (neomoon-region-fx--source) (neomoon-region-fx--inits))
              (neomoon-region-fx--write e)
              (aset neomoon-region-fx--live i e)
              (neomoon-sched-every 1 #'neomoon-region-fx--sweep 'region-fx-sweep)
              e)
          (error (neomoon-region-fx--reset) nil))))))

(defun neomoon-region-fx-release (handle)
  "End the `hold' effect HANDLE: it fades out and the slot frees itself."
  (when (and handle (eq (aref neomoon-region-fx--live (plist-get handle :slot)) handle))
    (plist-put handle :end (float-time))
    (condition-case nil (neomoon-region-fx--write handle) (error (neomoon-region-fx--reset)))))

(defun neomoon-region-fx-rect (window beg end &optional tight)
  "The frame rect (X Y W H) of the lines BEG to END of WINDOW, full width.
Nil when out of view.  With TIGHT, END is exclusive and a range on one row
is only as wide as its text."
  (when-let* ((top (pos-visible-in-window-p beg window t))
              (bottom (pos-visible-in-window-p
                       (if tight (min end (point-max)) (max beg (min end (1- (point-max))))) window t))
              (edges (window-inside-pixel-edges window)))
    (let ((h (frame-char-height (window-frame window))))
      (if (and tight (= (nth 1 top) (nth 1 bottom)))
          (list (+ (nth 0 edges) (nth 0 top)) (+ (nth 1 edges) (nth 1 top))
                (max 1 (- (nth 0 bottom) (nth 0 top))) h)
        (list (nth 0 edges) (+ (nth 1 edges) (nth 1 top))
              (- (nth 2 edges) (nth 0 edges)) (+ h (- (nth 1 bottom) (nth 1 top))))))))

(when (fboundp 'neomoon-sched-retime) (neomoon-sched-retime 'region-fx-sweep 1))

(provide 'neomoon-region-fx)
;;; neomoon-region-fx.el ends here
