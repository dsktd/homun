;;; claude-links-test.el --- ERT for agents tied to tasks -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -l tests/el/claude-links-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'neomoon-test-helper)
(require 'claude-links)

(defconst claude-links-test--stream
  (list
   "{\"type\":\"system\",\"subtype\":\"task_started\",\"task_id\":\"a1\",\"description\":\"Count lines\",\"task_type\":\"local_agent\",\"prompt\":\"Count.\\ntask: fix-the-fold\\nBe brief.\"}"
   "{\"type\":\"system\",\"subtype\":\"task_started\",\"task_id\":\"b1\",\"description\":\"sleep\",\"task_type\":\"local_bash\"}"
   "{\"type\":\"system\",\"subtype\":\"task_started\",\"task_id\":\"a2\",\"description\":\"Old one\",\"task_type\":\"local_agent\",\"prompt\":\"x\"}"
   "{\"type\":\"system\",\"subtype\":\"task_notification\",\"task_id\":\"a2\",\"status\":\"completed\",\"summary\":\"Did it.\"}")
  "A headless stream: an agent with a task id, a shell, and an agent that ended.")

(defmacro claude-links-test--with (&rest body)
  "Run BODY with `dir' a directory holding a stream, a todos file and an empty store."
  (declare (indent 0))
  `(neomoon-test-with-temp-dir (dir "claude-links")
   (let* ((stream (expand-file-name "stream.jsonl" dir))
          (claude-links-file (expand-file-name "links.jsonl" dir))
          (claude-links--rows nil)
          (claude-links--synced nil)
          (claude-links--paths nil)
          (claude-links--streams (make-hash-table :test #'equal))
          (claude-todos-dir (file-name-as-directory dir))
          (claude-main-session-file (expand-file-name "no-pin" dir))
          (process-environment (cons (concat "TASK_LINKS=" claude-links-file) process-environment))
          (claude-links-command
           (list "python3" (expand-file-name "../../container/claude-task-links"
                                             (file-name-directory (symbol-file 'claude-links-test--stream)))
                 "apply")))
     (with-temp-file stream
       (insert (string-join claude-links-test--stream "\n") "\n"))
     ,@body)))

(defun claude-links-test--sync (agents)
  "Send the events of AGENTS to the writer and wait for it."
  (cl-letf (((symbol-function 'claude-links--agents) (lambda () agents)))
    (claude-links-sync)
    (with-timeout (30 (ert-fail "the links writer did not end"))
      (while (process-live-p claude-links--process) (accept-process-output nil 0.05)))))

(ert-deftest claude-links-task-id-of-a-brief ()
  (should (equal (claude-tasks--task-id "Do it.\nTask: t-42 \nmore") "t-42"))
  (should-not (claude-tasks--task-id "the task: is in the middle of a line")))

(ert-deftest claude-links-stream-names-agents-only ()
  (claude-links-test--with
    (let ((agents (sort (claude-links--stream-agents stream)
                        (lambda (a b) (string< (plist-get a :id) (plist-get b :id))))))
      (should (equal (mapcar (lambda (a) (plist-get a :id)) agents) '("a1" "a2")))
      (should (equal (plist-get (car agents) :task) "fix-the-fold"))
      (should (eq (plist-get (cadr agents) :status) 'done))
      ;; Nothing is read twice
      (should (= (length (claude-links--stream-agents stream)) 2)))))

(ert-deftest claude-links-start-then-end-reach-store-and-todos ()
  (claude-links-test--with
    (let ((todos (claude-todos-file)))
      (with-temp-file todos (insert "* Mine\n** TODO Fix the fold\n"))
      ;; Only the running agent starts: the one that ended before was never stored
      (claude-links-test--sync (claude-links--stream-agents stream))
      (should (equal (alist-get 'status (claude-links-row "a1")) "running"))
      (should-not (claude-links-row "a2"))
      (should (string-match-p "\\*\\* STRT Fix the fold\n:PROPERTIES:\n:AGENT: \\[\\[homun-agent:a1]]"
                              (with-temp-buffer (insert-file-contents todos) (buffer-string))))
      ;; The same agents again change nothing; its end closes the row and the heading
      (should-not (claude-links-events (claude-links--stream-agents stream)))
      (claude-links-test--sync '((:id "a1" :status failed :summary "It broke.")))
      (should (equal (alist-get 'status (claude-links-row "a1")) "failed"))
      (should (string-match-p "\\*\\* FAILED Fix the fold\n\\(?:.*\n\\)*- failed, agent a1: It broke\\."
                              (with-temp-buffer (insert-file-contents todos) (buffer-string)))))))

;; An agent's row is running only while its session is the live one of its project:
;; once a newer session's transcript is there (the session ended or was rotated), the
;; next comparison closes the row as lost, though the stream never said the agent ended
(ert-deftest claude-links-row-of-an-ended-session-is-lost ()
  (claude-links-test--with
    (let* ((project (expand-file-name "projects/p/" dir))
           (process-environment (cons (concat "HOMUN_PROJECTS=" (expand-file-name "projects" dir))
                                      process-environment))
           (claude-agent-projects (expand-file-name "projects" dir))
           (agents '((:id "a1" :status running :desc "Count lines" :session "s-old")
                     (:id "a3" :status running :desc "No session named"))))
      (make-directory project t)
      (write-region "{}\n" nil (expand-file-name "s-old.jsonl" project) nil 'silent)
      (with-temp-file (claude-todos-file) (insert "* Mine\n"))
      (claude-links-test--sync agents)
      (should (equal (alist-get 'status (claude-links-row "a1")) "running"))
      ;; Still its session: another look closes nothing
      (claude-links-test--sync agents)
      (should (equal (alist-get 'status (claude-links-row "a1")) "running"))
      (should-not (alist-get 'end (claude-links-row "a1")))
      ;; A new session of that project took over
      (set-file-times (expand-file-name "s-old.jsonl" project) (time-subtract nil 100))
      (write-region "{}\n" nil (expand-file-name "s-new.jsonl" project) nil 'silent)
      (claude-links-test--sync agents)
      (should (equal (alist-get 'status (claude-links-row "a1")) "lost"))
      (should (alist-get 'end (claude-links-row "a1")))
      ;; A row that names no session is not known lost
      (should (equal (alist-get 'status (claude-links-row "a3")) "running"))
      ;; and the lost agent, still "running" in the stream, is not started again
      (should-not (claude-links-events agents)))))

(ert-deftest claude-links-start-needs-its-writer ()
  "Without the writer's program (the phone has no python3) no timer runs."
  (let ((claude-links-command '("no-such-program-xyz" "apply")))
    (claude-links-start)
    (should-not (neomoon-sched-next-time 'claude-links)))
  (let ((claude-links-command '("sh" "apply")))
    (unwind-protect (progn (claude-links-start) (should (neomoon-sched-next-time 'claude-links)))
      (neomoon-sched-cancel 'claude-links))))

;; An idle tick reads nothing: while the pin, store, sessions and streams are unchanged
;; the agents are not compared again; a stream that grew is
(ert-deftest claude-links-sync-skips-unchanged-inputs ()
  (claude-links-test--with
    (let ((claude-links-stream-globs (list stream))
          (claude-tasks-sessions-dir (file-name-as-directory dir))
          (claude-agent-projects dir)
          (claude-links--process nil) (compared 0))
      (cl-letf (((symbol-function 'claude-links--agents) (lambda () (cl-incf compared) nil)))
        (claude-links-sync)
        (claude-links-sync)
        (should (= compared 1))
        (with-temp-file stream (insert (string-join claude-links-test--stream "\n") "\n\n"))
        (claude-links-sync)
        (should (= compared 2))))))

;;; claude-links-test.el ends here
