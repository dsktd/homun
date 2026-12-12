;;; claude-bus-test.el --- ERT for the cockpit's view of the user's words on the bus -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -l tests/el/claude-bus-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'claude-bus)
(require 'neomoon-test-helper)

(defmacro claude-bus-test--box (&rest body)
  `(neomoon-test-with-temp-dir (root "bus")
     (let* ((claude-bus-dir root)
            (claude-bus-device "host")
            (claude-bus-transport nil))
       ,@body)))

(defun claude-bus-test--mark (kind id &optional age)
  (let ((f (expand-file-name id (claude-bus-user-dir 'manager kind))))
    (make-directory (file-name-directory f) t)
    (write-region "" nil f nil 'silent)
    (when age (set-file-times f (time-subtract nil age)))))

(ert-deftest claude-bus-user-markers-decide-where ()
  (claude-bus-test--box
   (let ((a (claude-bus-user-write 'manager "one"))
         (b (progn (sleep-for 0.001) (claude-bus-user-write 'manager "two")))
         (c (progn (sleep-for 0.001) (claude-bus-user-write 'manager "three"))))
     (should (equal (claude-bus-user-names 'manager) (list a b c)))
     (claude-bus-test--mark "sending" a)
     (claude-bus-test--mark "claimed" b)
     (should (eq (claude-bus-user-where 'manager a) 'sending))
     (should (eq (claude-bus-user-where 'manager b) 'claimed))
     (should (eq (claude-bus-user-where 'manager c) 'queued))
     (should (equal (claude-bus-user-counts 'manager) '(:queued 1 :sending 1 :failed 0 :paused nil)))
     ;; the box keeps the files: the reader only marks
     (should (file-exists-p (expand-file-name b (claude-bus-user-dir 'manager)))))))

(ert-deftest claude-bus-user-retry-drops-the-failed-marker ()
  (claude-bus-test--box
   (let ((a (claude-bus-user-write 'manager "one")))
     (claude-bus-test--mark "failed" a)
     (claude-bus-user-pause 'manager t)
     (should (plist-get (claude-bus-user-counts 'manager) :paused))
     (should (eq (claude-bus-user-where 'manager a) 'failed))
     (claude-bus-user-retry 'manager a)
     (should (eq (claude-bus-user-where 'manager a) 'queued))
     (claude-bus-user-drop 'manager a)
     (should-not (claude-bus-user-where 'manager a)))))

(ert-deftest claude-bus-user-withdraw-only-before-a-claim ()
  (claude-bus-test--box
   (let ((a (claude-bus-user-write 'manager "one"))
         (b (progn (sleep-for 0.001) (claude-bus-user-write 'manager "two"))))
     (claude-bus-test--mark "sending" b)
     (should (eq t (claude-bus-user-withdraw 'manager a)))
     (should-not (claude-bus-user-where 'manager a))
     (should-not (claude-bus-user-withdraw 'manager a))
     (should (eq 'claimed (claude-bus-user-withdraw 'manager b)))
     (should (file-exists-p (expand-file-name b (claude-bus-user-dir 'manager)))))))

(ert-deftest claude-bus-user-prune-removes-delivered ()
  (claude-bus-test--box
   (let ((old (claude-bus-user-write 'manager "old"))
         (new (progn (sleep-for 0.001) (claude-bus-user-write 'manager "new"))))
     (claude-bus-test--mark "claimed" old (* 2 claude-bus-user-keep))
     (claude-bus-test--mark "claimed" new)
     (claude-bus-user-prune 'manager)
     (should-not (file-exists-p (expand-file-name old (claude-bus-user-dir 'manager))))
     (should-not (claude-bus-user-where 'manager old))
     (should (eq (claude-bus-user-where 'manager new) 'claimed)))))

;;; claude-bus-test.el ends here
(ert-deftest claude-bus-unhandled-logs-counts-and-clears ()
  (claude-bus-test--box
   (let ((claude-bus--unhandled-seen (make-hash-table :test #'equal))
         (claude-bus-unhandled-count nil)
         (mode-line-misc-info nil)
         (inbox (claude-bus-path "stage" "inbox.jsonl"))
         got)
     (make-directory (file-name-directory inbox) t)
     (write-region (concat "{\"id\":\"a\",\"alarm\":\"x\",\"msg\":\"m\"}\n"
                           "not json\n"
                           "{\"id\":\"b\",\"alarm\":\"boom\",\"msg\":\"m\"}\n")
                   nil inbox nil 'silent)
     ;; Two tails on one inbox: each problem is logged once
     (dolist (_ '(1 2))
       (claude-bus-untail
        (claude-bus-tail inbox (lambda (m)
                                 (when (equal (plist-get m :alarm) "boom") (error "bad"))
                                 (push m got))
                         :backlog 100000)))
     (should (= (length got) 2))
     (let ((log (claude-bus--unhandled-entries)))
       (should (equal (mapcar (lambda (e) (plist-get e :why)) log)
                      '("not a JSON object" "handler error: (error \"bad\")")))
       (should (equal (plist-get (cadr log) :id) "b")))
     (should (= claude-bus-unhandled-count 2))
     (should (member claude-bus--unhandled-segment (default-value 'mode-line-misc-info)))
     (should (equal (substring-no-properties (eval (cadr claude-bus--unhandled-segment) t))
                    " unhandled 2"))
     (claude-bus-unhandled-show)
     (should (= claude-bus-unhandled-count 0))
     (kill-buffer "*homun: unhandled*")
     (claude-bus--unhandled-recount)
     (should (= claude-bus-unhandled-count 0))
     ;; The mark's own time decides, not the file's modification time: that one is
     ;; the kernel's coarse clock and can be behind an entry logged just before
     (set-file-times (claude-bus--unhandled-mark) (time-subtract nil 60))
     (claude-bus--unhandled-recount)
     (should (= claude-bus-unhandled-count 0))
     ;; An entry after the log was opened counts again
     (claude-bus-unhandled inbox '(:id "c" :msg "later") "nobody")
     (claude-bus--unhandled-recount)
     (should (= claude-bus-unhandled-count 1))
     ;; A mark of an older version is empty: its modification time
     (write-region "" nil (claude-bus--unhandled-mark) nil 'silent)
     (set-file-times (claude-bus--unhandled-mark) (time-add nil 60))
     (claude-bus--unhandled-recount)
     (should (= claude-bus-unhandled-count 0))
     (set-file-times (claude-bus--unhandled-mark) (time-subtract nil 3600))
     (claude-bus--unhandled-recount)
     (should (= claude-bus-unhandled-count 3)))))

(ert-deftest claude-bus-user-error-reads-the-reason-from-the-log ()
  (claude-bus-test--box
   (let ((log (claude-bus-path "manager" "user-state" "log.jsonl")))
     (should-not (claude-bus-user-error 'manager "7"))
     (make-directory (file-name-directory log) t)
     (write-region "{\"id\":\"7\",\"error\":\"first\"}\n{\"id\":\"8\",\"error\":\"other\"}\n{\"id\":\"7\",\"error\":\"message is 5 bytes, larger than the limit of 1 KB\"}\nnot json\n"
                   nil log nil 'silent)
     (should (equal "message is 5 bytes, larger than the limit of 1 KB"
                    (claude-bus-user-error 'manager "7")))
     (should-not (claude-bus-user-error 'manager "9")))))

(ert-deftest claude-bus-send-refuses-over-the-limit ()
  (require 'claude-compose)
  (claude-bus-test--box
   (let ((err (should-error (claude-compose--bus-send
                             (claude-compose-route--make :role 'manager)
                             (make-string (1+ claude-bus-user-max-bytes) ?a))
                            :type 'user-error)))
     (should (string-match-p "1024 KB" (cadr err)))
     (should-not (claude-bus-user-names 'manager)))))

