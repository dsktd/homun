;;; nm-blocks-test.el --- message components as text -*- lexical-binding: t -*-

(require 'ert)
(require 'nm-blocks)
(require 'nm-test-util)

(defun nm-blocks-test--plain (lang body) (nm-test-visible (nm-blocks-render lang body)))

(ert-deftest nm-blocks-status-result-compare-progress ()
  (should (equal (nm-blocks-test--plain "status" "(done \"Build\" \"12 s\") (run \"Tests\")\n(queued \"Deploy\") (failed \"Lint\" \"3 errors\")")
                 "✓ Build  12 s\n▸ Tests\n· Deploy\n✗ Lint  3 errors"))
  (should (equal (nm-blocks-test--plain "result" "(result \"Landed\" (commit \"ab12cd3\") (tests \"41 pass\"))")
                 "Landed\n  commit  ab12cd3\n  tests  41 pass"))
  (should (equal (nm-blocks-test--plain "compare" "(compare (\"Plan\" \"Cost\") (\"A\" \"low\") (\"B\" \"high\") :hl 2)")
                 "Plan │ Cost\nA    │ low \nB    │ high"))
  (let ((s (nm-blocks-render "compare" "(compare (\"Plan\" \"Cost\") (\"A\" \"low\") :hl 2)")))
    (should (eq (get-text-property (string-match "A" s) 'face s) 'nm-bold)))
  (should (equal (nm-blocks-test--plain "progress" "M1 views 4/29 doing\nM2 board 0/12")
                 "▰▱▱▱▱▱▱▱▱▱ M1 views 4/29 doing\n▱▱▱▱▱▱▱▱▱▱ M2 board 0/12")))

(ert-deftest nm-blocks-steps-copy-and-choice-answers ()
  (let ((nm-state--docs (make-hash-table :test #'equal)) (nm-state--dirty nil) (nm-state--subs nil) said
        (nm-widget-context '("r" . "m1:0")))
    (let ((s (nm-blocks-render "steps" "(steps (\"nu -c 'ls'\" \"lists\") (\"neom up\"))")))
      (should (string-match-p "\\`1\\. nu -c 'ls'  Copy   lists\n2\\. neom up  Copy" (nm-test-visible s)))
      (with-temp-buffer (insert s) (goto-char (1+ (string-match "Copy" s))) (nm-widget-press))
      (should (equal (car kill-ring) "nu -c 'ls'")))
    (let ((s (nm-blocks-render "choice" "(choice \"Which?\" (a \"Option A\") (b \"Option B\") :pick a :why \"cheaper\")")))
      (should (equal (nm-test-visible s) "Which?\n Option A  ★  Option B \n  recommended: cheaper"))
      (cl-letf (((symbol-function 'nm-op-say) (lambda (role text) (push (list role text) said))))
        (with-temp-buffer (insert s) (goto-char (1+ (string-match "Option B" s))) (nm-widget-press)))
      (should (equal said '(("r" "[clicked b on m1:0] neomoon:click/b?state=done")))))
    ;; once the user's own block names an answer, the group is inert and the choice marked
    (nm-state-load "session/r" '((blocks ((type . "user") (text . "[clicked b on m1:0] neomoon:click/b?state=done")))))
    (let ((s (nm-test-visible (nm-blocks-render "choice" "(choice \"Which?\" (a \"Option A\") (b \"Option B\"))"))))
      (should (string-match-p "Option A +✓ Option B" s)))))

(ert-deftest nm-blocks-a-block-that-does-not-read-signals-and-never-evaluates ()
  (should-not (nm-blocks-render "nu" "ls"))
  (should-error (nm-blocks-render "status" "(done \"x\"") :type 'nm-blocks-bad)
  (should-error (nm-blocks-render "status" "(bogus \"x\")") :type 'nm-blocks-bad)
  (should-error (nm-blocks-render "status" "#.(setq nm-blocks-test-ran t)") :type 'nm-blocks-bad)
  (should-error (nm-blocks-render "progress" "no numbers here") :type 'nm-blocks-bad)
  (should-error (nm-blocks-render "choice" "(choice \"Q\")") :type 'nm-blocks-bad)
  (should-not (boundp 'nm-blocks-test-ran)))

(provide 'nm-blocks-test)
;;; nm-blocks-test.el ends here
