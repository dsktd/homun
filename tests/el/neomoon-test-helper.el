;;; neomoon-test-helper.el --- fixtures shared by the ERT files in tests/el -*- lexical-binding: t -*-
;; Not a test file (no -test suffix, so run.sh does not load it as one); tests `(require 'neomoon-test-helper)'.

(require 'cl-lib)

(defmacro neomoon-test-with-temp-dir (spec &rest body)
  "Run BODY with VAR bound to a fresh temporary directory, deleted afterwards.
SPEC is (VAR [PREFIX])."
  (declare (indent 1))
  (let ((var (car spec)) (prefix (or (cadr spec) "homun-test")))
    `(let ((,var (make-temp-file ,prefix t)))
       (unwind-protect (progn ,@body) (delete-directory ,var t)))))

;; The facelift puts advice on the transcript's drawing at load, and any test file that loads
;; `neomoon' leaves it on for the files that run after it in the same Emacs.  A test of the
;; unstyled drawing runs under this.
(defmacro neomoon-test-without-facelift (&rest body)
  "Run BODY with the facelift's advice off, back on afterwards."
  (declare (indent 0))
  `(let ((advice (and (boundp 'neomoon-facelift--advice) neomoon-facelift--advice)))
     (dolist (a advice) (advice-remove (nth 0 a) (nth 2 a)))
     (unwind-protect (progn ,@body)
       (dolist (a advice) (advice-add (nth 0 a) (nth 1 a) (nth 2 a))))))

(provide 'neomoon-test-helper)
;;; neomoon-test-helper.el ends here
