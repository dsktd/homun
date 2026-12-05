;;; neomoon-version-test.el --- ERT for neomoon-version -*- lexical-binding: t -*-
(require 'ert)
(require 'neomoon-version)

(ert-deftest neomoon-version-unknowns-and-copy ()
  "The text names the Elisp's version and the running and staged image."
  (let ((neomoon-version nil) (kill-ring nil))
    (cl-letf (((symbol-function 'claude-update--staged-rev) (lambda () nil))
              ((symbol-function 'claude-update--rev) (lambda (_) "abc1234def")))
      (let ((text (neomoon-version t)))
        (should (string-match-p "elisp abc1234d, running image abc1234d, staged image none" text))
        (should (equal text (car kill-ring)))))))
