;;; claude-board-heavy-test.el --- ERT: heavy jobs as nested board rows -*- lexical-binding: t -*-
;; bin/neom-ert tests/el/claude-board-heavy-test.el

(require 'ert)
(require 'claude-board-heavy)
(require 'neomoon-board-tree)
(require 'claude-tasks)

(defun claude-board-heavy-test--event (state &optional agent)
  (list :src "task" :seq 1
        :data (list :kind "heavy" :id "heavy-7-70" :state state :title "cargo: build" :started 100.0
                    :note "build · ws/repo · 300% cpu" :progress (list :done 3 :total 10)
                    :resume (list :agent (or agent "")))))

(ert-deftest claude-board-heavy-ingest-keeps-running-and-drops-ended ()
  (let ((claude-board-heavy--records (make-hash-table :test #'equal)))
    (cl-letf (((symbol-function 'claude-board-heavy--soon) #'ignore)
              ((symbol-function 'claude-board-heavy--running) #'identity))
      (claude-board-heavy-ingest (claude-board-heavy-test--event "running"))
      (should (= 1 (length (claude-board-heavy-rows))))
      (let ((row (car (claude-board-heavy-rows))))
        (should (eq 'cmd (plist-get row :kind)))
        (should (equal 3 (plist-get (plist-get row :cmd) :done))))
      (claude-board-heavy-ingest (claude-board-heavy-test--event "done"))
      (should-not (claude-board-heavy-rows)))))

(ert-deftest claude-board-heavy-build-task-is-the-row-and-the-phone-line ()
  (let ((claude-board-heavy--records (make-hash-table :test #'equal)))
    (cl-letf (((symbol-function 'claude-board-heavy--soon) #'ignore)
              ((symbol-function 'claude-board-heavy--running) #'identity)
              ((symbol-function 'claude-board-heavy-watch) #'ignore))
      (claude-board-heavy-ingest
       (list :src "task" :seq 1
             :data (list :kind "build" :id "build-p-1" :state "running" :title "cargo build (p)" :started 100.0
                         :owner "agent-a" :progress (list :done 12 :total 80 :current "serde" :eta_s 45))))
      (let ((row (car (claude-board-heavy-rows))))
        (should (equal "agent-a" (plist-get row :parent-agent)))
        (should (equal "build-p-1" (plist-get row :id))))
      (should (string-match-p "^cargo build (p) .*12/80 serde · 0:45"
                              (plist-get (claude-board-heavy-glance) :builds))))))

(ert-deftest claude-board-heavy-lost-end-event-drops-the-row ()
  "A job held as running whose record file says it ended leaves the board."
  (let* ((dir (make-temp-file "heavy" t))
         (neomoon-cmd-tasks-records-dir dir)
         (claude-board-heavy--records (make-hash-table :test #'equal))
         (write (lambda (id state)
                  (with-temp-file (expand-file-name (concat id ".json") dir)
                    (insert (format "{\"kind\":\"build\",\"id\":\"%s\",\"state\":\"%s\"}" id state))))))
    (unwind-protect
        (cl-letf (((symbol-function 'claude-board-heavy--soon) #'ignore))
          (funcall write "build-a-1" "running")
          (funcall write "build-b-2" "running")
          (dolist (id '("build-a-1" "build-b-2"))
            (claude-board-heavy-ingest (list :src "task" :data (list :kind "build" :id id :state "running"))))
          (funcall write "build-b-2" "failed")      ; its task.end never came
          (should (equal '("build-a-1") (mapcar (lambda (r) (plist-get r :id)) (claude-board-heavy-rows)))))
      (delete-directory dir t))))

(ert-deftest claude-board-heavy-build-without-total-moves-a-block-and-shows-eta ()
  (let* ((rec (lambda (done) (list :kind "build" :id "b" :state "running" :title "cargo test (p)"
                                   :progress (list :done done :current "serde" :eta_s 75))))
         (bar (lambda (done) (substring-no-properties
                              (neomoon-cmd-tasks-bar (neomoon-cmd-tasks-glance (funcall rec done)) 8)))))
    (should (equal "░███░░░░ 1" (funcall bar 1)))
    (should (equal "░░███░░░ 2" (funcall bar 2)))
    (should (string-match-p "serde.*eta 1:15"
                            (substring-no-properties
                             (neomoon-cmd-tasks-line (neomoon-cmd-tasks-glance (funcall rec 2))))))))

(ert-deftest claude-board-heavy-tree-nests-under-agent-or-main ()
  (let* ((main (list :kind 'main :id "m" :role 'manager :transcript "/p/s1.jsonl" :running t :desc "main"))
         (agent (list :kind 'subagent :id "agent-a" :transcript "/p/s1/subagents/agent-a.jsonl" :running t :desc "sub"))
         (loose (let ((claude-board-heavy--records (make-hash-table :test #'equal)))
                  (cl-letf (((symbol-function 'claude-board-heavy--soon) #'ignore)
                            ((symbol-function 'claude-board-heavy--running) #'identity))
                    (claude-board-heavy-ingest (claude-board-heavy-test--event "running"))
                    (claude-board-heavy-rows))))
         (mine (plist-put (copy-sequence (car loose)) :parent-agent "agent-a"))
         (rows (neomoon-board-tree-rows
                (neomoon-board-tree (list main agent mine (plist-put (copy-sequence (car loose)) :id "heavy-8-80")))
                '("agent-a"))))
    (should (equal '("main" "sub") (mapcar (lambda (r) (plist-get r :desc)) (seq-filter (lambda (r) (memq (plist-get r :kind) '(main subagent))) rows))))
    (let ((depths (mapcar (lambda (r) (cons (plist-get r :id) (plist-get r :depth)))
                          (seq-filter (lambda (r) (plist-get r :heavy)) rows))))
      (should (= 2 (cdr (assoc "heavy-7-70" depths))))
      (should (= 1 (cdr (assoc "heavy-8-80" depths)))))))

(ert-deftest claude-board-children-fold-per-agent ()
  (let* ((main (list :kind 'main :id "m" :role 'manager :transcript "/p/s1.jsonl" :running t :desc "main"))
         (a (list :kind 'subagent :id "a" :transcript "/p/s1/subagents/agent-a.jsonl" :running t :desc "A"))
         (b (list :kind 'subagent :id "b" :transcript "/p/s1/subagents/agent-b.jsonl" :running t :desc "B"))
         (kid (lambda (id parent kind) (list :kind kind :id id :parent-agent parent :running t :desc id :session "s1" :heavy (eq kind 'cmd))))
         (tasks (list main a b (funcall kid "a1" "a" 'shell) (funcall kid "a2" "a" 'monitor) (funcall kid "b1" "b" 'cmd)))
         (ids (lambda (unfolded)
                (mapcar (lambda (r) (plist-get r :id))
                        (neomoon-board-tree-rows (neomoon-board-tree tasks) unfolded)))))
    (should (equal '("m" "a" "b" ) (seq-remove #'null (seq-filter (lambda (i) (member i '("m" "a" "b"))) (funcall ids nil)))))
    (should-not (seq-intersection '("a1" "a2" "b1") (funcall ids nil)))
    (should (equal '("a1" "a2") (seq-intersection '("a1" "a2" "b1") (funcall ids '("a")))))
    (let ((row (seq-find (lambda (r) (equal "a" (plist-get r :id))) (neomoon-board-tree-rows (neomoon-board-tree tasks)))))
      (should (= 2 (plist-get row :children)))
      (should-not (plist-get row :unfolded)))))

(defun claude-board-heavy-test--line(obj) (concat (json-encode obj) "\n"))

(ert-deftest claude-board-agent-children-shells-and-monitors ()
  (let* ((dir (make-temp-file "kids" t))
         (file (expand-file-name "s1/subagents/agent-a.jsonl" dir))
         (claude-tasks--background (make-hash-table :test #'equal))
         (claude-tasks--background-recent (make-hash-table :test #'equal))
         (row (list :kind 'subagent :id "a" :running t :transcript file :desc "sub" :started 1)))
    (make-directory (file-name-directory file) t)
    (with-temp-file file
      (insert
       (claude-board-heavy-test--line
        '((type . "assistant") (timestamp . "2026-12-03T10:00:00Z")
          (message (content . [((type . "tool_use") (id . "t1") (name . "Bash")
                                (input (command . "sleep 100") (description . "Wait it out") (run_in_background . t)))]))))
       (claude-board-heavy-test--line
        '((type . "user") (timestamp . "2026-12-03T10:00:01Z")
          (message (content . [((type . "tool_result") (tool_use_id . "t1") (content . "started"))]))
          (toolUseResult (backgroundTaskId . "b1"))))
       (claude-board-heavy-test--line
        '((type . "assistant") (timestamp . "2026-12-03T10:00:02Z")
          (message (content . [((type . "tool_use") (id . "t2") (name . "Monitor")
                                (input (command . "tail -f log") (description . "Watch the log")))]))))
       (claude-board-heavy-test--line
        '((type . "user") (timestamp . "2026-12-03T10:00:03Z")
          (message (content . [((type . "tool_result") (tool_use_id . "t2")
                                (content . "Monitor started (task m1, expires in 15m)"))]))
          (toolUseResult (taskId . "m1"))))))
    (let ((kids (claude-tasks--agent-children (list row))))
      (should (equal '(shell monitor) (mapcar (lambda (k) (plist-get k :kind)) kids)))
      (should (equal '("Wait it out" "Watch the log") (mapcar (lambda (k) (plist-get k :desc)) kids)))
      (should (cl-every (lambda (k) (and (plist-get k :running) (equal "a" (plist-get k :parent-agent)))) kids))
      ;; nested under the agent, one level below it
      (let* ((main (list :kind 'main :id "m" :role 'manager :transcript (expand-file-name "s1.jsonl" dir) :running t :desc "main"))
             (sub (copy-sequence row))
             (rows (neomoon-board-tree-rows (neomoon-board-tree (append (list main sub) kids)) '("a"))))
        (should (equal '(2 2) (mapcar (lambda (r) (plist-get r :depth))
                                      (seq-filter (lambda (r) (memq (plist-get r :kind) '(shell monitor))) rows))))))
    ;; an agent that is not running has no child rows
    (should-not (claude-tasks--agent-children (list (plist-put (copy-sequence row) :running nil))))))

(provide 'claude-board-heavy-test)
;;; claude-board-heavy-test.el ends here
