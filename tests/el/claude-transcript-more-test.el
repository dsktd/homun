;;; claude-transcript-more-test.el --- ERT for ```more folds -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'neomoon-apps)
(neomoon-apps-load)
(require 'claude-transcript)

(defconst claude-transcript-more-test--text
  "Done:\n- fixed the lock\n  ```more\n  It was held across the fetch.\n  Now released first.\n  ```\n- next point\n")

(defun claude-transcript-more-test--insert ()
  (let ((inhibit-read-only t) (claude-transcript--widget-message "u1"))
    (erase-buffer)
    (insert (claude-transcript--fmt-markdown claude-transcript-more-test--text))))

(defun claude-transcript-more-test--visible ()
  "The buffer text as shown."
  (let ((pos (point-min)) (out ""))
    (while (< pos (point-max))
      (let ((next (next-single-char-property-change pos 'invisible)))
        (unless (invisible-p pos) (setq out (concat out (buffer-substring-no-properties pos next))))
        (setq pos next)))
    out))

(ert-deftest claude-transcript-more-folded-by-default ()
  (with-temp-buffer
    (claude-transcript-more-test--insert)
    (should (equal "Done:\n- fixed the lock ›\n- next point\n" (claude-transcript-more-test--visible)))
    (should-not (string-search "```" (claude-transcript-more-test--visible)))))

(ert-deftest claude-transcript-more-toggle-and-survive-render ()
  (with-temp-buffer
    (claude-transcript-more-test--insert)
    (goto-char (point-min))
    (search-forward "fixed")
    (claude-transcript-more-toggle)
    (should (string-search "fixed the lock ⌄\n  It was held across the fetch.\n  Now released first.\n- next"
                           (claude-transcript-more-test--visible)))
    ;; Drawn again, it stays open
    (claude-transcript-more-test--insert)
    (should (string-search "⌄\n  It was held" (claude-transcript-more-test--visible)))
    ;; TAB in the body closes it
    (goto-char (point-min))
    (search-forward "held")
    (claude-transcript-more-toggle)
    (should (string-search "lock ›\n- next" (claude-transcript-more-test--visible)))))

(ert-deftest claude-transcript-more-without-summary-is-code ()
  (with-temp-buffer
    (let ((claude-transcript--widget-message "u1"))
      (insert (claude-transcript--fmt-markdown "```more\nx\n```\n")))
    (should-not (string-search "›" (buffer-string)))))

;;; claude-transcript-more-test.el ends here
