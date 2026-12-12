;;; neomoon-view-core-test.el --- key index, re-entrancy, enter, check  -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)
(require 'neomoon-view)

(defun neomoon-view-core-test--nodes (&rest keys)
  (mapcar (lambda (k) (list k k (symbol-name k))) keys))

(defun neomoon-view-core-test--print (text) (insert text "\n"))

(ert-deftest neomoon-view-core-run-resets-its-own-buffer ()
  "A thunk that leaves another buffer current still frees this one; a failing thunk
does not drop the queue."
  (let ((a (generate-new-buffer " *view-a*")) (b (generate-new-buffer " *view-b*")) ran)
    (unwind-protect
        (with-current-buffer a
          (neomoon-view--run
           (lambda ()
             (neomoon-view--run (lambda () (push 'queued ran)))
             (neomoon-view--run (lambda () (error "boom")))
             (neomoon-view--run (lambda () (push 'after ran)))
             (set-buffer b)
             (error "first")))
          (should (equal (reverse ran) '(queued after)))
          (should-not neomoon-view--busy)
          (should-not neomoon-view--queue)
          (with-current-buffer b (should-not neomoon-view--busy)))
      (kill-buffer a) (kill-buffer b))))

(ert-deftest neomoon-view-core-nested-render-is-a-single-render ()
  (let (single nested)
    (with-temp-buffer
      (neomoon-view-draw (neomoon-view-core-test--nodes 'a 'b) #'neomoon-view-core-test--print)
      (setq single (buffer-string)))
    (with-temp-buffer
      (let ((depth 0) (again t))
        (neomoon-view-draw
         (neomoon-view-core-test--nodes 'a 'b)
         (lambda (text)
           (cl-incf depth)
           (should (= depth 1))
           (when again
             (setq again nil)
             (neomoon-view-draw (neomoon-view-core-test--nodes 'a 'b) #'neomoon-view-core-test--print))
           (insert text "\n")
           (cl-decf depth))))
      (setq nested (buffer-string))
      (should (equal single nested))
      (should-not (neomoon-view-check)))))

(ert-deftest neomoon-view-core-board-draw-with-redrawing-hook-is-one-table ()
  (require 'claude-board)
  (let ((claude-board-visible-columns '(task))
        (tasks (list (list :kind 'agent :desc "Fix" :running t :transcript "/x/a.jsonl"
                           :started 1000.0 :id "a1"))))
    (cl-letf (((symbol-function 'claude-board--mains) #'ignore)
              ((symbol-function 'claude-board--tasks) (lambda () tasks))
              ((symbol-function 'claude-board--meters) #'ignore)
              ((symbol-function 'claude-touch) #'ignore))
      (with-temp-buffer
        (claude-board-mode)
        (set-window-buffer (selected-window) (current-buffer))
        (let ((again 0))
          (cl-letf (((symbol-function 'claude-board--watch)
                     (lambda (&rest _) (when (< again 2) (cl-incf again) (claude-board--draw t)))))
            (claude-board--draw t)))
        (should (= 1 (how-many "^Status  Task" (point-min) (point-max))))
        (should-not (neomoon-view-check))
        (neomoon-sched-cancel (cons 'board-resize (current-buffer)))))))

(ert-deftest neomoon-view-core-duplicate-key-is-reported-once ()
  (let (seen)
    (cl-letf (((symbol-function 'claude-errwatch-record)
               (lambda (&rest args) (push args seen))))
      (with-temp-buffer
        (dotimes (_ 3)
          (neomoon-view-draw (neomoon-view-core-test--nodes 'a 'a 'b) #'neomoon-view-core-test--print))
        (should (= 1 (length seen)))
        (should (string-match-p "duplicate" (nth 2 (car seen))))
        (should (equal (buffer-string) "a\na\nb\n"))
        (should-not (neomoon-view-check))))))

(ert-deftest neomoon-view-core-enter-runs-hook-and-keeps-order ()
  (with-temp-buffer
    (neomoon-view-draw (neomoon-view-core-test--nodes 'a 'c) #'neomoon-view-core-test--print)
    (let (got)
      (let ((neomoon-view-entered-functions (list (lambda (k s e) (push (list k s e) got)))))
        (neomoon-view-enter (neomoon-view-core-test--nodes 'b) 'c)
        (neomoon-view-enter (neomoon-view-core-test--nodes 'd)))
      (should (equal (buffer-string) "a\nb\nc\nd\n"))
      (should (equal (nreverse got) '((b 3 5) (d 7 9))))
      (should (equal (neomoon-view-region 'c) '(5 . 7)))
      (should-not (neomoon-view-check)))))

(ert-deftest neomoon-view-core-enter-duplicates-stay-distinct ()
  (with-temp-buffer
    (neomoon-view-draw (neomoon-view-core-test--nodes 'a) #'neomoon-view-core-test--print)
    (neomoon-view-enter (list (list 'a 1 "x") (list 'a 2 "y")))
    (neomoon-view-enter (list (list 'a 3 "z")))
    (should (equal (buffer-string) "a\nx\ny\nz\n"))
    (should (equal (neomoon-view-key-at 3) '(a enter 1)))
    (should (neomoon-view-region '(a enter 3)))
    (should-not (neomoon-view-check))))

(defvar widgetry-mouse-down-at)

(ert-deftest neomoon-view-core-update-held-by-a-press-is-drawn-after ()
  (with-temp-buffer
    (neomoon-view-draw (neomoon-view-core-test--nodes 'a 'b) #'neomoon-view-core-test--print)
    (let ((pressed t) (widgetry-mouse-down-at (copy-marker 1)) timers)
      (cl-letf (((symbol-function 'widgetry-gesture-p) (lambda () pressed))
                ((symbol-function 'run-with-timer)
                 (lambda (_s _r fn &rest args) (push (cons fn args) timers) nil)))
        (neomoon-view-update (list 'a 'a2 "new"))
        (should (equal (buffer-string) "a\nb\n"))
        (should (= 1 (length timers)))
        (setq pressed nil)
        (apply (caar timers) (cdar timers))
        (should (equal (buffer-string) "new\nb\n"))
        (should-not (neomoon-view-check))))))

(ert-deftest neomoon-view-core-check-finds-unkeyed-text ()
  (with-temp-buffer
    (neomoon-view-draw (neomoon-view-core-test--nodes 'a 'b) #'neomoon-view-core-test--print)
    (let ((inhibit-read-only t))
      (remove-text-properties 1 3 '(neomoon-view-key nil)))
    (should (neomoon-view-check))))

(ert-deftest neomoon-view-core-bench ()
  (skip-unless (getenv "HOMUN_BENCH"))
  (with-temp-buffer
    (neomoon-view-draw (mapcar (lambda (i) (list i i (format "row %d" i))) (number-sequence 1 5000))
                       #'neomoon-view-core-test--print)
    ;; the first insertion into a big buffer moves its gap past every marker (about 6 ms):
    ;; one of each first, then the median of five, so the numbers are the code's own
    (neomoon-view-call-keeping-point #'ignore)
    (neomoon-view-enter (list (list 'warm 'warm "warm")) 2500)
    (neomoon-view-update (list 2501 'warm "warm"))
    (garbage-collect)
    (cl-flet ((median (fn)
                (nth 2 (sort (cl-loop for i below 5 collect (car (benchmark-run 1 (funcall fn i)))) #'<))))
      (let ((enter (median (lambda (i) (neomoon-view-enter (list (list (list 'new i) 'new "new")) 2500))))
            (update (median (lambda (i) (neomoon-view-update (list (+ 2000 i) 'x "changed"))))))
        (message "bench enter %.2f ms, update %.2f ms" (* 1000 enter) (* 1000 update))
        (should (< enter 0.005))
        (should (< update 0.003))))))

(provide 'neomoon-view-core-test)
