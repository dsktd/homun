;;; claude-transcript-blocks-progress-test.el --- ERT for the progress block -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -l tests/el/claude-transcript-blocks-progress-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'claude-transcript)

(ert-deftest claude-blocks-progress-parse ()
  (should (equal (claude-transcript-blocks--progress-parse
                  "M1 views 4/29 doing\n  M2 board 0/12\nM3 done 5/5\nnoise\nM4 x 3/0\nM5 over 9/4 todo\n")
                 '(("M1 views" 4 29 doing) ("M2 board" 0 12 todo) ("M3 done" 5 5 done)
                   ("M5 over" 4 4 todo)))))

(ert-deftest claude-blocks-progress-shared-scale ()
  (let ((rows '(("a" 4 29 doing) ("b" 0 12 todo) ("c" 29 29 done))))
    (should (equal (claude-transcript-blocks--bar-widths rows 290)
                   '((290 . 40) (120 . 0) (290 . 290))))
    (should (equal (claude-transcript-blocks--progress-text rows 1)
                   "  a ▰▱▱▱▱▱▱▱▱▱ 4/29\n  b ▱▱▱▱ 0/12\n  c ▰▰▰▰▰▰▰▰▰▰ 29/29\n"))))

(ert-deftest claude-blocks-progress-format ()
  (let ((claude-transcript--widget-message "u1") (claude-transcript--widget-blocks 0))
    (let* ((src (claude-transcript-blocks-format "src" "progress" "M1 views 4/29 doing\n"))
           (items (plist-get (get-text-property 0 'claude-transcript-widget src) :items)))
      (should (string-match-p "M1 views ▰▱+ 4/29" (car items))))
    (should-not (claude-transcript-blocks-format "src" "progress" "nothing here\n"))))

(ert-deftest claude-blocks-progress-is-scene-bars-in-neomacs ()
  "With shader surfaces the rows are scene bars, widths on the shared scale."
  (require 'widgetry-scene)
  (let ((widgetry-scene-backend 'gpu) form)
    (cl-letf (((symbol-function 'claude-transcript-blocks--scene) (lambda (f) (setq form f) '(items))))
      (should (equal '(items) (claude-transcript-blocks--progress "a 4/29 doing\nb 0/12\nc 29/29\n"))))
    (should (equal (mapcar (lambda (n) (list (car n) (plist-get (cdr n) :width) (plist-get (cdr n) :colour)))
                           (cdr form))
                   '((bar 20 warn) (bar 8 dim) (bar 20 ok)))))
  (let ((widgetry-scene-backend 'svg))
    (should-not (claude-transcript-blocks--progress-scene '(("a" 1 2 doing))))))

