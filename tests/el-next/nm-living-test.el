;;; nm-living-test.el --- edit a message of yours, send the word changes -*- lexical-binding: t -*-

(require 'ert)
(require 'nm-living)

(ert-deftest nm-living-diff-compact-marks-the-changed-words-with-context ()
  (should (equal (nm-living-diff-compact "a b c d e f g h" "a b c X e f g h")
                 "… b c {-d-}{+X+} e f …"))
  (should (equal (nm-living-diff-compact "one two" "one two") "")))

(ert-deftest nm-living-the-message-names-the-entry-and-the-change ()
  (should (string-search "user m1: the {-old-}{+new+}" (nm-living-message "m1" "the old" "the new"))))

(ert-deftest nm-living-commit-sends-one-say-and-nothing-when-unchanged ()
  (let (said)
    (cl-letf (((symbol-function 'nm-op-say) (lambda (role text) (push (cons role text) said)))
              ((symbol-function 'quit-window) #'ignore))
      (with-temp-buffer
        (nm-living-mode)
        (setq nm-living--role "r" nm-living--id "m1" nm-living--old "hello world")
        (insert "hello  world")
        (nm-living-commit)
        (should-not said)
        (erase-buffer) (insert "hello there")
        (nm-living-commit)
        (should (equal (caar said) "r"))
        (should (string-search "{-world-}{+there+}" (cdar said)))))))

;;; nm-living-test.el ends here
