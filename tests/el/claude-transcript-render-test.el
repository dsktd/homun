;;; claude-transcript-render-test.el --- ERT for a reply opening with a table and the name-row gap -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'claude-transcript)
(require 'claude-transcript-view)
(require 'neomoon-test-helper)

(defun claude-transcript-render-test--draw (text)
  "The buffer string of an assistant message with TEXT, drawn as the node engine does."
  (with-temp-buffer
    (claude-transcript--decorating 'claude
      (claude-transcript-view--message
       "Claude" 'claude-transcript-claude-name 'claude-transcript-claude-header
       "12:00" text t nil nil nil))
    (buffer-string)))

(ert-deftest claude-transcript-render-table-first ()
  "A table that opens a reply is drawn as one table, not a first line and the rest."
  (let* ((source "| # | Item | State |\n|---|------|-------|\n| 1 | **Fix** `x` | done: yes |\n| 2 | b | open |")
         (out (claude-transcript-render-test--draw source))
         (table (get-text-property (string-search "| # |" out) 'display out)))
    (should table)
    (should (equal (car (split-string (substring-no-properties table) "\n"))
                   "# │ Item  │ State    "))
    (should (string-match-p "1 │ Fix x │ done: yes" (substring-no-properties table)))))

(ert-deftest claude-transcript-render-name-gap-size ()
  "The gap after a name carries the time's face, so it is no taller than the time."
  (neomoon-test-without-facelift
    (let ((gap (claude-transcript--after-name "12:34")))
      (should (equal gap "  12:34"))
      (should (eq (get-text-property 0 'face gap) 'claude-transcript-time)))))

;;; claude-transcript-render-test.el ends here
