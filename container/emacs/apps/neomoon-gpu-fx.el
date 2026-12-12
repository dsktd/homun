;;; neomoon-gpu-fx.el --- The one owner of Neomacs' frame shader, composed from layers -*- lexical-binding: t; -*-

;; This is free and unencumbered software released into the public domain.

;;; Commentary:

;; Neomacs runs one full-frame post shader.  Two things in Neomoon draw with it, the wisps
;; (`neomoon-wisp') and the region effects (`neomoon-region-fx'), so neither installs it: each is a
;; layer, WGSL that defines
;;
;;   fn layer_NAME(p: vec2<f32>, base: vec4<f32>) -> vec4<f32>
;;
;; (P is the pixel in physical pixels, y down; BASE the colour so far) and the uniforms it reads.
;; This file composes the layers' sources into one `mainImage', installs it while any layer is
;; requested and removes it after the last, so an idle frame costs nothing.  A layer is requested
;; with `neomoon-gpu-fx-start' and released with `neomoon-gpu-fx-stop'.
;;
;; The shader's clock (`iTime') restarts at every install; `neomoon-gpu-fx-now' reads it, and
;; `neomoon-gpu-fx-install-hook' runs after an install that replaced a running shader, with the
;; seconds the clock moved back, for layers that keep times.  The wisp layer needs the region
;; layer's slots only when Neomacs allows more than 8 uniform vec4s: an install that is refused for
;; that leaves the region layer out (`neomoon-gpu-fx-regions-p'), and its users keep their overlays.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)

(declare-function neomacs-frame-shader "neomacs-surface")
(declare-function neomacs-frame-shader-set-uniform "neomacs-surface")
(declare-function neomacs-frame-shader-set-uniforms "neomacs-surface")
(declare-function neomoon-has "neomoon-host")
(declare-function neomoon-slot-quiet-p "neomoon-slot")
(defvar neomoon-neomacs-fx)
(defvar neomoon-slot-idle-render)

(defconst neomoon-gpu-fx--order '(regions wisp label swarm) "Layers, bottom first.")
(defvar neomoon-gpu-fx--layers nil "Alist NAME -> (SOURCE . UNIFORM-INITS) of the layers started so far.")
(defvar neomoon-gpu-fx--requested nil "Layers asked for.")
(defvar neomoon-gpu-fx--included nil "Layers in the installed shader.")
(defvar neomoon-gpu-fx--origin nil "`float-time' of the install, or nil without a shader.")
(defvar neomoon-gpu-fx--no-regions nil "Non-nil once Neomacs refused the region layer's uniforms.")
(defvar neomoon-gpu-fx--no-label nil "Non-nil once an install was refused with the label layer, which then stays out.")
(defvar neomoon-gpu-fx-install-hook nil
  "Functions called with DELTA after an install that replaced a running shader.
DELTA is how many seconds the shader's clock went back.")

(defconst neomoon-gpu-fx--lead 0.025
  "Seconds iTime runs ahead of the wall clock.
It is dated to when a frame reaches the screen.")

(defun neomoon-gpu-fx-now ()
  "Seconds on the shader's clock, as the next frame will see it."
  (if neomoon-gpu-fx--origin
      (+ (- (float-time) neomoon-gpu-fx--origin) neomoon-gpu-fx--lead)
    0.0))

(defun neomoon-gpu-fx-origin ()
  "`float-time' when the shader was installed, or nil."
  neomoon-gpu-fx--origin)

(defun neomoon-gpu-fx-regions-p ()
  "Non-nil unless Neomacs refused the region layer."
  (not neomoon-gpu-fx--no-regions))

(defun neomoon-gpu-fx-available-p ()
  "Non-nil where a frame shader can be drawn."
  (and (bound-and-true-p neomoon-neomacs-fx)
       (or (not (fboundp 'neomoon-slot-quiet-p)) (not (neomoon-slot-quiet-p))
           (bound-and-true-p neomoon-slot-idle-render))
       (fboundp 'neomacs-frame-shader)
       (seq-some #'display-graphic-p (frame-list))
       (require 'neomoon-host nil t) (neomoon-has 'gpu-fx)))

(defun neomoon-gpu-fx--compose (ids)
  "The source and uniform inits of the layers IDS, in `neomoon-gpu-fx--order'."
  (let ((ids (seq-filter (lambda (id) (memq id ids)) neomoon-gpu-fx--order)))
    (cons (concat (mapconcat (lambda (id) (cadr (assq id neomoon-gpu-fx--layers))) ids "\n")
                  "\nfn mainImage(fragCoord: vec2<f32>) -> vec4<f32> {
  let res = u.iResolution.xy;
  let p = vec2<f32>(fragCoord.x, res.y - fragCoord.y);
  var c = textureSample(iChannel0, iChannel0Sampler, p / res);\n"
                  (mapconcat (lambda (id) (format "  c = layer_%s(p, c);\n" id)) ids "")
                  "  return c;\n}\n")
          (mapcan (lambda (id) (copy-sequence (cddr (assq id neomoon-gpu-fx--layers)))) ids))))

(defun neomoon-gpu-fx--install (ids)
  "Install the composed shader of IDS; non-nil on success, else signal the error."
  (let ((src (neomoon-gpu-fx--compose ids)) (was neomoon-gpu-fx--origin))
    ;; A Neomacs that dates iTime from an epoch it hands back gives the shader's true zero; an
    ;; older one returns nil and the clock read after the (asynchronous) install stands in, late
    ;; by the install's latency.
    (let ((epoch (neomacs-frame-shader (car src) nil (cdr src))))
      (setq neomoon-gpu-fx--included ids
            neomoon-gpu-fx--origin (if (floatp epoch) epoch (float-time))))
    (when was (run-hook-with-args 'neomoon-gpu-fx-install-hook (- neomoon-gpu-fx--origin was)))
    t))

(defun neomoon-gpu-fx-define (id source inits)
  "Register layer ID (WGSL SOURCE, uniform INITS) without requesting it.
The wisp layer brings a defined `label' layer along when Neomacs allows the
extra uniforms, so define it before the wisp starts."
  (setf (alist-get id neomoon-gpu-fx--layers) (cons source inits)))

(defun neomoon-gpu-fx-included-p (id)
  "Non-nil when layer ID is in the installed shader."
  (and (memq id neomoon-gpu-fx--included) t))

(defun neomoon-gpu-fx--wanted ()
  "The layers to install; the wisp brings the region and label layers if allowed."
  (let ((want (remq (and neomoon-gpu-fx--no-label 'label) neomoon-gpu-fx--requested)))
    (when (and (memq 'wisp want) (not neomoon-gpu-fx--no-regions))
      (dolist (id (if neomoon-gpu-fx--no-label '(regions) '(label regions)))
        (when (assq id neomoon-gpu-fx--layers) (push id want))))
    want))

(defun neomoon-gpu-fx--refit ()
  "Install what is requested."
  (let ((want (neomoon-gpu-fx--wanted)))
    (cond ((null want)
           (when neomoon-gpu-fx--origin (ignore-errors (neomacs-frame-shader nil)))
           (setq neomoon-gpu-fx--included nil neomoon-gpu-fx--origin nil))
          ((seq-set-equal-p want neomoon-gpu-fx--included) t)
          ((and neomoon-gpu-fx--included (cl-subsetp want neomoon-gpu-fx--included)) t)
          ;; Over budget: the label is the least important layer, so it goes and the rest stays.
          (t (condition-case err (neomoon-gpu-fx--install (seq-uniq want))
               (error (unless (memq 'label want) (signal (car err) (cdr err)))
                      (neomoon-gpu-fx--report err)
                      (setq neomoon-gpu-fx--no-label t)
                      (neomoon-gpu-fx--install (seq-uniq (remq 'label want)))))))))

(declare-function claude-errwatch-record "claude-errwatch")

(defun neomoon-gpu-fx--report (err)
  "Hand the refused install ERR, with the layers wanted, to the error watch."
  (when (fboundp 'claude-errwatch-record)
    (claude-errwatch-record
     "error" "neomoon-gpu-fx--refit"
     (list 'neomoon-gpu-fx-refused
           (format "layers %S refused: %s" (neomoon-gpu-fx--wanted) (error-message-string err))))))

(defun neomoon-gpu-fx-retry ()
  "Allow the region layer again and refit.
Return the included layers, else the error text."
  (setq neomoon-gpu-fx--no-regions nil neomoon-gpu-fx--no-label nil)
  (condition-case err (progn (neomoon-gpu-fx--refit) neomoon-gpu-fx--included)
    (error (neomoon-gpu-fx--report err)
           (setq neomoon-gpu-fx--no-regions t)
           (error-message-string err))))

(defun neomoon-gpu-fx-set-uniforms (alist)
  "Write the uniforms of ALIST, (NAME . VALUE) each, in one frame.
Older builds lack `neomacs-frame-shader-set-uniforms'; they get one call
per uniform.  Signals when the shader is gone."
  (if (fboundp 'neomacs-frame-shader-set-uniforms)
      (neomacs-frame-shader-set-uniforms alist)
    (pcase-dolist (`(,name . ,value) alist)
      (neomacs-frame-shader-set-uniform name value))))

(defun neomoon-gpu-fx-start (id source inits)
  "Request layer ID (WGSL SOURCE, uniform INITS); non-nil when drawn.
INITS are as for `neomacs-frame-shader'.  On failure nothing stays
requested: the caller falls back.  A refusal that costs the region layer
its slots leaves it out, reported to the error watch, until
`neomoon-gpu-fx-retry'.  Asked again with another SOURCE (a live reload), a
running shader is installed again with it."
  (if (memq id neomoon-gpu-fx--requested)
      (progn (unless (equal source (car (alist-get id neomoon-gpu-fx--layers)))
               (setf (alist-get id neomoon-gpu-fx--layers) (cons source inits))
               (when (memq id neomoon-gpu-fx--included)
                 (neomoon-gpu-fx--install neomoon-gpu-fx--included)))
             t)
    (setf (alist-get id neomoon-gpu-fx--layers) (cons source inits))
    (push id neomoon-gpu-fx--requested)
    (condition-case err (neomoon-gpu-fx--refit)
      (error
       ;; The region layer is what can fail: its slots (40 vec4s in a build with
       ;; SURFACE_USER_UNIFORM_SLOTS = 40) or its WGSL may be refused.  Without it the wisps
       ;; (8 alone) still work; the cause goes to the error watch and `neomoon-gpu-fx-retry' tries again.
       (when (memq 'regions (neomoon-gpu-fx--wanted))
         (neomoon-gpu-fx--report err)
         (setq neomoon-gpu-fx--no-regions t))
       (unless (and (eq id 'wisp) neomoon-gpu-fx--no-regions
                    (condition-case nil (neomoon-gpu-fx--refit) (error nil)))
         (setq neomoon-gpu-fx--requested (delq id neomoon-gpu-fx--requested))
         (signal (car err) (cdr err)))
       t))))

(defun neomoon-gpu-fx-stop (id)
  "Release layer ID; the shader goes with the last one."
  (when (memq id neomoon-gpu-fx--requested)
    (setq neomoon-gpu-fx--requested (delq id neomoon-gpu-fx--requested))
    (ignore-errors (neomoon-gpu-fx--refit))))

(provide 'neomoon-gpu-fx)
;;; neomoon-gpu-fx.el ends here
