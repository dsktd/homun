;;; neomoon-plan-test.el --- ERT for neomoon-plan-mode -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'neomoon-layout)
(require 'neomoon-plan)

(defmacro neomoon-plan-test--with (&rest body)
  "Run BODY in the built layout with a transcript, a stage view and a plan doc."
  (declare (indent 0))
  `(let* ((neomoon-layout-lock t) (neomoon-layout-narrow-width 1)
          (neomoon-layout-orientation 'wide)
          (config (current-window-configuration))
          (transcript (generate-new-buffer " plan-transcript"))
          (stage (generate-new-buffer " plan-stage"))
          (doc (generate-new-buffer " plan-doc")))
     (unwind-protect
         (progn
           (set-frame-size nil 120 50)
           (neomoon-layout--build)
           (with-current-buffer doc (setq-local neomoon-doc-mode t))
           (neomoon-layout-show transcript (neomoon-layout-window 'transcript))
           (neomoon-layout-show stage (neomoon-layout-window 'stage))
           ,@body)
       (let ((ignore-window-parameters t) (neomoon-layout-lock nil))
         (when neomoon-plan-mode (neomoon-plan-mode -1))
         (set-frame-parameter nil 'neomoon-layout-plan nil)
         (neomoon-layout-lock-apply)
         (set-window-configuration config)
         (mapc #'kill-buffer (list transcript stage doc))))))

(ert-deftest neomoon-plan-swaps-and-restores ()
  (neomoon-plan-test--with
    (neomoon-plan-mode 1)
    (should (eq doc (window-buffer (neomoon-layout-window 'transcript))))
    (should (eq transcript (window-buffer (neomoon-layout-window 'stage))))
    (should (frame-parameter nil 'neomoon-layout-plan))
    (neomoon-plan-mode -1)
    (should (eq transcript (window-buffer (neomoon-layout-window 'transcript))))
    (should (eq stage (window-buffer (neomoon-layout-window 'stage))))
    (should-not (frame-parameter nil 'neomoon-layout-plan))))

(ert-deftest neomoon-plan-toggle-and-no-doc ()
  (neomoon-plan-test--with
    (neomoon-plan-toggle)
    (should neomoon-plan-mode)
    (neomoon-plan-toggle)
    (should-not neomoon-plan-mode)
    (with-current-buffer doc (setq-local neomoon-doc-mode nil))
    (should-error (neomoon-plan-mode 1) :type 'user-error)
    (should-not neomoon-plan-mode)
    (should (eq transcript (window-buffer (neomoon-layout-window 'transcript))))))

(ert-deftest neomoon-plan-is-not-saved ()
  (neomoon-plan-test--with
    (let ((saved neomoon-layout--state)
          (neomoon-layout-saved-file (make-temp-file "plan-saved")))
      (neomoon-plan-mode 1)
      (neomoon-layout--save)
      (should (eq saved neomoon-layout--state))
      (neomoon-layout--persist)
      (should (zerop (file-attribute-size (file-attributes neomoon-layout-saved-file))))
      (delete-file neomoon-layout-saved-file))))

(ert-deftest neomoon-plan-keyword-detection ()
  (with-temp-buffer
    (insert "#+TITLE: x\n#+plan:\n* a\n")
    (should (neomoon-doc-plan-p)))
  (with-temp-buffer
    (insert "#+PLAN: Off\n")
    (should-not (neomoon-doc-plan-p)))
  (with-temp-buffer
    (insert "#+PLAN: nil\n#+PLAN: t\n")
    (should (neomoon-doc-plan-p)))
  (with-temp-buffer
    (insert "* h\n")
    (should-not (neomoon-doc-plan-p))))

(ert-deftest neomoon-plan-prefers-keyword-doc ()
  (neomoon-plan-test--with
    (let ((other (generate-new-buffer " plan-other")))
      (unwind-protect
          (progn
            (with-current-buffer other (setq-local neomoon-doc-mode t))
            (with-current-buffer doc (insert "#+PLAN: t\n"))
            (should (eq doc (neomoon-plan--doc)))
            (neomoon-plan-mode 1)
            (should (eq doc (window-buffer (neomoon-layout-window 'transcript)))))
        (kill-buffer other)))))

(ert-deftest neomoon-plan-follows-the-shown-document ()
  (neomoon-plan-test--with
    (with-current-buffer doc (insert "#+PLAN: t\n"))
    (neomoon-plan--sync)
    (should-not neomoon-plan-mode)
    (neomoon-layout-show doc (neomoon-layout-window 'stage))
    (neomoon-plan--sync)
    (should neomoon-plan-mode)
    (should (eq doc (window-buffer (neomoon-layout-window 'transcript))))
    (neomoon-layout-show transcript (neomoon-layout-window 'transcript))
    (neomoon-plan--sync)
    (should-not neomoon-plan-mode)
    (should (eq transcript (window-buffer (neomoon-layout-window 'transcript))))))

(ert-deftest neomoon-plan-manual-off-stays-off ()
  (neomoon-plan-test--with
    (with-current-buffer doc (insert "#+PLAN: t\n"))
    (neomoon-layout-show doc (neomoon-layout-window 'stage))
    (neomoon-plan--sync)
    (should neomoon-plan-mode)
    (neomoon-plan-mode -1)
    (neomoon-layout-show doc (neomoon-layout-window 'stage))
    (neomoon-plan--sync)
    (should-not neomoon-plan-mode)))

(ert-deftest neomoon-plan-acts-on-transcript-frame ()
  (neomoon-plan-test--with
    (should (eq (selected-frame) (neomoon-plan--frame)))
    (cl-letf (((symbol-function 'selected-frame) (lambda () nil)))
      (should (eq (window-frame) (neomoon-plan--frame))))))


;;; neomoon-plan-test.el ends here
