;;; claude-todos-test.el --- Tests for the clean todos view -*- lexical-binding: t; -*-
(require 'ert)
(require 'claude-todos-view)

(defconst claude-todos-test--org
  "* Agents
** STRT Live one
:PROPERTIES:
:ID: agent-aaa
:AGENT: [[homun-agent:aaa]]
:END:
** DONE Old one
:PROPERTIES:
:ID: agent-bbb
:AGENT: [[homun-agent:bbb]]
:END:
- done, agent bbb: a long report
")

(defun claude-todos-test--view (source)
  "A rendered view of SOURCE."
  (let ((view (generate-new-buffer " *todos view*")))
    (with-current-buffer view
      (claude-todos-view-mode)
      (setq claude-todos--source source)
      (claude-todos--render view))
    view))

(ert-deftest claude-todos-view-folds-to-headings ()
  (with-temp-buffer
    (insert claude-todos-test--org)
    (let ((view (claude-todos-test--view (current-buffer))))
      (unwind-protect
          (with-current-buffer view
            (let ((text (buffer-substring-no-properties (point-min) (point-max))))
              (should (string-match-p "STRT Live one" text))
              (should (string-match-p "Done (1)" text)))
            (goto-char (point-min)) (search-forward "Live one")
            (should (org-fold-folded-p (line-end-position)))
            (goto-char (point-min))
            (search-forward "Old one")
            (should (equal "[[homun-agent:bbb]]" (org-entry-get nil "AGENT")))
            ;; Done is folded, and a redraw keeps an unfolded one open
            (should (org-fold-folded-p (point)))
            (goto-char (point-min)) (search-forward "Done (1)")
            (org-fold-subtree nil)
            (claude-todos--render view)
            (goto-char (point-min)) (search-forward "Done (1)")
            (should-not (org-fold-folded-p (line-end-position))))
        (kill-buffer view)))))

(ert-deftest claude-todos-redraw-keeps-unchanged-items ()
  "A redraw after the source changed leaves an item that did not change alone: a
marker in it stays, and so does the body the user unfolded.  The new item comes in
sorted and folded; an item whose keyword changed moves to its new place."
  (with-temp-buffer
    (insert claude-todos-test--org)
    (let ((view (claude-todos-test--view (current-buffer))))
      (unwind-protect
          (progn
            (with-current-buffer view
              (goto-char (point-min)) (search-forward "Live one")
              (org-fold-show-subtree)
              (should-not (org-fold-folded-p (line-end-position))))
            (let ((in-live (with-current-buffer view (copy-marker (point)))))
              (goto-char (point-max))
              (insert "** TODO Later one\nits notes\n** WAIT Held one\n")
              (claude-todos--render view)
              (with-current-buffer view
                (should (string-match-p "Live one\n\\(.*\n\\)*\\*\\* WAIT Held one\n\\*\\* TODO Later one\nits notes\n\\*\\* Done (1)"
                                        (buffer-substring-no-properties (point-min) (point-max))))
                (goto-char in-live)
                (should (looking-back "^\\*\\* STRT Live one" (line-beginning-position)))
                (should-not (org-fold-folded-p (line-end-position)))
                (goto-char (point-min)) (search-forward "Later one")
                (should (org-fold-folded-p (line-end-position)))
                ;; The fold ends with the item: the next heading starts its own line
                (search-forward "** Done (1)")
                (should-not (org-fold-folded-p (1- (line-beginning-position))))
                (should-not (org-fold-folded-p (line-beginning-position)))
                (goto-char (point-min)) (search-forward "Old one")
                (should (org-fold-folded-p (point))))
              ;; Later one is started: it moves above Held one, Live one stays as it was
              (goto-char (point-min)) (search-forward "TODO Later") (replace-match "STRT Later")
              (claude-todos--render view)
              (with-current-buffer view
                (should (string-match-p "STRT Later one\nits notes\n\\*\\* WAIT Held one\n\\*\\* Done"
                                        (buffer-substring-no-properties (point-min) (point-max))))
                (goto-char in-live)
                (should (looking-back "^\\*\\* STRT Live one" (line-beginning-position)))
                (should-not (org-fold-folded-p (line-end-position))))))
        (kill-buffer view)))))

(ert-deftest claude-todos-render-without-source-is-quiet ()
  "A view whose source is unset or killed renders nothing and signals nothing."
  (let ((view (generate-new-buffer " todos-view")) (source (generate-new-buffer " todos-src")))
    (unwind-protect
        (with-current-buffer view
          (insert "kept")
          (should-not (claude-todos--render view))
          (setq claude-todos--source source)
          (kill-buffer source)
          (should-not (claude-todos--render view))
          (should (equal (buffer-string) "kept")))
      (kill-buffer view))))

(ert-deftest claude-todos-without-todos-says-so ()
  "A session with no todo file opens on one line saying so, never a blank page;
the line goes once a todo is written."
  (let ((claude-todos-dir (make-temp-file "todos" t)) (before (buffer-list)))
    (unwind-protect
        (cl-letf (((symbol-function 'claude-main-session-id) (lambda () nil)))
          (save-window-excursion (claude-todos))
          (with-current-buffer claude-todos-view-name
            (should (equal (buffer-string) "nothing here: this session has no todos\n"))
            (with-current-buffer claude-todos--source (insert "* TODO one\n"))
            (claude-todos--render (current-buffer))
            (should (equal (buffer-substring-no-properties (point-min) (point-max)) "* TODO one\n"))))
      (dolist (b (buffer-list))
        (unless (memq b before)
          (with-current-buffer b (set-buffer-modified-p nil))
          (kill-buffer b)))
      (delete-directory claude-todos-dir t))))

(provide 'claude-todos-test)
