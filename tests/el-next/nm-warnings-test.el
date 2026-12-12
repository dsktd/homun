;;; nm-warnings-test.el --- resolved warnings leave *Warnings* -*- lexical-binding: t -*-

(require 'ert)
(require 'nm-warnings)

(ert-deftest nm-warnings-resolved-entries-leave-and-others-stay ()
  (let ((nm-state--docs (make-hash-table :test #'equal)) (nm-state--dirty nil) (nm-state--subs nil))
    (when (get-buffer "*Warnings*") (kill-buffer "*Warnings*"))
    (advice-add 'display-warning :around #'nm-warnings--tag)
    (unwind-protect
        (progn
          (display-warning 'nm-test "first problem" :warning)
          (display-warning 'nm-test "second problem" :warning)
          (let ((sig (nm-heal-signature 'warning 'nm-test "first problem")))
            (nm-state-load "resolved" `((sigs . ((,(intern sig) . ((at . ,(+ 10 (floor (float-time))))))))))
            (nm-warnings-clear))
          (with-current-buffer "*Warnings*"
            (should-not (string-match-p "first problem" (buffer-string)))
            (should (string-match-p "second problem" (buffer-string)))))
      (advice-remove 'display-warning #'nm-warnings--tag)
      (when (get-buffer "*Warnings*") (kill-buffer "*Warnings*")))))

(ert-deftest nm-warnings-resolve-writes-the-document ()
  (let ((nm-root (make-temp-file "nm-warn" t)))
    (unwind-protect
        (progn (nm-warnings-resolve '("abcd1234") 100)
               (should (equal (alist-get 'at (alist-get 'abcd1234 (alist-get 'sigs (nm-source--json (nm-warnings-file))))) 100)))
      (delete-directory nm-root t))))
;;; nm-warnings-test.el ends here
