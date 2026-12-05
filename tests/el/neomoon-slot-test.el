;;; neomoon-slot-test.el --- A/B slots: which one is active, and what the idle one refuses -*- lexical-binding: t -*-

(require 'ert)
(require 'neomoon-slot)

(defmacro neomoon-slot-test--with (slot use &rest body)
  "Run BODY as slot SLOT with USE in the use file (nil: no file)."
  (declare (indent 2))
  `(let* ((dir (make-temp-file "slot" t))
          (neomoon-slot-use-file (expand-file-name "use" dir))
          (process-environment (cons (concat "NEOMOON_SLOT=" ,slot) process-environment))
          (neomoon-slot--state nil)
          (neomoon-slot-change-hook nil)
          (neomoon-draft-dir neomoon-draft-dir))
     (unwind-protect
         (progn (when ,use (with-temp-file neomoon-slot-use-file (insert ,use "\n")))
                ,@body)
       (delete-directory dir t))))

(ert-deftest neomoon-slot-active-follows-use ()
  (neomoon-slot-test--with "a" nil (should (neomoon-slot-active-p)))
  (neomoon-slot-test--with "a" "neomacs" (should (neomoon-slot-active-p)))
  (neomoon-slot-test--with "a" "b" (should-not (neomoon-slot-active-p)))
  (neomoon-slot-test--with "b" "b" (should (neomoon-slot-active-p)))
  (neomoon-slot-test--with "b" "neomacs" (should-not (neomoon-slot-active-p)))
  (neomoon-slot-test--with "b" "gnu" (should-not (neomoon-slot-active-p)))
  (neomoon-slot-test--with "b" nil (should (equal (neomoon-slot-bus-name) "b"))))

(ert-deftest neomoon-slot-idle-is-quiet ()
  (neomoon-slot-test--with "b" "neomacs"
    (let ((neomoon-slot--own-drafts "/tmp/own-drafts/"))
      (neomoon-slot--apply)
      (should (neomoon-slot-quiet-p))
      (should (equal neomoon-draft-dir "/tmp/own-drafts/"))
      (should-not (neomoon-slot--silent (lambda () 'sent)))
      (should-error (neomoon-slot--refused (lambda () 'written)) :type 'user-error)
      (should (neomoon-slot--paused (lambda () nil)))
      (let ((neomoon-slot-idle-render t)) (should-not (neomoon-slot--paused (lambda () nil))))
      ;; The switch: b becomes active and takes the shared drafts back
      (with-temp-file neomoon-slot-use-file (insert "b\n"))
      (neomoon-slot--apply)
      (should-not (neomoon-slot-quiet-p))
      (should (equal neomoon-draft-dir neomoon-slot--shared-drafts))
      (should (eq (neomoon-slot--silent (lambda () 'sent)) 'sent))
      (should (eq (neomoon-slot--refused (lambda () 'written)) 'written)))))

(ert-deftest neomoon-slot-badge-names-the-slot ()
  (neomoon-slot-test--with "a" "neomacs"
    (should (equal (neomoon-slot-badge) " A "))
    (should (eq (get-text-property 1 'face (neomoon-slot-badge)) 'neomoon-slot-badge)))
  (neomoon-slot-test--with "b" "neomacs"
    (should (equal (neomoon-slot-badge) " B dev "))
    (should (eq (get-text-property 1 'face (neomoon-slot-badge)) 'neomoon-slot-badge-idle))))

;;; neomoon-slot-test.el ends here
