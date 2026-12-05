;;; claude-transcript-user-markdown-test.el --- ERT for Markdown in the user's first line -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'claude-transcript)
(require 'claude-transcript-view)

(defun claude-transcript-user-markdown-test--draw (text)
  "The buffer string of a user message with TEXT, drawn as the node engine does."
  (with-temp-buffer
    (claude-transcript--decorating 'you
      (claude-transcript-view--message
       "You" 'claude-transcript-you-name 'claude-transcript-you-header
       "12:00" text t 'claude-transcript-you-prompt nil nil))
    (buffer-string)))

(defun claude-transcript-user-markdown-test--faces (out needle)
  "The faces on NEEDLE in OUT as a list."
  (let ((at (string-search needle out)))
    (should at)
    (let ((f (get-text-property at 'face out)))
      (if (listp f) f (list f)))))

(ert-deftest claude-transcript-user-markdown-first-line ()
  (dolist (text '("run `make test` and **now**" "run `make test` and **now**\nsecond line"))
    (let ((out (claude-transcript-user-markdown-test--draw text)))
      (should (eq 'claude-transcript-markup (get-text-property (string-search "`" out) 'invisible out)))
      (should (eq 'claude-transcript-markup (get-text-property (string-search "**" out) 'invisible out)))
      (should (memq 'claude-transcript-you-prompt
                    (claude-transcript-user-markdown-test--faces out "make test")))
      (should (memq 'claude-transcript-you-prompt
                    (claude-transcript-user-markdown-test--faces out "now"))))))

;;; claude-transcript-user-markdown-test.el ends here
