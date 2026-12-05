;;; neomoon-log-box-test.el --- ERT for the shared log box -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -L container/emacs/widgetry -l tests/el/neomoon-log-box-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'cl-lib)
(require 'neomoon-log-box)
(require 'claude-task-detail)
(require 'claude-update)

(defun neomoon-log-box-test--span ()
  "The (START . END) of the region carrying `neomoon-log-box', checking it is
one run, or nil."
  (let ((start (text-property-any (point-min) (point-max) 'neomoon-log-box t)))
    (when start
      (let ((end (or (text-property-not-all start (point-max) 'neomoon-log-box t) (point-max))))
        (should-not (text-property-any end (point-max) 'neomoon-log-box t))
        (cons start end)))))

(defun neomoon-log-box-test--boxed-p (start end)
  "Every character from START to END has the box face."
  (cl-loop for pos from start below end
           always (memq 'neomoon-log-box (ensure-list (get-text-property pos 'face)))))

(ert-deftest neomoon-log-box-spans-the-log-only ()
  (with-temp-buffer
    (insert "before\n")
    (neomoon-log-box-insert "stage.log" '("one" "two error"))
    (insert "after\n")
    (let ((span (neomoon-log-box-test--span)))
      (should (equal (buffer-substring-no-properties (car span) (cdr span))
                     "  stage.log\n  one\n  two error\n"))
      (should (neomoon-log-box-test--boxed-p (car span) (cdr span)))
      (should-not (neomoon-log-box-test--boxed-p 1 2))
      (should-not (neomoon-log-box-test--boxed-p (cdr span) (1+ (cdr span)))))))

(ert-deftest neomoon-log-box-background-derives-from-default ()
  "The box background is the default one slightly raised, never the selection colour."
  (cl-letf (((symbol-function 'face-background)
             (lambda (face &rest _) (if (eq face 'default) "#000000" "#664400")))
            ((symbol-function 'face-foreground) (lambda (&rest _) "#ffffff")))
    (let ((face (neomoon-log-box--face)))
      (should (equal "#0F0F0F" (plist-get face :background))))))

(ert-deftest neomoon-log-box-keeps-line-faces ()
  (with-temp-buffer
    (neomoon-log-box-insert "x" (list (propertize "bad" 'face 'error)))
    (goto-char (point-min))
    (search-forward "bad")
    (should (memq 'error (ensure-list (get-text-property (match-beginning 0) 'face))))))

(ert-deftest neomoon-log-box-folds-long-logs ()
  (with-temp-buffer
    (neomoon-log-box-insert "x" (mapcar #'number-to-string (number-sequence 1 10)) 3)
    (let ((visible (string-trim (buffer-substring-no-properties (point-min) (point-max)))))
      (should (string-match-p "7.more" visible))
      (should-not (string-match-p "^  1$" (buffer-string))))
    (goto-char (point-min))
    (re-search-forward "7.more")
    (let ((fold (get-char-property (match-beginning 0) 'button)))
      (should (eq (widget-type fold) 'widgetry-button))
      (funcall (widget-get fold :notify) fold))
    (should (string-match-p "^  1$" (buffer-string)))
    (should-not (string-match-p "more" (buffer-string)))
    (let ((span (neomoon-log-box-test--span)))
      (should (= (cdr span) (point-max)))
      (should (neomoon-log-box-test--boxed-p (car span) (cdr span))))))

(ert-deftest neomoon-log-box-update-page-logs ()
  (let ((file (make-temp-file "stage" nil ".log" "12:00:01 start\n12:00:02 build failed\n")))
    (unwind-protect
        (with-temp-buffer
          (insert "head\n")
          (claude-update--insert-log "stage.log" file 4)
          (insert "tail\n")
          (let ((span (neomoon-log-box-test--span)))
            (should (string-prefix-p "  stage.log" (buffer-substring-no-properties (car span) (cdr span))))
            (should (string-suffix-p "build failed\n" (buffer-substring-no-properties (car span) (cdr span))))
            (should (neomoon-log-box-test--boxed-p (car span) (cdr span)))))
      (delete-file file))))

(ert-deftest neomoon-log-box-agent-output ()
  (with-temp-buffer
    (claude-task-detail--insert-run '(:status "done" :output ("out one" "out two") :result "ok") nil nil)
    (let ((span (neomoon-log-box-test--span)))
      (should span)
      (should (string-suffix-p "  out one\n  out two\n" (buffer-substring-no-properties (car span) (cdr span))))
      (should (neomoon-log-box-test--boxed-p (car span) (cdr span))))))

;;; neomoon-log-box-test.el ends here
