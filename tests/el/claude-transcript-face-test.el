;;; claude-transcript-face-test.el --- ERT for face specs -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -l tests/el/claude-transcript-face-test.el -f ert-run-tests-batch-and-exit

(require 'ert)

(ert-deftest claude-transcript-face-lists-are-valid ()
  "A quoted face list must not start with a symbol followed by a keyword."
  (with-temp-buffer
    (insert-file-contents (expand-file-name "container/emacs/claude-transcript-read.el"))
    (should-not (re-search-forward "'(claude-[a-z-]+ :" nil t))))

(ert-deftest claude-transcript-face-tty-names-both-colours ()
  "In a terminal a message face sets foreground and background together, so a
terminal whose background Emacs misjudged cannot show the default text colour on
a light block."
  (require 'claude-transcript-faces)
  (dolist (face '(claude-transcript-you-body claude-transcript-you-header
                  claude-transcript-claude-header))
    (dolist (bg '(light dark))
      (let ((clause (seq-find (lambda (c) (equal (car c) `((type tty) (background ,bg))))
                              (get face 'face-defface-spec))))
        (should clause)
        (should (plist-get (cdr clause) :foreground))
        (should (plist-get (cdr clause) :background))))))

;;; claude-transcript-face-test.el ends here
