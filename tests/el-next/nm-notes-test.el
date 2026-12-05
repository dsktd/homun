;;; nm-notes-test.el --- notes are filed newest first, below the #+ lines -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)
(require 'nm-notes)

(defmacro nm-notes-test--with (&rest body)
  "Run BODY with `nm-root' an empty directory and `text' reading the notes file."
  `(let ((nm-root (make-temp-file "nm-notes" t)))
     (cl-flet ((text () (nm-source-text (nm-notes-file))))
       (unwind-protect (progn ,@body) (delete-directory nm-root t)))))

(ert-deftest nm-notes-add-creates-the-file-and-files-newest-first ()
  (nm-notes-test--with
   (let ((first (nm-notes-add "one\nline" "body\n")))
     (should (string-match-p "\\`\\* [0-9-]+ [0-9:]+ one line\\'" first))
     (should (equal (text) (concat first "\nbody\n")))
     (let ((second (nm-notes-add "two")))
       (should (equal (text) (concat second "\n" first "\nbody\n")))))))

(ert-deftest nm-notes-add-keeps-the-header-lines-on-top-and-escapes-stars ()
  (nm-notes-test--with
   (make-directory (file-name-directory (nm-notes-file)) t)
   (write-region "#+TITLE: Notes\n#+STARTUP: overview" nil (nm-notes-file) nil 'silent)
   (let ((h (nm-notes-add "t" "* not a heading\nplain")))
     (should (equal (text) (concat "#+TITLE: Notes\n#+STARTUP: overview\n" h
                                   "\n,* not a heading\nplain\n"))))))

(ert-deftest nm-notes-an-empty-note-is-refused-and-nothing-is-written ()
  (nm-notes-test--with
   (should-error (nm-notes-add "  \n") :type 'user-error)
   (should-not (file-exists-p (nm-notes-file)))))

(ert-deftest nm-notes-submit-files-the-buffer-and-closes-it ()
  (nm-notes-test--with
   (save-window-excursion
     (nm-notes-capture)
     (should (eq major-mode 'nm-notes-mode))
     (insert "Buy milk\nand eggs")
     (nm-notes-submit)
     (should-not (get-buffer "*nm:note*"))
     (should (string-match-p "Buy milk\nand eggs\n\\'" (text))))))

(ert-deftest nm-notes-cancel-writes-nothing ()
  (nm-notes-test--with
   (save-window-excursion
     (nm-notes-capture)
     (insert "never mind")
     (nm-notes-cancel)
     (should-not (get-buffer "*nm:note*"))
     (should-not (file-exists-p (nm-notes-file))))))

;;; nm-notes-test.el ends here
