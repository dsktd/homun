;;; nm-md-test.el --- Markdown as display strings -*- lexical-binding: t -*-

(require 'ert)
(require 'nm-md)

(defun nm-md-test--face-at (s sub)
  "The face of SUB within S."
  (get-text-property (string-match (regexp-quote sub) s) 'face s))

(ert-deftest nm-md-inline-spans-lose-their-markers ()
  (let ((s (nm-md-render "a `code` **strong** *em* _it_ [site](https://x.y/z) b")))
    (should (equal (substring-no-properties s) "a code strong em it site b"))
    (should (eq (nm-md-test--face-at s "code") 'nm-code))
    (should (eq (nm-md-test--face-at s "strong") 'nm-bold))
    (should (eq (nm-md-test--face-at s "em") 'nm-italic))
    (should (eq (nm-md-test--face-at s "it") 'nm-italic))
    (should (equal (get-text-property (string-match "site" s) 'nm-url s) "https://x.y/z"))))

(ert-deftest nm-md-fences-and-links-can-be-drawn-by-a-function ()
  (let ((nm-md-fence-function (lambda (lang body) (and (equal lang "status") (concat "<" body ">"))))
        (nm-md-link-function (lambda (label url) (and (string-prefix-p "neomoon:" url) (concat "[" label "]")))))
    (should (equal (nm-md-render "a\n```status\n(done \"x\")\n```\n```nu\nls\n```\n[Go](neomoon:click/go) [w](https://w.x)")
                   "a\n<(done \"x\")>\nls\n[Go] w"))))

(ert-deftest nm-md-code-under-an-indented-fence-loses-the-fence-indent ()
  (should (equal (substring-no-properties (nm-md-render "1. Run:\n   ```\n   ls -la\n     deeper\n   ```\nok"))
                 "1. Run:\nls -la\n  deeper\nok")))

(ert-deftest nm-md-a-snake-case-word-and-a-star-sum-stay-as-typed ()
  (should (equal (substring-no-properties (nm-md-render "snake_case_name and 2 * 3 * 4"))
                 "snake_case_name and 2 * 3 * 4")))

(ert-deftest nm-md-blocks ()
  (let ((s (nm-md-render "# Title\n- one\n  - two\n> quoted\n---\n```nu\nlet a = **1**\n```\nend")))
    (should (equal (substring-no-properties s)
                   (concat "Title\n• one\n  • two\n▎ quoted\n" (make-string 24 ?─)
                           "\nlet a = **1**\nend")))
    (should (eq (nm-md-test--face-at s "Title") 'nm-heading))
    ;; a fence is a card; inline code is not
    (should (eq (nm-md-test--face-at s "let a") 'nm-code-block))
    (should (eq (nm-md-test--face-at (nm-md-render "a `b` c") "b") 'nm-code))))

(ert-deftest nm-md-tables-align-their-columns ()
  (let ((s (nm-md-render "| a | bbb |\n|---|---|\n| cc | d |")))
    (should (equal (substring-no-properties s) "a  │ bbb\ncc │ d  "))
    (should (eq (nm-md-test--face-at s "a ") 'nm-bold))))

(ert-deftest nm-md-leaves-an-open-fence-as-code-to-the-end ()
  (should (equal (substring-no-properties (nm-md-render "x\n```\ny\nz"))
                 "x\ny\nz")))

(ert-deftest nm-md-an-image-is-a-dim-line-of-its-own-unless-a-function-draws-it ()
  ;; the old renderer's words for a picture it cannot show
  (should (equal (substring-no-properties (nm-md-render "see ![shot](/w/a.png) here\n![](https://x.y/b.png)"))
                 "see \nshot (image not reachable: /w/a.png)\n here\nimage not reachable: https://x.y/b.png"))
  (should (equal (substring-no-properties (nm-md-render "`![a](/b.png)`")) "![a](/b.png)"))
  (let ((nm-md-image-function (lambda (caption target) (and (equal target "/w/a.png") (concat "<" caption ">")))))
    (should (equal (substring-no-properties (nm-md-render "![shot](/w/a.png)\n![no](/w/c.png)"))
                   "<shot>\nno (image not reachable: /w/c.png)"))))

(ert-deftest nm-md-emphasis-changes-faces-and-never-the-text ()
  (let* ((source "# Title\n### Small\n- ✓ built ab12cd3 at 12:30\n✗ failed in ~/w/run.nu and /a/b/c.el\n⚠ slow, 7 times, deadbeef")
         (plain (nm-md-render source))
         (s (let ((nm-md-emphasis t)) (nm-md-render source))))
    (should (equal (substring-no-properties s) (substring-no-properties plain)))
    (should (eq (nm-md-test--face-at plain "Title") 'nm-heading))
    (should-not (nm-md-test--face-at plain "built"))
    (should (equal (nm-md-test--face-at s "Title") '(:inherit nm-heading :height 1.2)))
    (should (equal (nm-md-test--face-at s "Small") '(:inherit nm-heading :height 1.0)))
    (should (eq (nm-md-test--face-at s "built") 'nm-status-ok))
    (should (equal (nm-md-test--face-at s "ab12cd3") '(nm-time nm-status-ok)))
    (should (equal (nm-md-test--face-at s "12:30") '(nm-time nm-status-ok)))
    (should (eq (nm-md-test--face-at s "failed") 'nm-error))
    (should (equal (nm-md-test--face-at s "~/w/run.nu") '(nm-code nm-error)))
    (should (equal (nm-md-test--face-at s "/a/b/c.el") '(nm-code nm-error)))
    (should (eq (nm-md-test--face-at s "slow") 'nm-pending))
    ;; a word of hex letters only is a word, not a hash
    (should (eq (nm-md-test--face-at s "deadbeef") 'nm-pending))))

(ert-deftest nm-md-a-web-link-opens-and-another-target-is-refused ()
  (let (opened)
    (cl-letf (((symbol-function 'browse-url) (lambda (u) (setq opened u))))
      (with-temp-buffer
        (insert (nm-md-render "[a](https://x.y/z) [b](file:///etc/passwd)"))
        (goto-char (point-min))
        (should (eq (lookup-key (get-text-property (point) 'keymap) (kbd "RET"))
                    #'nm-md-open-link))
        (nm-md-open-link)
        (should (equal opened "https://x.y/z"))
        (search-forward "b")
        (goto-char (match-beginning 0))
        (should-error (nm-md-open-link) :type 'user-error)
        (should (equal opened "https://x.y/z"))))))

(provide 'nm-md-test)
;;; nm-md-test.el ends here
