;;; neomoon-events-check-test.el --- ERT for the event subscription and the drift checker -*- lexical-binding: t -*-

(require 'ert)
(require 'json)
(require 'neomoon-events)
(require 'neomoon-events-check)

(defun neomoon-events-check-test--ev (seq kind key)
  (list :seq seq :src "x" :kind kind :key key :data nil))

;;; Board state derived from events

(ert-deftest neomoon-events-board-state-folds-starts-and-ends ()
  (let ((state (make-hash-table :test 'equal)))
    (dolist (e (list (neomoon-events-check-test--ev 1 "agent.start" "a1")
                     (neomoon-events-check-test--ev 2 "job.start" "build")
                     (neomoon-events-check-test--ev 3 "agent.start" "a2")
                     (neomoon-events-check-test--ev 4 "agent.end" "a1")
                     (neomoon-events-check-test--ev 5 "turn.stop" "s")))
      (neomoon-events-board-apply state e))
    (should (equal (sort (hash-table-keys state) (lambda (a b) (string< (cdr a) (cdr b))))
                   '((subagent . "a2") (job . "build"))))))

(ert-deftest neomoon-events-board-apply-reports-whether-a-row-changed ()
  (let ((state (make-hash-table :test 'equal)))
    (should (neomoon-events-board-apply state (neomoon-events-check-test--ev 1 "agent.start" "a1")))
    (should-not (neomoon-events-board-apply state (neomoon-events-check-test--ev 2 "agent.start" "a1")))
    (should-not (neomoon-events-board-apply state (neomoon-events-check-test--ev 3 "tool.start" "a1")))))

;;; The checker

(defun neomoon-events-check-test--rows (&rest pairs)
  (mapcar (lambda (p) (list :kind (car p) :id (cdr p) :running t)) pairs))

(ert-deftest neomoon-events-check-no-drift ()
  (let ((events (list (neomoon-events-check-test--ev 1 "agent.start" "a1")
                      (neomoon-events-check-test--ev 2 "job.start" "build"))))
    (should-not (neomoon-events-check events (neomoon-events-check-test--rows '(subagent . "a1") '(job . "build"))))))

(ert-deftest neomoon-events-check-reports-both-directions ()
  (let* ((events (list (neomoon-events-check-test--ev 1 "agent.start" "a1")
                       (neomoon-events-check-test--ev 2 "agent.start" "gone")))
         (drift (neomoon-events-check events (neomoon-events-check-test--rows '(subagent . "a1") '(job . "new")))))
    (should (equal (plist-get drift :only-events) '((subagent . "gone"))))
    (should (equal (plist-get drift :only-sources) '((job . "new"))))))

(ert-deftest neomoon-events-check-ignores-row-kinds-the-log-does-not-cover ()
  (should-not (neomoon-events-check nil (list (list :kind 'shell :id "s1" :running t)
                                            (list :kind 'subagent :id "done" :running nil)))))

;;; The subscription

(defmacro neomoon-events-check-test--sub (events &rest body)
  "Run BODY with a fake homund that serves EVENTS (JSON lines) and a seq file of their last seq."
  (declare (indent 1))
  `(let* ((dir (make-temp-file "hsub" t))
          (log (expand-file-name "events.jsonl" dir))
          (script (expand-file-name "homund" dir))
          (neomoon-events-dir (file-name-as-directory dir))
          (neomoon-events-program script)
          (neomoon-events-poll-interval 0.2)
          (neomoon-events--subscribers nil) (neomoon-events--seq nil)
          (neomoon-events--watch nil)
          (process-environment (cons (concat "HEV_EVENTS=" log) process-environment)))
     (with-temp-file script
       (insert "#!/bin/sh\n[ \"$1 $2\" = \"events read\" ] || exit 0\nawk -v s=\"$4\" -F'\"seq\":' '{split($2,a,\",\"); if (a[1]+0>s) print}' \"$HEV_EVENTS\"\n"))
     (set-file-modes script #o755)
     (with-temp-file log (dolist (e ,events) (insert e "\n")))
     (unwind-protect (progn ,@body) (neomoon-events-unsubscribe-all) (delete-directory dir t))))

(defun neomoon-events-check-test--wait-for (pred)
  (let ((end (+ (float-time) 5)))
    (while (and (< (float-time) end) (not (funcall pred))) (accept-process-output nil 0.05))))

(ert-deftest neomoon-events-subscribe-delivers-events-after-the-tail ()
  (neomoon-events-check-test--sub '("{\"seq\":1,\"kind\":\"a\"}")
    (write-region "1" nil (expand-file-name "seq" neomoon-events-dir) nil 'silent)
    (let (got)
      (should (neomoon-events-subscribe 't1 (lambda (e) (push (plist-get e :seq) got))))
      (with-temp-buffer
        (insert "{\"seq\":1,\"kind\":\"a\"}\n{\"seq\":2,\"kind\":\"b\"}\n")
        (write-region nil nil (expand-file-name "events.jsonl" neomoon-events-dir) nil 'silent))
      (write-region "2" nil (expand-file-name "seq" neomoon-events-dir) nil 'silent)
      ;; no inotify needed: the stat poll finds it
      (neomoon-events-check-test--wait-for (lambda () got))
      (should (equal got '(2))))))

(ert-deftest neomoon-events-subscribe-refuses-without-events-capability ()
  (let ((neomoon-events-program "/nonexistent/homund") (neomoon-events--subscribers nil))
    (should-not (neomoon-events-subscribe 't1 #'ignore))
    (should-not neomoon-events--subscribers)))

(ert-deftest neomoon-events-subscription-ingests-for-the-pending-overlay ()
  (neomoon-events-check-test--sub nil
    (write-region "0" nil (expand-file-name "seq" neomoon-events-dir) nil 'silent)
    (let ((neomoon-events--pending (make-hash-table :test 'equal)))
      (cl-letf (((symbol-function 'neomoon-events-emit) #'ignore))
        (let ((id (neomoon-events-command "board" "setting.set" "k")))
          (should (neomoon-events-subscribe 't1 #'ignore))
          (with-temp-buffer
            (insert (format "{\"seq\":1,\"kind\":\"setting.set\",\"key\":\"k\",\"data\":{\"cmd_id\":\"%s\"}}\n" id))
            (write-region nil nil (expand-file-name "events.jsonl" neomoon-events-dir) nil 'silent))
          (write-region "1" nil (expand-file-name "seq" neomoon-events-dir) nil 'silent)
          (neomoon-events-check-test--wait-for (lambda () (null (neomoon-events-pending-get id))))
          (should-not (neomoon-events-pending-get id)))))))

(provide 'neomoon-events-check-test)
;;; neomoon-events-check-test.el ends here
