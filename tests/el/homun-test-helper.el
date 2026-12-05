;;; homun-test-helper.el --- fixtures shared by the ERT files in tests/el -*- lexical-binding: t -*-
;; Not a test file (no -test suffix, so run.sh does not load it as one); tests `(require 'homun-test-helper)'.

(require 'cl-lib)

(defmacro homun-test-with-temp-dir (spec &rest body)
  "Run BODY with VAR bound to a fresh temporary directory, deleted afterwards.
SPEC is (VAR [PREFIX])."
  (declare (indent 1))
  (let ((var (car spec)) (prefix (or (cadr spec) "homun-test")))
    `(let ((,var (make-temp-file ,prefix t)))
       (unwind-protect (progn ,@body) (delete-directory ,var t)))))

(provide 'homun-test-helper)
;;; homun-test-helper.el ends here
