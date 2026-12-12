;;; claude-agent-info-test.el --- ERT for the agent detail data and requests -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -L container/emacs/widgetry -l tests/el/claude-agent-info-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'claude-agent-info)
(require 'claude-task-detail)
(require 'claude-bus)
(require 'claude-tasks)

(defconst claude-agent-info-test--dir (file-name-directory (or load-file-name buffer-file-name)))
(defconst claude-agent-info-test--id "a2a9621589fa78630")

(defun claude-agent-info-test--read (name)
  (with-temp-buffer
    (insert-file-contents (expand-file-name name claude-agent-info-test--dir))
    (replace-regexp-in-string "@ROOT@" (expand-file-name "~/claude") (buffer-string) t t)))

(defmacro claude-agent-info-test--with (finished status &rest body)
  "Run BODY with the fixture agent's transcript and links row in a temp tree.
FINISHED appends the final lines; STATUS is the row's status."
  (declare (indent 2))
  `(let* ((coding-system-for-write (quote utf-8-unix)) (root (make-temp-file "agent-info" t))
          (sub (expand-file-name "-proj/sess1/subagents" root))
          (claude-agent-projects root)
          (claude-links-file (expand-file-name "links.jsonl" root))
          (claude-links--rows nil)
          (claude-agent--listings (make-hash-table :test #'equal)))
     (unwind-protect
         (progn
           (make-directory sub t)
           (with-temp-file (expand-file-name (format "agent-%s.jsonl" claude-agent-info-test--id) sub)
             (insert (claude-agent-info-test--read "agent-info-fixture.jsonl"))
             (when ,finished (insert (claude-agent-info-test--read "agent-info-final.jsonl"))))
           (with-temp-file (expand-file-name (format "agent-%s.meta.json" claude-agent-info-test--id) sub)
             (insert "{\"agentType\":\"implementer\",\"description\":\"Rich detail\"}"))
           (with-temp-file claude-links-file
             (insert (json-serialize (list :agent claude-agent-info-test--id :task "x" :kind "todo"
                                           :desc "Rich detail" :session "sess1" :start 1795900000
                                           :end (if (equal ,status "running") :null 1795900090)
                                           :status ,status :summary "cut off…" :commits []))
                     "\n"))
           ,@body)
       (delete-directory root t))))

(defun claude-agent-info-test--where-file (lines)
  (let ((file (make-temp-file "where" nil ".jsonl")))
    (with-temp-file file (dolist (l lines) (insert l "\n")))
    file))

(defun claude-agent-info-test--edit (path &optional branch)
  (format "{\"gitBranch\":%s,\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"tool_use\",\"id\":\"t\",\"name\":\"Edit\",\"input\":{\"file_path\":\"%s\"}}]}}"
          (if branch (format "\"%s\"" branch) "null") path))

(ert-deftest claude-agent-info-where-worktree-then-branch ()
  "Where is the newest worktree the agent touched, else its branch, else nil."
  (let* ((root (neomoon-root-dir))
         (claude-agent-info--incr (make-hash-table :test #'equal))
         (a(claude-agent-info-test--where-file
             (list (claude-agent-info-test--edit (concat root "old-ws/homun/a.el") "b1")
                   (claude-agent-info-test--edit (concat root "activity-tabs/homun/x.el") "b2"))))
         (b (claude-agent-info-test--where-file (list (claude-agent-info-test--edit "/tmp/x" "feature/z"))))
         (c (claude-agent-info-test--where-file (list (claude-agent-info-test--edit "/tmp/x")))))
    (should (equal "activity-tabs/homun" (claude-agent-info-where a)))
    (should (equal "feature/z" (claude-agent-info-where b)))
    (should-not (claude-agent-info-where c))
    (should-not (claude-agent-info-where nil))))

(ert-deftest claude-agent-info-where-is-cached ()
  "A second ask parses nothing; a grown file is read again only after the TTL."
  (let* ((root (neomoon-root-dir))
         (claude-agent-info--incr (make-hash-table :test #'equal))
         (file(claude-agent-info-test--where-file
                (list (claude-agent-info-test--edit (concat root "ws1/homun/a.el")))))
         (reads 0))
    (cl-letf* ((orig (symbol-function 'claude-agent-info--records))
               ((symbol-function 'claude-agent-info--records)
                (lambda (&rest args) (cl-incf reads) (apply orig args))))
      (should (equal "ws1/homun" (claude-agent-info-where file 1000)))
      (should (equal "ws1/homun" (claude-agent-info-where file 1001)))
      (should (= 1 reads))
      (with-temp-buffer (insert (claude-agent-info-test--edit (concat root "ws2/homun/a.el")) "\n")
                        (append-to-file (point-min) (point-max) file))
      (should (equal "ws1/homun" (claude-agent-info-where file 1002)))
      (should (= 1 reads))
      (should (equal "ws2/homun" (claude-agent-info-where file (+ 1000 claude-agent-info-where-ttl 1))))
      (should (= 2 reads)))))

(ert-deftest claude-agent-info-running ()
  (claude-agent-info-test--with nil "running"
    (let ((info (claude-agent-info claude-agent-info-test--id 1795900100)))
      (should (equal "running" (plist-get info :status)))
      (should (equal "claude-sonnet-5-5" (plist-get info :model)))
      (should (equal '("Build the rich agent detail." "Goal: show model and elapsed." "Limits: no publish.")
                     (plist-get info :goal)))
      (should (= 100 (plist-get info :elapsed)))
      (should (equal "Bash: make check" (plist-get info :tool)))
      (should (plist-get info :pending))
      (should (equal '("Committed the goal." "Now the live part." "Line three.") (plist-get info :output)))
      (should (equal '("ws1/homun") (plist-get info :worktrees)))
      (should (equal '("abc1234 Detail: goal") (plist-get info :commits)))
      (should-not (plist-get info :result)))))

(ert-deftest claude-agent-info-done-has-result-and-fixed-elapsed ()
  (claude-agent-info-test--with t "done"
    (let ((info (claude-agent-info claude-agent-info-test--id 1795999999)))
      (should (= 90 (plist-get info :elapsed)))
      (should-not (plist-get info :pending))
      (should (equal "Bash: make check" (plist-get info :tool)))
      (should (string-match-p "detail landed" (plist-get info :result))))))

(ert-deftest claude-agent-info-unknown-and-bad-ids ()
  (claude-agent-info-test--with nil "running"
    (should-not (plist-get (claude-agent-info "deadbeef00") :known))
    (should-error (claude-agent-info "../etc") :type 'wrong-type-argument)))

(ert-deftest claude-agent-info-json-round-trips ()
  (claude-agent-info-test--with nil "running"
    (let ((run (claude-task-detail-run-plist (claude-agent-info-json claude-agent-info-test--id))))
      (should (equal "running" (plist-get run :status)))
      (should (equal '("ws1/homun") (plist-get run :worktrees)))
      (should (eq t (plist-get run :pending))))))

(defun claude-agent-info-test--add-usage (sub)
  "Append two responses with usage to the fixture agent's transcript under SUB."
  (let ((coding-system-for-write 'utf-8-unix))
    (write-region
     (concat "{\"type\":\"assistant\",\"timestamp\":\"2026-11-28T10:00:30.000Z\",\"message\":{\"id\":\"m1\",\"role\":\"assistant\",\"content\":[],\"usage\":{\"input_tokens\":4,\"output_tokens\":1500,\"cache_read_input_tokens\":20000,\"cache_creation_input_tokens\":996}}}\n"
             "{\"type\":\"assistant\",\"timestamp\":\"2026-11-28T10:01:40.000Z\",\"message\":{\"id\":\"m2\",\"role\":\"assistant\",\"content\":[],\"usage\":{\"input_tokens\":0,\"output_tokens\":500,\"cache_read_input_tokens\":0,\"cache_creation_input_tokens\":0}}}\n")
     nil (expand-file-name (format "agent-%s.jsonl" claude-agent-info-test--id) sub) t 'quiet)))

(ert-deftest claude-agent-info-usage-in-the-detail ()
  "The detail has the agent's tokens and rate: live over the last minute while it runs,
the run's average once done; the phone gets the same through the JSON."
  (let ((claude-agent-usage--cache (make-hash-table :test #'equal))
        (now (float-time (date-to-time "2026-11-28T10:01:50.000Z"))))
    (claude-agent-info-test--with nil "running"
      (should-not (plist-get (claude-agent-info claude-agent-info-test--id now) :usage))
      (claude-agent-info-test--add-usage sub)
      (let ((usage (plist-get (claude-agent-info claude-agent-info-test--id now) :usage)))
        (should (equal '(2000 21000) (seq-take usage 2)))
        ;; the last minute holds the 500 of 10:01:40 only
        (should (< (abs (- (nth 2 usage) (/ 500 60.0))) 0.001)))
      (should (equal '(2000 21000)
                     (seq-take (plist-get (claude-task-detail-run-plist
                                           (claude-agent-info-json claude-agent-info-test--id))
                                          :usage)
                               2)))
      (with-temp-buffer
        (claude-task-detail-insert (list :run (claude-agent-info claude-agent-info-test--id now)) nil)
        (should (string-match-p "^Tokens +2.0k out · 21.0k in$" (buffer-string)))
        (should (string-match-p "^Rate +8.3 t/s$" (buffer-string)))))
    (claude-agent-info-test--with nil "done"
      (claude-agent-info-test--add-usage sub)
      (with-temp-buffer
        (claude-task-detail-insert (list :run (claude-agent-info claude-agent-info-test--id now)) nil)
        ;; 2000 tokens from 10:00:00 to 10:01:40
        (should (string-match-p "^Avg rate +20 t/s$" (buffer-string)))))))

(ert-deftest claude-agent-info-request-is-constrained ()
  (claude-agent-info-test--with nil "running"
    (let ((id claude-agent-info-test--id))
      (should (equal (cons "agent-stop" (format "{\"op\":\"stop\",\"agent\":\"%s\",\"from\":\"cockpit\"}" id))
                     (claude-agent-info-request "stop" id)))
      (should (equal (cons "agent-message" (format "{\"op\":\"message\",\"agent\":\"%s\",\"from\":\"cockpit\",\"text\":\"hi\\nthere\"}" id))
                     (claude-agent-info-request "message" id "hi\nthere")))
      (should-error (claude-agent-info-request "kill" id))
      (should-error (claude-agent-info-request "message" id "  "))
      (should-error (claude-agent-info-request "message" id (make-string 4001 ?x)))
      (should-error (claude-agent-info-request "stop" "../x"))
      (should-error (claude-agent-info-request "stop" "deadbeef00")))))

(ert-deftest claude-agent-info-render-shows-every-part-and-gates-actions ()
  (claude-agent-info-test--with nil "running"
    (let ((data (list :run (claude-agent-info claude-agent-info-test--id 1795900100))) stops)
      (with-temp-buffer
        (claude-task-detail-insert data (list :stop (lambda () (push 'stop stops)) :message #'ignore))
        (dolist (text '("Goal" "Build the rich agent detail." "claude-sonnet-5-5" "1m 40s" "Running"
                        "Bash: make check" "Line three." "ws1/homun" "abc1234 Detail: goal" "Stop" "Message"))
          (should (string-match-p (regexp-quote text) (buffer-string))))
        (should-not (string-match-p "Result" (buffer-string)))))
    (claude-agent-info-test--with t "done"
      (with-temp-buffer
        (claude-task-detail-insert
         (list :run (claude-agent-info claude-agent-info-test--id 1795999999)) nil)
        (should (string-match-p "Result" (buffer-string)))
        (should (string-match-p "detail landed" (buffer-string)))
        (should-not (string-match-p "Stop" (buffer-string)))))))

(ert-deftest claude-agent-info-desktop-stop-and-message-confirm-then-ask-the-manager ()
  (claude-agent-info-test--with nil "running"
    (let (told (confirm t) (claude-bus-dir (file-name-as-directory (make-temp-file "bus" t))) (claude-bus-transport nil))
      (cl-letf (((symbol-function 'claude-bus-send) (lambda (to alarm msg) (push (list to alarm msg) told)))
                ((symbol-function 'claude-confirm) (lambda (&rest _) confirm)))
        (with-temp-buffer
          (claude-task-detail-mode)
          (setq claude-task-detail--data
                (list :run (claude-agent-info claude-agent-info-test--id)))
          (claude-task-detail-stop)
          (claude-task-detail-message "hello")
          (should (equal '(manager manager) (mapcar #'car told)))
          (should (equal '("agent-message" "agent-stop") (mapcar #'cadr told)))
          (setq confirm nil told nil)
          (claude-task-detail-stop)
          (claude-task-detail-message "x")
          (should-not told)
          (setq claude-task-detail--data
                (list :run (list :agent claude-agent-info-test--id :status "done")))
          (should-error (claude-task-detail-stop) :type 'user-error))))))

(ert-deftest claude-agent-info-phone-fetches-and-asks-through-the-gateway ()
  (require 'claude-remote-home)
  (let ((claude-remote-home--view 'board) (claude-phone-view 'board) acts
        (claude-phone-seen-file nil) (claude-phone--seen nil) (claude-phone--seen-loaded t)
        (claude-remote-home-buffer "*homun-agent-test*")        (id claude-agent-info-test--id))
    (unwind-protect
        (cl-letf (((symbol-function 'claude-remote-act)
                   (lambda (kind args argv &optional cb &rest _) (push (list kind args argv cb) acts)))
                  ((symbol-function 'claude-remote-home) (lambda () (claude-remote-home-draw)))
                  ((symbol-function 'claude-phone-confirm) (lambda (_p yes &rest _) (funcall yes))))
          (get-buffer-create claude-remote-home-buffer)
          (claude-remote-home-task (list :title "agent" :kind "subagent" :state "running" :last "x" :agent id))
          (should (member (list "agent" "info" "id" id) (mapcar #'caddr acts)))
          (funcall (nth 3 (seq-find (lambda (a) (equal (caddr a) (list "agent" "info" "id" id))) acts))
                   (list :ok t :reply "{\"agent\":\"a2a9621589fa78630\",\"status\":\"running\",\"goal\":[\"Do it\"],\"tool\":\"Read: a\",\"pending\":true}"))
          (with-current-buffer claude-remote-home-buffer
            (should (string-match-p "Do it" (buffer-string)))
            (should (string-match-p "Stop" (buffer-string))))
          (setq acts nil)
          (claude-remote-home--agent-stop)
          (should (equal (list "agent" (list :op "stop" :agent id)) (list (car (car acts)) (cadr (car acts)))))
          ;; a failed read keeps the last run and says so in place
          (claude-remote-home--agent-fetch)
          (funcall (nth 3 (car acts)) (list :ok nil :error "offline"))
          (with-current-buffer claude-remote-home-buffer
            (should (string-match-p "Do it" (buffer-string)))
            (should (string-match-p "stale: offline" (buffer-string)))))
      (neomoon-sched-cancel 'remote-home-agent)
      (kill-buffer claude-remote-home-buffer))))

(provide 'claude-agent-info-test)
