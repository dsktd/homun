;;; neomoon-foot-test.el --- ERT for the foot window -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -l tests/el/neomoon-foot-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'cl-lib)
(require 'neomoon-layout)
(require 'neomoon-foot)

(defmacro neomoon-foot-test--in (shape &rest body)
  "Build the layout of SHAPE in the frame, run BODY, put the windows back."
  (declare (indent 1))
  `(let ((neomoon-layout-lock t) (neomoon-layout--force-shape ,shape)
         (neomoon-layout-phone nil) (neomoon-layout-compose-lines 2)
         (config (current-window-configuration)))
     (unwind-protect (progn (neomoon-layout--build) ,@body)
       (let ((ignore-window-parameters t) (neomoon-layout-lock nil))
         (neomoon-layout-lock-apply)
         (set-window-configuration config)))))

(ert-deftest neomoon-foot-narrow-and-portrait-have-it-at-the-bottom ()
  (dolist (shape '(narrow portrait))
    (dolist (lines '(1 3))
      (let ((neomoon-layout-foot-lines lines))
        (neomoon-foot-test--in shape
          (let ((foot (neomoon-layout-window 'foot)))
            (should (window-live-p foot))
            (should (= lines (window-total-height foot)))
            (should-not (window-in-direction 'below foot))
            (should (window-parameter foot 'no-other-window))
            (should (window-dedicated-p foot))
            (should (window-parameter foot 'no-delete-other-windows))
            (with-selected-window (neomoon-layout-window 'transcript) (delete-other-windows))
            (should (window-live-p foot))))))))

(ert-deftest neomoon-foot-height-is-held-to-one-to-six ()
  (let ((neomoon-layout-foot-lines 0)) (should (= 1 (neomoon-layout-foot-height))))
  (let ((neomoon-layout-foot-lines 9)) (should (= 6 (neomoon-layout-foot-height)))))

(ert-deftest neomoon-foot-wide-has-none ()
  (neomoon-foot-test--in 'wide
    (should-not (neomoon-layout-window 'foot))))

(ert-deftest neomoon-foot-text-joins-the-essentials ()
  (let ((neomoon-foot-segments
         (list (lambda () "R1 train") (lambda () "5h 10%") (lambda () nil)
               (lambda () (error "boom")) #'neomoon-foot--build))
        (neomoon-foot-build-function nil))
    (should (equal "R1 train  ·  5h 10%  ·  ?" (substring-no-properties (neomoon-foot-text))))
    (let ((neomoon-foot-build-function (lambda () "build 40%")))
      (should (string-suffix-p "build 40%" (neomoon-foot-text))))))

(ert-deftest neomoon-foot-redraws-only-when-the-text-changed ()
  (let* ((neomoon-foot--text nil) (n 0)
        (neomoon-foot-segments (list (lambda () (format "n=%d" n)))))
    (unwind-protect
        (progn
          (should (neomoon-foot-update))
          (should-not (neomoon-foot-update))
          (setq n 1)
          (should (neomoon-foot-update))
          (with-current-buffer neomoon-foot-buffer
            (should (equal "n=1" (buffer-string)))))
      (kill-buffer neomoon-foot-buffer))))

(ert-deftest neomoon-foot-idle-redraw-does-not-bring-back-a-killed-buffer ()
  (let ((neomoon-foot--text nil) (job nil)
        (neomoon-foot-segments (list (lambda () "x"))))
    (get-buffer-create neomoon-foot-buffer)
    (cl-letf (((symbol-function 'neomoon-sched-after-idle)
               (lambda (_secs fn &rest _) (setq job fn))))
      (neomoon-foot--event))
    (kill-buffer neomoon-foot-buffer)
    (funcall job)
    (should-not (get-buffer neomoon-foot-buffer))))

(ert-deftest neomoon-foot-has-no-timer ()
  (should-not (cl-some (lambda (tm) (string-match-p "neomoon-foot" (format "%S" (timer--function tm))))
                       (append timer-list timer-idle-list)))
  (let ((neomoon-foot-segments nil)) (neomoon-foot-update))
  (should-not (cl-some (lambda (tm) (string-match-p "neomoon-foot" (format "%S" (timer--function tm))))
                       (append timer-list timer-idle-list)))
  (when (get-buffer neomoon-foot-buffer) (kill-buffer neomoon-foot-buffer)))

(ert-deftest neomoon-foot-errors-and-gpu-segments ()
  (let ((neomoon-foot-errors-function (lambda () 3)) (neomoon-foot-gpu-function (lambda () t)))
    (should (equal "3 err" (substring-no-properties (neomoon-foot--errors))))
    (should (equal "GPU busy" (substring-no-properties (neomoon-foot--gpu)))))
  (let ((neomoon-foot-errors-function (lambda () 0)) (neomoon-foot-gpu-function #'ignore))
    (should (eq 'shadow (get-text-property 0 'face (neomoon-foot--errors))))
    (should (equal "GPU idle" (substring-no-properties (neomoon-foot--gpu))))))

(ert-deftest neomoon-foot-a-saved-layout-without-it-gets-one ()
  (neomoon-foot-test--in 'narrow
    (let ((ignore-window-parameters t))
      (delete-window (neomoon-layout-window 'foot)))
    (should-not (neomoon-layout-window 'foot))
    (should (neomoon-layout--ensure-foot))
    (should (neomoon-layout-window 'foot))
    (should (equal (neomoon-layout--regions-of-frame)
                   (sort (delq 'foot (mapcar #'car (neomoon-layout--windows))) #'string<)))))

(ert-deftest neomoon-foot-a-burst-of-records-redraws-once ()
  "Each error record fires the event; the errors segment reads a file, so one redraw may follow."
  (let* ((neomoon-foot--text nil) (reads 0) (jobs nil)
        (neomoon-foot-segments (list (lambda () (cl-incf reads) "x"))))
    (get-buffer-create neomoon-foot-buffer)
    (unwind-protect
        (cl-letf (((symbol-function 'neomoon-sched-after-idle)
                   (lambda (_s fn name &rest _) (unless (member name jobs) (push name jobs) (funcall fn)))))
          (dotimes (_ 50) (neomoon-foot--event))
          (should (= reads 1)))
      (kill-buffer neomoon-foot-buffer))))

(provide 'neomoon-foot-test)
;;; neomoon-foot-test.el ends here
