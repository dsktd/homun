;;; claude-errwatch-test.el --- ERT for the cockpit's error watch -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -l tests/el/claude-errwatch-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'claude-errwatch)
(require 'neomoon-test-helper)

(defvar claude-errwatch-test--sent nil)
(defvar claude-errwatch-test--alarms nil)

(defmacro claude-errwatch-test--box (&rest body)
  `(neomoon-test-with-temp-dir (dir "errwatch")
     (let* ((claude-errwatch-file (expand-file-name "errors.jsonl" dir))
          (claude-errwatch--signatures (make-hash-table :test #'equal))
          (claude-errwatch--timer-errors (make-hash-table :test #'eq :weakness 'key))
          (claude-errwatch--times nil) (claude-errwatch--sends nil)
          (claude-errwatch--last-load nil) (claude-errwatch--rev "test")
          (claude-errwatch--on t)
          (claude-errwatch-test--sent nil) (claude-errwatch-test--alarms nil)
          (claude-errwatch-send-function (lambda (text) (push text claude-errwatch-test--sent)))
          (claude-errwatch-alarm-function (lambda (text) (push text claude-errwatch-test--alarms))))
     (unwind-protect (progn ,@body)
       ;; a stale record schedules a zero timer; none outlives the test
       (dolist (tm timer-list)
         (when (eq (timer--function tm) #'claude-errwatch--repair)
           (cancel-timer tm)))))))

(defun claude-errwatch-test--run-timer (fn)
  "Run FN as a timer through the watch, as `timer-event-handler' would."
  (let ((timer (timer-create)))
    (timer-set-function timer fn)
    (claude-errwatch--timer (lambda (tm) (ignore-errors (funcall (timer--function tm)))) timer)
    timer))

(ert-deftest claude-errwatch-captures-a-timer-error-with-frames ()
  (claude-errwatch-test--box
   (claude-errwatch-test--run-timer (lambda () (car 1)))
   (let ((row (aref (claude-errwatch-list) 0)))
     (should (equal (alist-get 'kind row) "timer"))
     (should (equal (alist-get 'error row) "wrong-type-argument"))
     (should (equal (alist-get 'handled row) "sent")))
   (should (= 1 (length claude-errwatch-test--sent)))
   (should (string-match-p "frames:" (car claude-errwatch-test--sent)))
   (should (file-exists-p claude-errwatch-file))))

(ert-deftest claude-errwatch-one-signature-per-shape ()
  (claude-errwatch-test--box
   ;; two different closures of one arity, two arg counts: one signature
   (dotimes (i 5)
     (let ((f (let ((x i)) (lambda (a) (+ a x)))))
       (claude-errwatch-record "timer" "homun-x" (list 'wrong-number-of-arguments f i))))
   (should (= 1 (hash-table-count claude-errwatch--signatures)))
   (should (= 5 (alist-get 'count (aref (claude-errwatch-list) 0))))
   (should (= 1 (length claude-errwatch-test--sent)))
   (should (string-match-p "#\\[1-1\\]" (car claude-errwatch-test--sent)))))

(ert-deftest claude-errwatch-warnings-are-counted-not-sent ()
  (claude-errwatch-test--box
   (claude-errwatch-record "warning" "bytecomp" "docstring wider than 80 characters")
   (should (null claude-errwatch-test--sent))
   (should (= 1 (claude-errwatch-count-1h)))))

(ert-deftest claude-errwatch-compile-warnings-are-one-quiet-line ()
  (claude-errwatch-test--box
   (dotimes (_ 3) (claude-errwatch--warning 'bytecomp "docstring wider than 80 characters" :warning))
   (claude-errwatch--warning '(comp foo) "other" :warning)
   (should (null claude-errwatch-test--sent))
   (should (= 2 (hash-table-count claude-errwatch--signatures)))
   (should (= 4 (apply #'+ (mapcar (lambda (r) (alist-get 'count r)) (claude-errwatch-list)))))
   (with-temp-buffer
     (insert-file-contents claude-errwatch-file)
     (should (= 2 (count-matches "\"compile-warning\"" (point-min) (point-max)))))))

(ert-deftest claude-errwatch-stale-reload-repairs-once ()
  (claude-errwatch-test--box
   (let* ((file (expand-file-name "claude-errwatch-stale.el" dir))
          (claude-errwatch-neomoon-dir (file-name-as-directory dir)))
     (with-temp-file file
       (insert ";;; -*- lexical-binding: t -*-\n(defun claude-errwatch-stale-fn (a b) (+ a b))\n(provide 'claude-errwatch-stale)\n"))
     (load file nil t t)
     (setq claude-errwatch--last-load (float-time))
     (let ((data (list 'wrong-number-of-arguments 'claude-errwatch-stale-fn 1)))
       (claude-errwatch-record "timer" "claude-errwatch-stale-fn" data)
       (should (equal (alist-get 'handled (aref (claude-errwatch-list) 0)) "reloading"))
       (should (null claude-errwatch-test--sent))
       ;; the repair runs from a zero timer
       (with-temp-file file (insert ";;; -*- lexical-binding: t -*-\n(defun claude-errwatch-stale-fn (a) a)\n"))
       (claude-errwatch--repair (car (hash-table-keys claude-errwatch--signatures))
                                (car (hash-table-values claude-errwatch--signatures)))
       (should (= 1 (claude-errwatch-stale-fn 1)))
       (should (equal (alist-get 'handled (aref (claude-errwatch-list) 0)) "reloaded"))
       ;; back again: the repair failed, the manager hears it once
       (claude-errwatch-record "timer" "claude-errwatch-stale-fn" data)
       (claude-errwatch-record "timer" "claude-errwatch-stale-fn" data)
       (should (= 1 (length claude-errwatch-test--alarms)))
       (should (= 1 (claude-errwatch-failed-count)))))))

(ert-deftest claude-errwatch-no-stale-repair-without-a-load ()
  (claude-errwatch-test--box
   (claude-errwatch-record "timer" "car" (list 'void-function 'nope))
   (should (equal (alist-get 'handled (aref (claude-errwatch-list) 0)) "sent"))))

(ert-deftest claude-errwatch-cancels-a-runaway-timer ()
  (claude-errwatch-test--box
   (let* ((claude-errwatch-runaway-per-minute 3)
          (timer (run-at-time 3600 60 (lambda () (car 1)))))
     (unwind-protect
         (progn
           ;; up to the limit it keeps running
           (dotimes (_ 3)
             (claude-errwatch--timer (lambda (tm) (ignore-errors (funcall (timer--function tm)))) timer))
           (should (memq timer timer-list))
           (should-not (seq-find (lambda (r) (equal (alist-get 'kind r) "timer-cancelled"))
                                 (claude-errwatch-list)))
           (claude-errwatch--timer (lambda (tm) (ignore-errors (funcall (timer--function tm)))) timer)
           (should-not (memq timer timer-list))
           (should (seq-find (lambda (r) (equal (alist-get 'kind r) "timer-cancelled"))
                             (claude-errwatch-list))))
       (cancel-timer timer)))))

(ert-deftest claude-errwatch-counts-a-handled-failure-without-sending ()
  (claude-errwatch-test--box
   (claude-errwatch-record "handled" "claude-browse-url" '(portal-failed "No connection to bus"))
   (should (= (claude-errwatch-count-1h) 1))
   (should-not claude-errwatch-test--sent)))

;; The mechanic gets at most `claude-errwatch-hourly-sends' reports in any hour, over
;; all errors together; what is over stays listed as unsent, and the cap lifts an hour on
(ert-deftest claude-errwatch-sends-are-capped-per-hour ()
  (claude-errwatch-test--box
   (dotimes (i (+ claude-errwatch-hourly-sends 2))
     (claude-errwatch-record "timer" (format "source-%d" i) '(error "boom")))
   (should (= (length claude-errwatch-test--sent) claude-errwatch-hourly-sends))
   (should (= (hash-table-count claude-errwatch--signatures) (+ claude-errwatch-hourly-sends 2)))
   (let ((unsent (seq-filter (lambda (r) (eq (alist-get 'sent r) :false))
                             (append (claude-errwatch-list) nil))))
     (should (equal (sort (mapcar (lambda (r) (alist-get 'source r)) unsent) #'string<)
                    '("source-10" "source-11"))))
   ;; every one of them is still counted
   (should (= (claude-errwatch-count-1h) (+ claude-errwatch-hourly-sends 2)))
   (setq claude-errwatch--sends (mapcar (lambda (at) (- at 3601)) claude-errwatch--sends))
   (claude-errwatch-record "timer" "source-later" '(error "boom"))
   (should (= (length claude-errwatch-test--sent) (1+ claude-errwatch-hourly-sends)))
   (should (string-match-p "source-later" (car claude-errwatch-test--sent)))))

;; A repeating error is written to errors.jsonl at its 1st, 10th, 100th... occurrence
(ert-deftest claude-errwatch-log-thins-out-a-repeating-error ()
  (claude-errwatch-test--box
   (dotimes (_ 25) (claude-errwatch-record "timer" "homun-x" '(error "boom")))
   (claude-errwatch-record "timer" "homun-y" '(error "other"))
   (should (equal (with-temp-buffer
                    (insert-file-contents claude-errwatch-file)
                    (mapcar (lambda (line)
                              (let-alist (json-parse-string line :object-type 'alist)
                                (should (string-match-p "boom\\|other" .message))
                                (list .source .count)))
                            (split-string (buffer-string) "\n" t)))
                  '(("homun-x" 1) ("homun-x" 10) ("homun-y" 1))))
   (should (= 2 (length claude-errwatch-test--sent)))))

;; A command's error still reaches the handler that was there; the user's own keys
;; (the edge of a buffer, a quit, read-only text) are not faults, a process filter's
;; error is one of kind filter
(ert-deftest claude-errwatch-command-errors-skip-the-users-keys ()
  (claude-errwatch-test--box
   (let* ((shown nil)
          (claude-errwatch--previous-command-error (lambda (data &rest _) (push (car data) shown)))
          (this-command 'some-command))
     (dolist (data '((end-of-buffer) (quit) (user-error "No") (buffer-read-only) (search-failed "x")))
       (claude-errwatch--command-error data "" nil))
     (should (= 5 (length shown)))
     (should (zerop (hash-table-count claude-errwatch--signatures)))
     (should-not claude-errwatch-test--sent)
     (claude-errwatch--command-error '(wrong-type-argument listp 1) "" nil)
     (claude-errwatch--command-error '(void-variable x) "error in process filter: " 'my-filter)
     (claude-errwatch--command-error '(void-variable x) "error in process sentinel: " 'my-sentinel)
     (should (= 8 (length shown)))
     (should (equal (sort (mapcar (lambda (r) (list (alist-get 'kind r) (alist-get 'source r)))
                                  (append (claude-errwatch-list) nil))
                          (lambda (a b) (string< (car a) (car b))))
                    '(("command" "some-command") ("filter" "my-filter") ("sentinel" "my-sentinel"))))
     (should (= 3 (length claude-errwatch-test--sent))))))

;; The watch never takes the daemon down with it: a failure of its own is swallowed,
;; and the third switches it off
(ert-deftest claude-errwatch-own-failures-switch-it-off ()
  (claude-errwatch-test--box
   (let ((claude-errwatch--failures 0) (stopped 0)
         (claude-errwatch-send-function (lambda (_) (error "no transport"))))
     (cl-letf (((symbol-function 'claude-errwatch-stop)
                (lambda () (cl-incf stopped) (setq claude-errwatch--on nil))))
       (dotimes (i 2) (claude-errwatch-record "timer" (format "s%d" i) '(error "boom")))
       (should (= stopped 0))
       (should claude-errwatch--on)
       (claude-errwatch-record "timer" "s2" '(error "boom"))
       (should (= stopped 1))
       ;; off: nothing more is noted
       (claude-errwatch-record "timer" "s3" '(error "boom"))
       (should (= 3 (hash-table-count claude-errwatch--signatures)))))))

;; Resolved: not seen for `claude-errwatch-resolve-hours', or its source file loaded after its last sight
(ert-deftest claude-errwatch-resolved-by-age ()
  (claude-errwatch-test--box
   (let ((e (claude-errwatch-record "timer" "s1" '(error "boom")))
         (claude-errwatch-resolve-hours 24))
     (should-not (claude-errwatch--resolved-p e))
     (should-not (claude-errwatch--resolved-p e (+ (float-time) (* 23 3600))))
     (should (claude-errwatch--resolved-p e (+ (float-time) (* 25 3600))))
     (should (eq :false (alist-get 'resolved (aref (claude-errwatch-list) 0))))
     (plist-put e :last (- (float-time) (* 25 3600)))
     (should (eq t (alist-get 'resolved (aref (claude-errwatch-list) 0)))))))

(ert-deftest claude-errwatch-resolved-by-reload ()
  (claude-errwatch-test--box
   (let ((e (claude-errwatch-record "timer" "s1" '(error "boom")))
         (claude-errwatch--loads (make-hash-table :test #'equal)))
     (plist-put e :file "/tmp/some-source.el")
     (claude-errwatch--loaded "/tmp/other.el")
     (should-not (claude-errwatch--resolved-p e))
     (puthash "/tmp/some-source" (+ (float-time) 5) claude-errwatch--loads)
     (should (claude-errwatch--resolved-p e))
     ;; seen again after the reload: open again
     (plist-put e :last (+ (float-time) 10))
     (should-not (claude-errwatch--resolved-p e (+ (float-time) 11))))))

(ert-deftest claude-errwatch-loaded-notes-every-file ()
  (let ((claude-errwatch--loads (make-hash-table :test #'equal)))
    (claude-errwatch--loaded "/tmp/x.elc")
    (should (gethash "/tmp/x" claude-errwatch--loads))))

(defun claude-errwatch-test--boom ()
  (interactive)
  (car 1))

(defun claude-errwatch-test--last-record ()
  (with-temp-buffer
    (insert-file-contents claude-errwatch-file)
    (goto-char (point-max))
    (forward-line -1)
    (json-parse-buffer :object-type 'alist)))

(ert-deftest claude-errwatch-command-error-carries-frames-and-commands ()
  "A command's error has its frames, this-command, last-command and buffer."
  (claude-errwatch-test--box
   (let ((claude-errwatch--previous-command-error #'ignore)
         (last-command 'previous-thing) (this-command 'claude-errwatch-test--boom))
     (advice-add 'command-execute :around #'claude-errwatch--command-execute)
     (unwind-protect
         (with-temp-buffer
           (rename-buffer "boom-buffer")
           (let ((err (condition-case e (command-execute #'claude-errwatch-test--boom) (error e))))
             (claude-errwatch--command-error err "" nil)))
       (advice-remove 'command-execute #'claude-errwatch--command-execute))
     (let ((row (claude-errwatch-test--last-record)))
       (should (equal '("car" "funcall-interactively" "command-execute")
                      (seq-take (append (alist-get 'frames row) nil) 3)))
       (should (equal (alist-get 'this-command row) "claude-errwatch-test--boom"))
       (should (equal (alist-get 'last-command row) "previous-thing"))
       (should (equal (alist-get 'buffer row) "boom-buffer"))))))

(ert-deftest claude-errwatch-filter-error-carries-frames ()
  "A wrapped process filter or sentinel hands its frames to the record."
  (claude-errwatch-test--box
   (let ((claude-errwatch--previous-command-error #'ignore))
     (let* ((fn (claude-errwatch--wrap-handler
                 (lambda (&rest _) (claude-errwatch-test--boom))))
            (err (condition-case e (funcall fn nil "x") (error e))))
       (claude-errwatch--command-error err "Error running process filter" nil)
       (let ((row (claude-errwatch-test--last-record)))
         (should (equal (alist-get 'kind row) "filter"))
         (should (equal "car" (aref (alist-get 'frames row) 0))))))))

(ert-deftest claude-errwatch-defer-splits-the-slow-part-into-jobs ()
  (claude-errwatch-test--box
   (let ((claude-errwatch-defer t) (jobs nil) (looked nil))
     (cl-letf (((symbol-function 'neomoon-sched-after-idle)
                (lambda (_s fn name &rest _) (push (cons name fn) jobs)))
               ((symbol-function 'claude-errwatch--source-file)
                (lambda (_) (setq looked t) nil)))
       (claude-errwatch-record "timer" "some-fn" '(error "boom"))
       (should-not claude-errwatch-test--sent)
       (should-not (file-exists-p claude-errwatch-file))
       (should (= (length jobs) 1))
       (funcall (cdr (pop jobs)))
       (should (file-exists-p claude-errwatch-file))
       (should-not claude-errwatch-test--sent)
       (should (= (length jobs) 1))
       (funcall (cdr (pop jobs)))
       (should (= (length claude-errwatch-test--sent) 1))
       (should-not looked)))))

(ert-deftest claude-errwatch-defer-counts-repeats-while-pending ()
  (claude-errwatch-test--box
   (let ((claude-errwatch-defer t) (jobs nil) entry)
     (cl-letf (((symbol-function 'neomoon-sched-after-idle)
                (lambda (_s fn name &rest _) (push (cons name fn) jobs))))
       (dotimes (_ 11) (setq entry (claude-errwatch-record "timer" "some-fn" '(error "boom"))))
       (should (= (length jobs) 1))
       (should (= 11 (plist-get entry :count)))))))

(ert-deftest claude-errwatch-guard-reports-a-swallowed-error ()
  (claude-errwatch-test--box
   (should-not (neomoon-sched-guard 'some-step (car 1)))
   (let ((row (aref (claude-errwatch-list) 0)))
     (should (equal (alist-get 'kind row) "swallowed"))
     (should (equal (alist-get 'source row) "some-step"))
     (should (equal (alist-get 'error row) "wrong-type-argument")))
   (should (equal (neomoon-sched-guard 'ok 5) 5))))

(ert-deftest claude-errwatch-events-tick-failure-is-reported ()
  (require 'claude-events)
  (claude-errwatch-test--box
   (let ((claude-events--items nil) (claude-events--tick-state nil)
         (claude-events--rate-until nil) (claude-events--unread nil))
     (cl-letf (((symbol-function 'claude-events--read-log) #'ignore)
               ((symbol-function 'claude-events--read-transcript) (lambda () (error "boom")))
               ((symbol-function 'claude-events--check-stall) #'ignore)
               ((symbol-function 'claude-events--check-mcp) #'ignore)
               ((symbol-function 'claude-events--refresh-view) #'ignore))
       (claude-events--tick)
       (let ((row (aref (claude-errwatch-list) 0)))
         (should (equal (alist-get 'source row) "claude-events--read-transcript"))
         (should (equal (alist-get 'kind row) "swallowed")))))))

(defun claude-errwatch-test--source (row) (alist-get 'source row))

(ert-deftest claude-errwatch-for-you-source-failure-is-reported ()
  (require 'neomoon-for-you)
  (claude-errwatch-test--box
   (cl-letf (((symbol-function 'claude-approve--requests) (lambda () (error "boom")))
             ((symbol-function 'neomoon-for-you--widgets) #'ignore)
             ((symbol-function 'neomoon-for-you-filed) #'ignore))
     (neomoon-for-you-items)
     (should (equal "claude-approve--requests"
                    (claude-errwatch-test--source (aref (claude-errwatch-list) 0)))))))

(ert-deftest claude-errwatch-compose-claim-check-failure-is-reported ()
  (require 'claude-compose-queue)
  (claude-errwatch-test--box
   (cl-letf (((symbol-function 'claude-compose--queue-names) (lambda (&rest _) '("x")))
             ((symbol-function 'claude-compose--sync) (lambda () (error "boom"))))
     (claude-compose--claim-check)
     (should (equal "claude-compose--sync"
                    (claude-errwatch-test--source (aref (claude-errwatch-list) 0)))))))

(ert-deftest claude-errwatch-freeze-tick-and-layout-restore-failures-are-reported ()
  (require 'neomoon-freeze-watch)
  (require 'neomoon-layout)
  (claude-errwatch-test--box
   (let ((neomoon-freeze-watch--last nil))
     (cl-letf (((symbol-function 'neomoon-freeze-watch--metrics) (lambda (_) (error "boom")))
               ((symbol-function 'neomoon-freeze-watch--claim) #'ignore)
               ((symbol-function 'neomoon-stall--update) #'ignore))
       (neomoon-freeze-watch-tick)))
   (progn
     (let ((neomoon-layout-state-file (make-temp-file "layout" nil ".eld")))
       (neomoon-data-write-eld neomoon-layout-state-file '(1))
       (cl-letf (((symbol-function 'display-graphic-p) (lambda (&rest _) t))
                 ((symbol-function 'neomoon-sched-after-idle) (lambda (_s fn &rest _) (funcall fn)))
                 ((symbol-function 'neomoon-layout-restore) (lambda () (error "boom"))))
         (neomoon-layout--restore-from-file))))
   (should (equal '("neomoon-freeze-watch--metrics" "neomoon-layout-restore")
                  (sort (mapcar #'claude-errwatch-test--source (append (claude-errwatch-list) nil)) #'string<)))))

(ert-deftest claude-errwatch-quiet-timer-run-names-nothing ()
  "A timer that does not fail costs no name: the source is worked out on an error only."
  (claude-errwatch-test--box
   (let ((named 0))
     (cl-letf (((symbol-function 'claude-errwatch--fn-name)
                (lambda (&rest _) (cl-incf named) "x")))
       (claude-errwatch-test--run-timer (lambda () nil)))
     (should (= named 0)))))

;;; claude-errwatch-test.el ends here
