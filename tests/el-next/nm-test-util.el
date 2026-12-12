;;; nm-test-util.el --- helpers the tests of the new tree share -*- lexical-binding: t -*-

(defun nm-test-visible (text)
  "TEXT as a reader sees it, as plain text a diff can show.
A `display' string replaces its text, a space spec is one space, invisible
text is dropped, trailing blanks at the very end are cut."
  (let ((pos 0) (end (length text)) out)
    (while (< pos end)
      (let* ((next (min (next-single-property-change pos 'display text end)
                        (next-single-property-change pos 'invisible text end)))
             (display (get-text-property pos 'display text)))
        (cond ((get-text-property pos 'invisible text))
              ((stringp display) (push display out))
              ((eq (car-safe display) 'space) (push " " out))
              (t (push (substring text pos next) out)))
        (setq pos next)))
    (replace-regexp-in-string " +\\'" "" (string-trim-right (substring-no-properties (apply #'concat (nreverse out)))))))

(defun nm-test-json (file)
  "The JSON FILE decoded the way the replica holds it."
  (require 'nm-shim)
  (with-temp-buffer (insert-file-contents file) (nm-shim--decode (buffer-string))))

(provide 'nm-test-util)
;;; nm-test-util.el ends here
