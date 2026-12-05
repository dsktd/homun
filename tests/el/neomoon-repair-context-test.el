;;; neomoon-repair-context-test.el --- ERT for the repair context view -*- lexical-binding: t -*-

(require 'ert)
(require 'json)
(require 'neomoon-repair-context)

(defmacro neomoon-repair-context-test--with-files (&rest body)
  "Run BODY with an errwatch state and a livefix directory in a temp dir."
  (declare (indent 0))
  `(let* ((tmp (make-temp-file "repair-ctx" t))
          (neomoon-repair-context-errors-file (expand-file-name "errwatch.json" tmp))
          (neomoon-repair-context-livefix-dir (file-name-as-directory (expand-file-name "livefix" tmp))))
     (unwind-protect
         (progn
           (make-directory (expand-file-name "context" neomoon-repair-context-livefix-dir) t)
           (make-directory (expand-file-name "patches" neomoon-repair-context-livefix-dir) t)
           (with-temp-file neomoon-repair-context-errors-file
             (insert (json-encode
                      `((seen . ((k1 . ((id . "abc123") (source . "emacs") (line . "timer claude-a: boom")
                                        (lines . ["frame-a" "frame-b"]) (count . 3) (first . 1.8e9)
                                        (last . 1.8e9) (state . "workaround")
                                        (history . [["workaround" 1.8e9 "live patch by haiku"]])))))))))
           (with-temp-file (expand-file-name "context/abc123.json" neomoon-repair-context-livefix-dir)
             (insert (json-encode
                      '((id . "abc123") (file . "container/emacs/claude-a.el") (excerpt . "(defun claude-a (x) (car x))")
                        (system . "You fix Emacs Lisp errors. PLAYBOOK")
                        (attempts . [((model . "claude-haiku-5-5") (prompt . "USER PART") (answer . "RAW ANSWER")
                                      (test . ((ok . t) (out . "TEST OUT"))))])
                        (outcome . ((state . "workaround") (reason . "live patch")))))))
           (with-temp-file (expand-file-name "patches/abc123.el" neomoon-repair-context-livefix-dir)
             (insert "(defun claude-a (x) (and x (car x)))\n"))
           (with-temp-file (expand-file-name "state.json" neomoon-repair-context-livefix-dir)
             (insert (json-encode `((patches . [((id . "abc123") (ts . 1.8e9)
                                                 (patch . ,(expand-file-name "patches/abc123.el"
                                                                             neomoon-repair-context-livefix-dir)))])))))
           ,@body)
       (delete-directory tmp t))))

(ert-deftest neomoon-repair-context-shows-everything ()
  (neomoon-repair-context-test--with-files
    (let ((text (with-temp-buffer
                  (neomoon-repair-context-insert (neomoon-repair-context-data "abc123"))
                  (buffer-string))))
      (dolist (s '("timer claude-a: boom" "count:   3" "frame-b" "state: workaround" "live patch by haiku"
                   "(defun claude-a (x) (car x))" "PLAYBOOK" "USER PART" "RAW ANSWER" "passed" "TEST OUT"
                   "(and x (car x))" "neom-emacs patch undo id abc123"))
        (should (string-search s text))))))

(ert-deftest neomoon-repair-context-unknown-id-and-hotfix-record ()
  (neomoon-repair-context-test--with-files
    (let ((text (with-temp-buffer
                  (neomoon-repair-context-insert
                   (list :id "zzz" :entry '(:id "zzz" :source "hotfix" :line "blank board"
                                            :triage (:agent "hotfix" :cause "nil row" :undo "git revert x"))))
                  (buffer-string))))
      (should (string-search "Hotfix triage" text))
      (should (string-search "git revert x" text)))))

(ert-deftest neomoon-repair-context-item-carries-id-and-menu ()
  (let ((s (neomoon-repair-context-item "row" "abc123")))
    (should (equal (get-text-property 0 'neomoon-repair-id s) "abc123"))
    (should (eq (lookup-key (get-text-property 0 'keymap s) [mouse-3]) #'neomoon-repair-context-menu))
    (should (eq (lookup-key (get-text-property 0 'keymap s) "c") #'neomoon-repair-context))))
