;;; nm-transcript-test.el --- goldens against the old renderer, folds, the viewport -*- lexical-binding: t -*-

;; The three fixtures (edits, mixed, toolrows) are the old renderer's, as the
;; session documents the owner would publish (fixtures/NAME.state.json); the
;; expectation is the old renderer's own golden text (tests/el/golden), its
;; node marker lines dropped.  Two lines of `mixed' differ on purpose: the
;; owner folds a system line and a compaction summary into notes.

(require 'ert)
(require 'nm-transcript)
(require 'nm-test-util)

(defconst nm-transcript-test--dir
  (file-name-directory (or load-file-name buffer-file-name)))

(defun nm-transcript-test--golden (name)
  "The old renderer's text of fixture NAME at 80 columns, without marker lines."
  (with-temp-buffer
    (insert-file-contents (expand-file-name (format "../el/golden/transcript/%s.80.txt" name)
                                            nm-transcript-test--dir))
    (let ((lines (seq-remove (lambda (l) (string-match-p "\\`⟦.*⟧\\'" l))
                             (split-string (buffer-string) "\n"))))
      (string-trim-right (string-join lines "\n")))))

(defmacro nm-transcript-test--with (name &rest body)
  "Run BODY with fixture NAME loaded as the session of role manager, in UTC-5."
  (declare (indent 1))
  `(let ((nm-state--docs (make-hash-table :test #'equal)) (nm-state--dirty nil)
         (nm-state--subs nil) (nm-view--live nil))
     (set-time-zone-rule "EST5")
     (unwind-protect
         (cl-letf (((symbol-function 'get-buffer-window) (lambda (&rest _) t))
                   ((symbol-function 'get-buffer-window-list) (lambda (&rest _) nil)))
           (nm-state-load "session/manager"
                          (nm-test-json (expand-file-name ,(format "fixtures/%s.state.json" name)
                                                          nm-transcript-test--dir)))
           (let ((buf (nm-transcript-open "manager")))
             (unwind-protect (with-current-buffer buf ,@body) (kill-buffer buf))))
       (set-time-zone-rule nil))))

(defun nm-transcript-test--text () (nm-test-visible (buffer-string)))

(ert-deftest nm-transcript-golden-edits ()
  (nm-transcript-test--with "edits"
    (should (equal (nm-transcript-test--text) (nm-transcript-test--golden "edits")))))

(ert-deftest nm-transcript-golden-toolrows ()
  (nm-transcript-test--with "toolrows"
    (should (equal (nm-transcript-test--text) (nm-transcript-test--golden "toolrows")))))

(ert-deftest nm-transcript-parallel-results-pair-by-tool-use-id ()
  (nm-transcript-test--with "parallel"
    (let ((text (nm-transcript-test--text)))
      (should (string-match-p "\\$ sleep 5.*✓ 1 line\\b" text))
      (should (string-match-p "a\\.txt.*✓ 3 lines" text)))))

(ert-deftest nm-transcript-golden-mixed ()
  (nm-transcript-test--with "mixed"
    (should (equal (nm-transcript-test--text)
                   (replace-regexp-in-string
                    "^\\(?:System\\|Summary\\): .*$" "Note: Context compacted"
                    (nm-transcript-test--golden "mixed"))))))

(ert-deftest nm-transcript-fold-opens-a-tool-row-and-closes-it ()
  (nm-transcript-test--with "edits"
    (goto-char (point-min)) (search-forward "✎")
    (should (equal (nm-view-key-at) "m1:0"))
    (nm-transcript-fold)
    (should (equal (nm-get "ui/folds") '((m1:0 . t))))
    (should (string-match-p "    file_path: /w/run.nu" (nm-transcript-test--text)))
    (should (string-match-p "Result:\n    ok" (nm-transcript-test--text)))
    (goto-char (point-min)) (search-forward "✎")
    (nm-transcript-fold)
    (should (equal (nm-transcript-test--text) (nm-transcript-test--golden "edits")))))

(ert-deftest nm-transcript-viewport-shows-the-last-nodes-and-more-on-request ()
  (nm-transcript-test--with "edits"
    (let ((nm-transcript-viewport 3))
      (nm-view-render)
      (should (string-match-p "⋯ 3 earlier nodes" (nm-transcript-test--text)))
      (should-not (string-match-p "Fix run.nu" (nm-transcript-test--text)))
      (should (string-match-p "Done\\." (nm-transcript-test--text)))
      (nm-transcript-more)
      (should (equal (nm-transcript-test--text) (nm-transcript-test--golden "edits"))))))

(ert-deftest nm-transcript-says-when-the-link-is-not-live ()
  (nm-transcript-test--with "edits"
    (nm-state-load "ui/shim/manager" '((state . down) (text . "the socket closed") (resyncs . 0)))
    (nm-state-flush)
    (goto-char (point-min))
    (should (looking-at "session  project\nlink down · the socket closed\n"))
    (nm-state-load "ui/shim/manager" '((state . live) (text . "") (resyncs . 0)))
    (nm-state-flush)
    (should-not (string-match-p "link" (nm-transcript-test--text)))))

(ert-deftest nm-transcript-draws-pending-and-failed-ops ()
  (nm-transcript-test--with "edits"
    (nm-ui-set "ops" '(((id . "o1") (role . "manager") (op . "say") (text . "typed, not arrived")
                        (state . pending))
                       ((id . "o2") (role . "other") (op . "say") (text . "elsewhere") (state . pending))))
    (let ((text (nm-transcript-test--text)))
      (should (string-match-p "You  … sending\ntyped, not arrived\n?\\'" text))
      (should-not (string-match-p "elsewhere" text)))
    (nm-ui-set "ops" '(((id . "o1") (role . "manager") (op . "say") (text . "typed, not arrived")
                        (state . failed) (error . "input disabled"))))
    (let ((text (nm-transcript-test--text)))
      (should (string-match-p "✗ not sent: input disabled\ntyped, not arrived\n *Retry *.*Discard" text)))
    ;; Retry is a widget: pressing it sends the text again as a new op
    (goto-char (point-min))
    (search-forward "Retry")
    (backward-char 2)
    (let (retried)
      (cl-letf (((symbol-function 'nm-op-retry) (lambda (id) (setq retried id))))
        (nm-widget-press))
      (should (equal retried "o1")))
    (nm-ui-set "ops" nil)
    (should-not (string-match-p "typed" (nm-transcript-test--text)))))

(provide 'nm-transcript-test)
;;; nm-transcript-test.el ends here
