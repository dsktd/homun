;;; neomoon-warnings-test.el --- resolved warnings leave *Warnings* -*- lexical-binding: t -*-
;; bin/neom-ert tests/el/neomoon-warnings-test.el

(require 'ert)
(require 'neomoon-warnings)

(ert-deftest neomoon-warnings-resolved-entries-leave-and-others-stay ()
  (let ((root (make-temp-file "nmwarn" t)))
    (cl-letf (((symbol-function 'neomoon-warnings-file) (lambda () (expand-file-name "resolved.json" root))))
      (when (get-buffer "*Warnings*") (kill-buffer "*Warnings*"))
      (advice-add 'display-warning :around #'neomoon-warnings--tag)
      (unwind-protect
          (let ((id (neomoon-warnings-id "warning" "nm-test" nil (claude-errwatch--shape "first problem"))))
            (display-warning 'nm-test "first problem" :warning)
            (display-warning 'nm-test "second problem" :warning)
            (neomoon-warnings-resolve (list id) (+ 10 (floor (float-time))))
            (neomoon-warnings-clear)
            (with-current-buffer "*Warnings*"
              (should-not (string-match-p "first problem" (buffer-string)))
              (should (string-match-p "second problem" (buffer-string)))))
        (advice-remove 'display-warning #'neomoon-warnings--tag)
        (when (get-buffer "*Warnings*") (kill-buffer "*Warnings*"))
        (delete-directory root t)))))

(ert-deftest neomoon-warnings-resolve-entry-checks-ids ()
  (should-error (funcall (plist-get (alist-get "errors resolve" neomoon-api--entries nil nil #'equal) :handler) "zz")
                :type 'neomoon-api-error))
;;; neomoon-warnings-test.el ends here
