;;; claude-transcript-emphasis-test.el --- ERT for the emphasis hierarchy -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'claude-transcript)

(defun claude-transcript-emphasis-test--face (text needle &optional on)
  "The face on NEEDLE in TEXT after `claude-transcript--fmt-prose', emphasis ON."
  (let* ((claude-transcript-emphasis on)
         (out (claude-transcript--fmt-prose text))
         (at (string-search needle out)))
    (should at)
    (get-text-property at 'face out)))

(ert-deftest claude-transcript-emphasis-off-by-default ()
  (should-not claude-transcript-emphasis)
  (should-not (claude-transcript-emphasis-test--face "took 120ms in abc1234 at /etc/hosts" "120ms"))
  (should-not (claude-transcript-emphasis-test--face "took 120ms in abc1234 at /etc/hosts" "abc1234"))
  (should-not (claude-transcript-emphasis-test--face "see /etc/hosts" "/etc/hosts")))

(ert-deftest claude-transcript-emphasis-numbers ()
  (dolist (n '("120ms" "42" "3.5" "12:30" "2026-11-30" "1,200" "85%" "4KiB"))
    (should (eq 'claude-transcript-em-number
                (claude-transcript-emphasis-test--face (format "it was %s here" n) n t))))
  ;; not a word's digits, not a list marker, not inside a path
  (should-not (claude-transcript-emphasis-test--face "the v2 build" "v2" t))
  (should-not (claude-transcript-emphasis-test--face "1. first" "1." t)))

(ert-deftest claude-transcript-emphasis-hashes ()
  (should (eq 'claude-transcript-em-hash
              (claude-transcript-emphasis-test--face "commit e56592fe fixed it" "e56592fe" t)))
  (should (eq 'claude-transcript-em-hash
              (claude-transcript-emphasis-test--face "at a5c03f98d39e4 now" "a5c03f98d39e4" t)))
  ;; a word of hex letters only is not a hash
  (should-not (claude-transcript-emphasis-test--face "it was defaced" "defaced" t))
  ;; seven digits are a number, not a hash
  (should (eq 'claude-transcript-em-number
              (claude-transcript-emphasis-test--face "id 1234567 ok" "1234567" t))))

(ert-deftest claude-transcript-emphasis-paths ()
  (dolist (p '("/etc/hosts" "~/claude/CLAUDE.md" "container/emacs/claude-transcript.el"
               "./run.nu" "container/emacs/claude.el:120"))
    (should (eq 'claude-transcript-em-path
                (claude-transcript-emphasis-test--face (format "edit %s now" p) p t))))
  (dolist (p '("and/or" "w/o" "2/3"))
    (should-not (eq 'claude-transcript-em-path
                    (claude-transcript-emphasis-test--face (format "use %s here" p) p t))))
  ;; a URL is a link, its path no path
  (should-not (eq 'claude-transcript-em-path
                  (claude-transcript-emphasis-test--face "go to https://example.org/a/b.html now"
                                                         "/a/b.html" t))))

(ert-deftest claude-transcript-emphasis-leaves-code-alone ()
  (let ((face (claude-transcript-emphasis-test--face "run `git log 120ms /etc/x`" "120ms" t)))
    (should (eq face 'markdown-inline-code-face))))

(ert-deftest claude-transcript-emphasis-status-lines ()
  (should (eq 'claude-transcript-em-ok
              (car (ensure-list (claude-transcript-emphasis-test--face "✓ built it" "built" t)))))
  (should (eq 'claude-transcript-em-fail
              (car (ensure-list (claude-transcript-emphasis-test--face "- ✗ failed here" "failed" t)))))
  (should (eq 'claude-transcript-em-warn
              (car (ensure-list (claude-transcript-emphasis-test--face "⚠ careful" "careful" t))))))

(ert-deftest claude-transcript-emphasis-italic-and-heading ()
  (should (eq 'claude-transcript-em-italic
              (claude-transcript-emphasis-test--face "a *soft* word" "soft" t)))
  (should-not (claude-transcript-emphasis-test--face "a * b * c" "b" t))
  (should (eq 'claude-transcript-em-heading-2
              (claude-transcript-emphasis-test--face "## Title\n" "Title" t)))
  (should (eq 'claude-transcript-em-heading-3
              (claude-transcript-emphasis-test--face "##### Deep\n" "Deep" t))))

;;; claude-transcript-emphasis-test.el ends here
