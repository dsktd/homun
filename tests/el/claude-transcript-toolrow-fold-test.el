;;; claude-transcript-toolrow-fold-test.el --- ERT: tool rows open and keep the row height -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'claude-transcript)
(require 'claude-transcript-toolrows)
(require 'neomoon-app-diff)

(defvar neomoon-transcript-tools)

(defconst claude-toolrow-fold-tests--tools
  '(("Bash" . ((command . "ls -la") (description . "list")))
    ("Read" . ((file_path . "/tmp/a.el")))
    ("Edit" . ((file_path . "/tmp/a.el") (old_string . "a") (new_string . "b")))
    ("Grep" . ((pattern . "foo") (path . "/tmp")))
    ("WebFetch" . ((url . "https://example.com/x") (prompt . "p")))
    ("mcp__plugin_x_srv__thing" . ((a . "b"))))
  "Tool name and input of each fixture call.")

(defun claude-toolrow-fold-tests--render (file)
  "Render FILE in the current buffer."
  (claude-transcript-mode)
  (setq claude-transcript--file file)
  (claude-transcript--render claude-transcript-tail-turns t))

(defun claude-toolrow-fold-tests--count ()
  "How many times the result text is drawn (a row may quote it)."
  (let ((n 0) (text (buffer-string)) (start 0))
    (while (string-match "BODY-MARK" text start)
      (setq n (1+ n) start (match-end 0)))
    n))

(ert-deftest claude-toolrow-every-row-opens-by-tab ()
  (let* ((dir (make-temp-file "toolrow" t))
         (file (expand-file-name "s.jsonl" dir))
         (claude-transcript-channel-log "/nonexistent")
         (claude-transcript-projects-directory dir))
    (unwind-protect
        (progn
          (with-temp-file file
            (insert (json-encode '((type . "user") (uuid . "p0")
                                   (message (role . "user") (content . "go"))))
                    "\n")
            (let ((n 0))
              (dolist (tool claude-toolrow-fold-tests--tools)
                (cl-incf n)
                (insert (json-encode
                         `((type . "assistant") (uuid . ,(format "a%d" n))
                           (message . ((content . [((type . "tool_use") (id . ,(format "t%d" n))
                                                    (name . ,(car tool)) (input . ,(cdr tool)))])))))
                        "\n"
                        (json-encode
                         `((type . "user") (uuid . ,(format "r%d" n))
                           (message . ((role . "user")
                                       (content . [((type . "tool_result") (tool_use_id . ,(format "t%d" n))
                                                    (content . "BODY-MARK"))])))))
                        "\n"))))
          (with-temp-buffer
            ;; The default shows a finished call only as a failed row
            (setq-default neomoon-transcript-tools 'all)
            (claude-toolrow-fold-tests--render file)
            (dolist (tool claude-toolrow-fold-tests--tools)
              (goto-char (point-min))
              (let ((glyph-seen nil) (before (claude-toolrow-fold-tests--count)))
                (while (and (not glyph-seen) (not (eobp)))
                  (let ((node (claude-transcript-view-node-at)))
                    (when (and node (eq (claude-transcript-node-kind node) 'tool)
                               (equal (plist-get (claude-transcript-node-data node) :name) (car tool)))
                      (setq glyph-seen t)
                      (should (claude-transcript-view-node-foldable-p node))
                      (claude-transcript-view-toggle)))
                  (unless glyph-seen (forward-line 1)))
                (should glyph-seen)
                (should (> (claude-toolrow-fold-tests--count) before))
                (claude-transcript-view-fold-all nil)))))
      (delete-directory dir t))))

(ert-deftest claude-toolrow-glyph-carries-the-size-control ()
  "The glyph of every row type is scaled, so a colour emoji cannot grow the line."
  (pcase-dolist (`(,name ,input) '(("Read" ((file_path . "/tmp/a")))
                                   ("Grep" ((pattern . "x")))
                                   ("WebFetch" ((url . "https://a.b/")))
                                   ("Edit" ((file_path . "/tmp/a") (old_string . "a") (new_string . "b")))
                                   ("mcp__plugin_x_srv__t" ((a . "b")))))
    (let ((row (claude-transcript--tool-row name input nil)))
      (should row)
      (should (equal `(height ,claude-transcript--glyph-height)
                     (get-text-property 0 'display row)))
      ;; the text after the glyph is at the row's own size
      (should-not (get-text-property 3 'display row)))))

(provide'claude-transcript-toolrow-fold-test)
;;; claude-transcript-toolrow-fold-test.el ends here
