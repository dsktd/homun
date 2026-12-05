;;; neomoon-describe-test.el --- ERT for neomoon-describe.el -*- lexical-binding: t -*-
(require 'ert)
(require 'cl-lib)
(require 'neomoon-describe)

(defvar neomoon-describe-tests--hit nil)

(defmacro neomoon-describe-tests--with (answer &rest body)
  "Run BODY in a describe buffer whose ask answers ANSWER (TEXT . ERROR) at once."
  (declare (indent 1))
  `(let ((asked nil))
     (cl-letf (((symbol-function 'neomoon-describe--ask)
                (lambda (q finish) (setq asked q) (funcall finish (car ,answer) (cdr ,answer)) t)))
       (with-temp-buffer
         (neomoon-describe-mode)
         (insert "  a bar at half  ")
         (neomoon-describe-submit)
         ,@body))))

(ert-deftest neomoon-describe-scene ()
  (neomoon-describe-tests--with '("```\n(scene (bar :label \"Half\" :value 0.5))\n```" . nil)
    (should (string-suffix-p "Description:\na bar at half" asked))
    (should (eq major-mode 'neomoon-describe-view-mode))
    (should (equal neomoon-describe--text "a bar at half"))
    (should (string-match-p "Half" (buffer-string)))
    (should-not (string-match-p "(scene" (buffer-string)))))

(ert-deftest neomoon-describe-never-evals ()
  (neomoon-describe-tests--with '("(setq neomoon-describe-tests--hit t)" . nil)
    (should-not neomoon-describe-tests--hit)
    (should (string-match-p "(setq neomoon-describe-tests--hit t)" (buffer-string)))))

(ert-deftest neomoon-describe-error-regenerate-edit ()
  (neomoon-describe-tests--with '(nil . "down")
    (should (string-match-p "Failed: down" (buffer-string)))
    (setq asked nil)
    (neomoon-describe-regenerate)
    (should asked)
    (neomoon-describe-edit)
    (should (eq major-mode 'neomoon-describe-mode))
    (should (equal (buffer-string) "a bar at half"))))

(ert-deftest neomoon-describe-app-plugs-spc-o-n ()
  "The manifest puts SPC o n in the leader's open menu."
  (require 'neomoon-leader)
  (require 'neomoon-app-describe)
  (neomoon-leader--plug-apps)
  (should (eq 'neomoon-describe-buffer
              (plist-get (cdr (transient-get-suffix 'neomoon-leader-open "n")) :command))))
