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

(ert-deftest nm-md-a-snake-case-word-and-a-star-sum-stay-as-typed ()
  (should (equal (substring-no-properties (nm-md-render "snake_case_name and 2 * 3 * 4"))
                 "snake_case_name and 2 * 3 * 4")))

(ert-deftest nm-md-blocks ()
  (let ((s (nm-md-render "# Title\n- one\n  - two\n> quoted\n---\n```nu\nlet a = **1**\n```\nend")))
    (should (equal (substring-no-properties s)
                   (concat "Title\n• one\n  • two\n▎ quoted\n" (make-string 24 ?─)
                           "\nlet a = **1**\nend")))
    (should (eq (nm-md-test--face-at s "Title") 'nm-heading))
    (should (eq (nm-md-test--face-at s "let a") 'nm-code))))

(ert-deftest nm-md-tables-align-their-columns ()
  (let ((s (nm-md-render "| a | bbb |\n|---|---|\n| cc | d |")))
    (should (equal (substring-no-properties s) "a  │ bbb\ncc │ d  "))
    (should (eq (nm-md-test--face-at s "a ") 'nm-bold))))

(ert-deftest nm-md-leaves-an-open-fence-as-code-to-the-end ()
  (should (equal (substring-no-properties (nm-md-render "x\n```\ny\nz"))
                 "x\ny\nz")))

(provide 'nm-md-test)
;;; nm-md-test.el ends here
