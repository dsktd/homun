;;; neomoon-layout-peek-test.el --- ERT for the peek and pin on SPC w o -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -l tests/el/neomoon-layout-peek-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'cl-lib)
(require 'neomoon-layout)
(require 'neomoon-layout-peek)

(defmacro neomoon-layout-peek-test--in (lock &rest body)
  "Run BODY in a narrow layout, `neomoon-layout-lock' being LOCK, room for a peek.
The transcript and compose windows show buffers with text and a point."
  (declare (indent 1))
  `(let ((neomoon-layout-lock ,lock) (neomoon-layout--force-shape 'narrow)
         (neomoon-layout-phone nil) (neomoon-layout-compose-lines 2)
         (neomoon-layout-peek-min-columns 1) (neomoon-layout-peek-min-lines 1)
         (neomoon-layout-peek--time nil) (neomoon-layout--peek nil)
         (config (current-window-configuration))
         (text (get-buffer-create " *peek-transcript*")))
     (unwind-protect
         (progn
           (with-current-buffer text (erase-buffer) (dotimes (i 40) (insert (format "line %d\n" i))))
           (neomoon-layout--build)
           (let ((neomoon-layout-lock nil)) (neomoon-layout-show text (neomoon-layout-window 'transcript)))
           (set-window-point (neomoon-layout-window 'transcript)
                             (with-current-buffer text (goto-char (point-min)) (forward-line 7) (point)))
           ,@body)
       (setq neomoon-layout--peek nil)
       (let ((ignore-window-parameters t) (neomoon-layout-lock nil))
         (neomoon-layout-lock-apply)
         (set-window-configuration config))
       (kill-buffer text))))

(defun neomoon-layout-peek-test--regions ()
  (sort (mapcar #'car (neomoon-layout--windows)) #'string<))

(ert-deftest neomoon-layout-peek-shows-the-wide-arrangement-and-restores ()
  (dolist (lock '(t nil))
    (neomoon-layout-peek-test--in lock
      (let ((before (neomoon-layout-peek-test--regions))
            (point (window-point (neomoon-layout-window 'transcript))))
        (should (eq 'narrow (neomoon-layout--shape)))
        (let ((neomoon-layout-peek--map-function #'ignore))
          (neomoon-layout-peek))
        (should neomoon-layout--peek)
        (should (eq 'wide (neomoon-layout--shape)))
        (should (neomoon-layout-window 'board))
        (should (neomoon-layout-window 'stage))
        (should-not (neomoon-layout-window 'foot))
        (neomoon-layout-peek-restore)
        (should-not neomoon-layout--peek)
        (should (eq 'narrow (neomoon-layout--shape)))
        (should (equal before (neomoon-layout-peek-test--regions)))
        (should (= point (window-point (neomoon-layout-window 'transcript))))
        (should (equal " *peek-transcript*" (buffer-name (window-buffer (neomoon-layout-window 'transcript)))))
        (should (eq (when lock #'neomoon-layout--keep)
                    (window-parameter (neomoon-layout-window 'board) 'delete-window)))))))

(ert-deftest neomoon-layout-peek-restores-on-the-next-key-through-a-transient-map ()
  (neomoon-layout-peek-test--in t
    (let (map-args)
      (let ((neomoon-layout-peek--map-function (lambda (on-exit) (setq map-args on-exit))))
        (neomoon-layout-peek))
      (should (functionp map-args))
      (should (eq 'wide (neomoon-layout--shape)))
      (funcall map-args)
      (should (eq 'narrow (neomoon-layout--shape))))))

(ert-deftest neomoon-layout-peek-double-tap-pins-until-the-next-one ()
  (neomoon-layout-peek-test--in t
    (let ((now 100.0) (neomoon-layout-peek--map-function #'ignore))
      (cl-letf (((symbol-function 'neomoon-layout-peek--now) (lambda () now)))
        (neomoon-layout-peek)
        (neomoon-layout-peek-restore)          ; the first key of the second tap
        (setq now 100.3)
        (neomoon-layout-peek)
        (should (neomoon-layout-peek-pinned-p))
        (should (string-match-p "pinned" (eval (cadr neomoon-layout-peek-mode-line) t)))
        (should (memq neomoon-layout-peek-mode-line mode-line-misc-info))
        (should (eq 'wide (neomoon-layout--shape)))
        ;; A later SPC w o ends the pin
        (setq now 200.0)
        (neomoon-layout-peek)
        (should-not neomoon-layout--peek)
        (should (eq 'narrow (neomoon-layout--shape)))
        (should-not (eval (cadr neomoon-layout-peek-mode-line) t))))))

(ert-deftest neomoon-layout-peek-slow-second-tap-is-a-plain-peek ()
  (neomoon-layout-peek-test--in t
    (let ((now 100.0) (neomoon-layout-peek--map-function #'ignore))
      (cl-letf (((symbol-function 'neomoon-layout-peek--now) (lambda () now)))
        (neomoon-layout-peek)
        (neomoon-layout-peek-restore)
        (setq now 100.5)
        (neomoon-layout-peek)
        (should neomoon-layout--peek)
        (should-not (neomoon-layout-peek-pinned-p))))))

(ert-deftest neomoon-layout-peek-is-not-saved-as-the-arrangement ()
  (neomoon-layout-peek-test--in t
    (let ((neomoon-layout-peek--map-function #'ignore) (neomoon-layout-saved-file (make-temp-file "peek")))
      (delete-file neomoon-layout-saved-file)
      (neomoon-layout-peek)
      (neomoon-layout--persist)
      (should-not (file-exists-p neomoon-layout-saved-file))
      (neomoon-layout-peek-restore))))

(ert-deftest neomoon-layout-peek-uses-a-child-frame-when-the-frame-is-too-small ()
  (neomoon-layout-peek-test--in t
    (let ((neomoon-layout-peek-min-columns 500) made deleted
          (neomoon-layout-peek--map-function #'ignore)
          (before (neomoon-layout-map)))
      (cl-letf (((symbol-function 'neomoon-layout-peek--make-frame)
                 (lambda () (setq made 'child-frame)))
                ((symbol-function 'neomoon-layout-peek--build-in)
                 (lambda (_frame) nil))
                ((symbol-function 'neomoon-layout-peek--delete-frame)
                 (lambda (frame) (setq deleted frame))))
        (should (eq 'frame (neomoon-layout-peek--mode)))
        (neomoon-layout-peek)
        (should (eq 'child-frame made))
        ;; The frame's own windows are untouched
        (should (equal before (neomoon-layout-map)))
        (neomoon-layout-peek-restore)
        (should (eq 'child-frame deleted))
        (should-not neomoon-layout--peek)))))

(ert-deftest neomoon-layout-peek-falls-back-to-maximize-on-other-shapes ()
  (let ((neomoon-layout--force-shape 'wide) (neomoon-layout-lock t) called
        (config (current-window-configuration)))
    (unwind-protect
        (progn
          (neomoon-layout--build)
          (cl-letf (((symbol-function 'neomoon-leader-maximize) (lambda () (setq called t))))
            (neomoon-layout-peek))
          (should called)
          (should-not neomoon-layout--peek))
      (let ((ignore-window-parameters t) (neomoon-layout-lock nil))
        (neomoon-layout-lock-apply)
        (set-window-configuration config)))))

(ert-deftest neomoon-layout-peek-is-spc-w-o ()
  (require 'neomoon-leader)
  (should (eq 'neomoon-layout-peek
              (plist-get (cdr (transient-get-suffix 'neomoon-leader-window "o")) :command))))

(provide 'neomoon-layout-peek-test)
;;; neomoon-layout-peek-test.el ends here
