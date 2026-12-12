;;; nm-behavior-test.el --- the behaviour menu: each switch and Vibe's layer -*- lexical-binding: t -*-

;; The renderer is stubbed; each switch goes through `nm-settings-set'.

(require 'ert)
(require 'nm-behavior)

(defmacro nm-behavior-test--with (&rest body)
  "Run BODY with fresh state and settings, the renderer stubbed."
  `(let ((nm-state--docs (make-hash-table :test #'equal)) (nm-state--dirty nil) (nm-state--subs nil)
         (nm-fx--on nil) (nm-fx--subs nil) (nm-fx--origin nil) (nm-fx--refused nil)
         (nm-fx--sent (make-hash-table :test #'eq)) (nm-fx--marks nil)
         (nm-sched--pending (make-hash-table :test #'equal))
         (nm-wisp--wisps nil) (nm-wisp--sub nil) (nm-behavior--sub nil)
         (nm-vibe nil) (nm-reduced-motion nil) (nm-wisp-whimsy t)
         (nm-wisp-persona-enabled t) (nm-wisp-persona-per-hour 6) (nm-wisp-persona--active nil))
     (cl-letf (((symbol-function 'nm-fx-available-p) (lambda () t))
               ((symbol-function 'neomacs-frame-shader) (lambda (&rest _) 1.0))
               ((symbol-function 'neomacs-frame-shader-set-uniform) #'ignore))
       (unwind-protect (progn (nm-behavior-start) ,@body)
         (when nm-behavior--sub (nm-unsubscribe nm-behavior--sub))
         (remove-hook 'window-size-change-functions #'nm-behavior--vibe-resize)))))

(ert-deftest nm-behavior-vibe-switches-the-layer-and-is-kept ()
  (nm-behavior-test--with
   (nm-behavior-vibe)
   (should nm-vibe)
   (should (memq 'vibe nm-fx--on))
   (should (eq (alist-get 'nm-vibe (nm-get "ui/settings")) t))
   (nm-behavior-vibe)
   (should-not (memq 'vibe nm-fx--on))))

(ert-deftest nm-behavior-vibe-layer-is-idle-when-off ()
  (nm-behavior-test--with
   (should (eq (nm-behavior--vibe-uniforms) :idle))
   (setq nm-vibe t)
   (should (assq 'va (nm-behavior--vibe-uniforms)))))

(ert-deftest nm-behavior-whimsy-off-stops-recipes ()
  (nm-behavior-test--with
   (setq nm-wisp-persona--active `(("a" (:name "busy" :mood 1) . ,(+ (float-time) 60))))
   (should (nm-wisp-persona--shape "a" 0 '(1 . 1)))
   (nm-behavior-whimsy)
   (should-not nm-wisp-whimsy)
   (should-not (nm-wisp-persona--shape "a" 0 '(1 . 1)))))

(ert-deftest nm-behavior-reduced-motion-flips-the-one-switch ()
  (nm-behavior-test--with
   (nm-behavior-reduced-motion)
   (should nm-reduced-motion)
   (should (eq (alist-get 'nm-reduced-motion (nm-get "ui/settings")) t))))

(ert-deftest nm-behavior-agent-and-rate ()
  (nm-behavior-test--with
   (nm-behavior-agent)
   (should-not nm-wisp-persona-enabled)
   (nm-behavior-rate 0.2)
   (should (= nm-wisp-persona-per-hour 1))))

(ert-deftest nm-behavior-calm-drops-every-recipe ()
  (nm-behavior-test--with
   (setq nm-wisp-persona--active '(("a" (:name "busy" :mood 1) . 1e12)))
   (nm-behavior-calm)
   (should-not nm-wisp-persona--active)))

(ert-deftest nm-behavior-wisps-toggles-the-mode ()
  (nm-behavior-test--with
   (let ((was nm-wisp-mode))
     (unwind-protect
         (progn (nm-behavior-wisps) (should (eq nm-wisp-mode (not was))))
       (nm-wisp-mode (if was 1 -1))))))

(ert-deftest nm-behavior-is-under-the-toggle-menu ()
  (should (transient-get-suffix 'nm-keys-toggle-menu "v")))

(provide 'nm-behavior-test)
;;; nm-behavior-test.el ends here
