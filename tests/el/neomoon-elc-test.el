;;; neomoon-elc-test.el --- Tests of the compiled-copy directory -*- lexical-binding: t -*-

(require 'ert)
(require 'neomoon-elc)

(ert-deftest neomoon-elc-chunks-keep-every-file-once ()
  (let* ((files (mapcar #'number-to-string (number-sequence 1 11)))
         (chunks (neomoon-elc--chunks files 4)))
    (should (= 4 (length chunks)))
    (should (equal (sort (apply #'append chunks) #'string<) (sort (copy-sequence files) #'string<)))
    (should (equal '(("a")) (neomoon-elc--chunks '("a") 8)))))

(ert-deftest neomoon-elc-key-follows-the-emacs-build ()
  "A .elc of another Emacs build is never in the directory of this one's key."
  (let* ((files '("neomoon-elc.el"))
         (key (neomoon-elc--key files))
         (emacs-version (concat emacs-version ".other")))
    (should-not (equal key (neomoon-elc--key files)))))

(provide 'neomoon-elc-test)
;;; neomoon-elc-test.el ends here
