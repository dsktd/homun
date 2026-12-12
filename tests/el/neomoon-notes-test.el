;;; neomoon-notes-test.el --- ERT for note capture -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -L container/emacs/apps -l tests/el/neomoon-notes-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'neomoon-notes)

(defmacro neomoon-notes-test--with-file (&rest body)
  `(let ((neomoon-notes-file (make-temp-file "notes" nil ".org")))
     (unwind-protect (progn (delete-file neomoon-notes-file) ,@body)
       (ignore-errors (delete-file neomoon-notes-file)))))

(defun neomoon-notes-test--read ()
  (with-temp-buffer (insert-file-contents neomoon-notes-file) (buffer-string)))

(ert-deftest neomoon-notes-add-creates-file-and-files-newest-first ()
  (neomoon-notes-test--with-file
   (neomoon-notes-add "first" "body one")
   (neomoon-notes-add "second")
   (should (string-match-p
            "\\`\\* [0-9-]+ [0-9:]+ second\n\\* [0-9-]+ [0-9:]+ first\nbody one\n\\'"
            (neomoon-notes-test--read)))))

(ert-deftest neomoon-notes-add-keeps-header-lines-first-and-escapes-stars ()
  (neomoon-notes-test--with-file
   (write-region "#+title: Notes\n* old\n" nil neomoon-notes-file)
   (neomoon-notes-add "new" "* not a heading")
   (should (string-match-p "\\`#\\+title: Notes\n\\* [0-9-]+ [0-9:]+ new\n,\\* not a heading\n\\* old\n\\'"
                           (neomoon-notes-test--read)))))

(ert-deftest neomoon-notes-submit-files-the-buffer-and-cancel-does-not ()
  (neomoon-notes-test--with-file
   (with-temp-buffer
     (insert "Title line\nmore text\n")
     (neomoon-notes-submit))
   (should (string-match-p "Title line\nmore text\n" (neomoon-notes-test--read)))
   (with-temp-buffer (insert "dropped") (neomoon-notes-cancel))
   (should-not (string-match-p "dropped" (neomoon-notes-test--read)))))

(ert-deftest neomoon-notes-empty-note-is-refused ()
  (neomoon-notes-test--with-file
   (should-error (neomoon-notes-add "  ") :type 'user-error)
   (should-not (file-exists-p neomoon-notes-file))))

(provide 'neomoon-notes-test)
;;; neomoon-notes-test.el ends here
