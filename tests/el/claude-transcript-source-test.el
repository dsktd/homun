;;; claude-transcript-source-test.el --- ERT: raw source view -*- lexical-binding: t; -*-
;; emacs --batch -L container/emacs -l tests/el/claude-transcript-source-test.el -f ert-run-tests-batch-and-exit
(require 'ert)
(require 'neomoon-apps)
(neomoon-apps-load)
(require 'claude-transcript-source)

(defun claude-transcript-source-tests--entry ()
  (json-parse-string
   "{\"uuid\":\"abcdef123\",\"message\":{\"content\":[{\"type\":\"text\",\"text\":\"**hi** `x`\\n```widgetry\\n(a)\\n```\"}]}}"
   :object-type 'alist))

(ert-deftest claude-transcript-source-text-untouched ()
  (should (equal (claude-transcript-source--text (claude-transcript-source-tests--entry))
                 "**hi** `x`\n```widgetry\n(a)\n```")))

(ert-deftest claude-transcript-source-toggle-json ()
  (with-temp-buffer
    (claude-transcript-source-mode)
    (setq claude-transcript-source--entry (claude-transcript-source-tests--entry))
    (claude-transcript-source--draw)
    (should (string-prefix-p "**hi**" (buffer-string)))
    (claude-transcript-source-toggle)
    (should (string-match-p "\"uuid\": \"abcdef123\"" (buffer-string)))
    (claude-transcript-source-toggle)
    (should (string-prefix-p "**hi**" (buffer-string)))))

(require 'cl-lib)
(require 'claude-transcript-focus)
(require 'claude-transcript-rewind)
(defvar claude-transcript--file)

;; gS: the message under point is read from the session file and shown as stored in
;; a buffer named after it; q closes it and goes back to the transcript's window
(ert-deftest claude-transcript-source-opens-the-message-at-point-from-the-file ()
  (let ((file (make-temp-file "source" nil ".jsonl")) (uuid "abcdef123") shown)
    (unwind-protect
        (save-window-excursion
          (with-temp-file file
            (insert "{\"uuid\":\"other0001\",\"message\":{\"content\":\"not this one\"}}\n"
                    "{\"uuid\":\"abcdef123\",\"message\":{\"content\":[{\"type\":\"text\",\"text\":\"**hi** `x`\"},{\"type\":\"text\",\"text\":\"second\"}]}}\n"))
          (with-temp-buffer
            (setq-local claude-transcript--file file)
            (set-window-buffer (selected-window) (current-buffer))
            (let ((origin (selected-window)))
              (cl-letf (((symbol-function 'claude-transcript-focus--source-uuid) (lambda () uuid))
                        ((symbol-function 'neomoon-layout-pop) (lambda (buffer) (setq shown buffer) nil)))
                (claude-transcript-view-source)
                (should (equal (buffer-name) "*source: abcdef12*"))
                (should (eq shown (current-buffer)))
                (should (equal (buffer-string) "**hi** `x`\n\nsecond\n"))
                (should buffer-read-only)
                (should (eq (key-binding "t") #'claude-transcript-source-toggle))
                (call-interactively (key-binding "q"))
                (should-not (get-buffer "*source: abcdef12*"))
                (should (eq (selected-window) origin))
                ;; A message the file does not hold, and no message at point
                (setq uuid "zzzz")
                (should-error (claude-transcript-view-source) :type 'user-error)
                (setq uuid nil)
                (should-error (claude-transcript-view-source) :type 'user-error)
                (should-not (seq-filter (lambda (b) (string-prefix-p "*source: " (buffer-name b)))
                                        (buffer-list)))))))
      (delete-file file))))
