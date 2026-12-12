;;; neomoon-tracker-page-test.el --- ERT for the tracker and agents pages -*- lexical-binding: t -*-
;; bin/neom-ert tests/el/neomoon-tracker-page-test.el
(require 'ert)
(require 'neomoon-tracker-page)
(require 'neomoon-agents-page)

(defvar neomoon-tools-tracker-file)

(defconst neomoon-tracker-page-test--org
  "#+TODO: TODO NEXT DOING WAIT | DONE DROP
* repoa
** TODO [#B] First thing :errorwatch:
   :PROPERTIES:
   :ID:       1
   :END:
** DONE Second
   :PROPERTIES:
   :ID:       2
   :END:
")

(defmacro neomoon-tracker-page-test--with (&rest body)
  `(let* ((file (make-temp-file "tracker" nil ".org" neomoon-tracker-page-test--org))
          (neomoon-tools-tracker-file file)
          (neomoon-tracker-page-state "open") neomoon-tracker-page-repo neomoon-tracker-page-tag)
     (unwind-protect (progn ,@body) (delete-file file))))

(ert-deftest neomoon-tracker-page-filters ()
  (neomoon-tracker-page-test--with
   (should (equal (mapcar #'car (neomoon-tracker-page--entries)) '(1)))
   (setq neomoon-tracker-page-state "all")
   (should (equal (mapcar #'car (neomoon-tracker-page--entries)) '(1 2)))
   (setq neomoon-tracker-page-tag "errorwatch")
   (should (equal (mapcar #'car (neomoon-tracker-page--entries)) '(1)))))

(ert-deftest neomoon-tracker-page-set-state ()
  (neomoon-tracker-page-test--with
   (with-temp-buffer
     (neomoon-tracker-page-mode)
     (neomoon-tracker-page-refresh)
     (goto-char (point-min))
     (neomoon-tracker-page-set-state "DONE")
     (should (equal (mapcar #'car (neomoon-tracker-page--entries)) nil)))))

(ert-deftest neomoon-agents-page-rows ()
  (let ((rows (neomoon-agents-page--rows
               (list '(:kind subagent :desc "fix it" :model "haiku" :started nil)))))
    (should (equal (aref (cadr (car rows)) 1) "fix it"))
    (should (equal (aref (cadr (car rows)) 0) "subagent"))))

;;; neomoon-tracker-page-test.el ends here
