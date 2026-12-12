;;; nm-plan-test.el --- the plan view: a document in main, the talk in stage -*- lexical-binding: t -*-

(require 'ert)
(require 'org)
(require 'nm-plan)

(defmacro nm-plan-test--with (&rest body)
  "Run BODY with the frame to itself, a plan buffer PLAN and a plain one."
  `(let ((nm-state--docs (make-hash-table :test #'equal)) (nm-state--dirty nil)
         (nm-state--subs nil) (nm-view--live nil) (nm-region--defaults nil)
         (nm-sched--pending (make-hash-table :test #'equal))
         (nm-plan--doc nil) (nm-plan--declined nil)
         (plan (generate-new-buffer " plan")) (plain (generate-new-buffer " plain")))
     (with-current-buffer plan (org-mode) (insert "#+PLAN: x\n* Goal\n"))
     (with-current-buffer plain (org-mode) (insert "* Nothing\n"))
     (save-window-excursion
       (unwind-protect (progn (nm-region-apply 'wide) ,@body)
         (nm-plan-mode -1)
         (delete-other-windows)
         (kill-buffer plan) (kill-buffer plain)))))

(ert-deftest nm-plan-doc-p-wants-the-plan-line-in-org ()
  (nm-plan-test--with
   (should (nm-plan-doc-p plan))
   (should-not (nm-plan-doc-p plain))))

(ert-deftest nm-plan-mode-swaps-main-and-stage-and-back ()
  (nm-plan-test--with
   (let ((talk (window-buffer (nm-region-window 'main))))
     (nm-plan-mode 1)
     (should (eq (window-buffer (nm-region-window 'main)) plan))
     (should (eq (window-buffer (nm-region-window 'stage)) talk))
     (nm-plan-mode -1)
     (should (eq (window-buffer (nm-region-window 'main)) talk))
     (should-not (eq (window-buffer (nm-region-window 'stage)) talk)))))

(ert-deftest nm-plan-mode-without-a-document-refuses-and-stays-off ()
  (nm-plan-test--with
   (kill-buffer plan)
   (should-error (nm-plan-mode 1) :type 'user-error)
   (should-not nm-plan-mode)
   (setq plan (generate-new-buffer " plan"))))

(ert-deftest nm-plan-a-shown-plan-turns-it-on-once-and-off-stays-off ()
  (nm-plan-test--with
   (set-window-buffer (nm-region-window 'foot) plan)
   (nm-plan--sync)
   (should nm-plan-mode)
   (nm-plan-mode -1)
   (set-window-buffer (nm-region-window 'foot) plan)
   (nm-plan--sync)
   (should-not nm-plan-mode)))

;;; nm-plan-test.el ends here
