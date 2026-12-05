;;; fx-install.el --- a real install of the nm-fx shader and the frame cost with it -*- lexical-binding: t -*-

;; Run by `bin/neom-bench-neomacs fx-install' in a Neomacs GUI frame on a private headless
;; compositor.  It starts a wisp and every mark kind through the real `neomacs-frame-shader', so a
;; WGSL error shows (the install is refused, or Neomacs writes it to stderr), then times forced
;; redisplays with no shader and with the shader on: the GPU frame cost of the effects (P8, P9).

(require 'nm-fx)
(require 'nm-wisp)

(defun fx-install--time (n)
  "Milliseconds a forced redisplay takes, averaged over N."
  (let ((r (benchmark-run n (redisplay t) (accept-process-output nil 0.001))))
    (* 1000.0 (/ (car r) n))))

(defun fx-install-bench (out)
  "Write to OUT whether the shader installed and what a frame costs without and with it."
  (let ((warned nil) (lines nil))
    (advice-add 'display-warning :before (lambda (&rest a) (push (format "%S" a) warned)))
    (setq lines (list (format "available: %s" (nm-fx-available-p)) (format "bare ms/frame: %.2f" (fx-install--time 60))))
    (nm-state-load "session/bench" '((session (state . "running")) (turns) (permissions) (blocks)))
    (nm-wisp-start)
    (dolist (kind '(glow pulse caret led spin))
      (nm-fx-mark kind kind '(40 40 24 24) (nm-fx-rgb 'accent) :duration 30.0))
    (sit-for 1.5)
    (push (format "layers on: %S refused: %S marks: %d wisps: %d" nm-fx--on nm-fx--refused
                  (length nm-fx--marks) (length nm-wisp--wisps))
          lines)
    (push (format "shader ms/frame: %.2f" (fx-install--time 60)) lines)
    (dolist (w warned) (push (concat "warning: " w) lines))
    (with-temp-file out (insert (mapconcat #'identity (nreverse lines) "\n") "\n"))))

(provide 'fx-install)
;;; fx-install.el ends here
