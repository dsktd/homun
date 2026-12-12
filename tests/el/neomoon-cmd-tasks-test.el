;;; neomoon-cmd-tasks-test.el --- ERT for the running `neom cmd' tasks -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -L container/emacs/widgetry -l tests/el/neomoon-cmd-tasks-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'neomoon-cmd-tasks)
(require 'neomoon-app-cmd-tasks)
(require 'neomoon-board-tree)
(require 'claude-phone)

(defconst neomoon-cmd-tasks-test--now 1000000.0)

(defun neomoon-cmd-tasks-test--records ()
  "Fixture records: running, done just now, cancelled long ago, failed and faded, an agent."
  (let ((now neomoon-cmd-tasks-test--now))
    (list
     `(:v 1 :id "cmd-moon-1" :kind "cmd" :title "moon flash" :state "running" :where "manager"
          :note "waiting for the bootloader" :progress (:done 1 :total 3 :current "flash")
          :started ,(- now 30) :updated ,(- now 1) :epoch "e" :seq 10)
     `(:v 1 :id "cmd-dots-2" :kind "cmd" :title "dots push" :state "done" :where "host1"
          :result (:message "pushed") :started ,(- now 100) :updated ,(- now 10) :ended ,(- now 10)
          :epoch "e" :seq 11)
     `(:v 1 :id "cmd-old-3" :kind "cmd" :title "old" :state "failed" :where "manager"
          :result (:exit 130 :cancelled t) :started ,(- now 5000) :updated ,(- now 4000)
          :ended ,(- now 4000) :epoch "e" :seq 3)
     `(:v 1 :id "cmd-build-4" :kind "cmd" :title "build" :state "failed" :where "manager"
          :result (:message "nix build failed" :step "build") :started ,(- now 300)
          :updated ,(- now 120) :ended ,(- now 120) :epoch "e" :seq 12)
     `(:v 1 :id "agent-x" :kind "agent" :title "an agent" :state "running" :where "manager"
          :started ,(- now 10) :updated ,(- now 1) :epoch "e"))))

(defmacro neomoon-cmd-tasks-test--with-dir (&rest body)
  "Run BODY with the fixture records in a temp records dir, loaded."
  (declare (indent 0))
  `(let* ((dir (make-temp-file "cmd-records" t))
          (neomoon-cmd-tasks-records-dir dir)
          (neomoon-cmd-tasks--records (make-hash-table :test #'equal))
          (neomoon-cmd-tasks--live nil) (neomoon-cmd-tasks--stamp nil)
          (neomoon-cmd-tasks-linger 600) (neomoon-cmd-tasks-fade 60))
     (unwind-protect
         (progn
           (dolist (r (neomoon-cmd-tasks-test--records))
             (write-region (json-serialize r) nil (expand-file-name (concat (plist-get r :id) ".json") dir)
                           nil 'quiet))
           ,@body)
       (delete-directory dir t))))

(ert-deftest neomoon-cmd-tasks-test-shown ()
  "Only cmd records, running or ended within the linger, oldest first."
  (neomoon-cmd-tasks-test--with-dir
    (should (equal (mapcar (lambda (r) (plist-get r :id)) (neomoon-cmd-tasks neomoon-cmd-tasks-test--now))
                   '("cmd-build-4" "cmd-dots-2" "cmd-moon-1")))))

(ert-deftest neomoon-cmd-tasks-test-glance ()
  "The glance form: state, step, progress, result, fade and container."
  (neomoon-cmd-tasks-test--with-dir
    (neomoon-cmd-tasks--load)
    (let* ((now neomoon-cmd-tasks-test--now)
           (run (neomoon-cmd-tasks-glance (gethash "cmd-moon-1" neomoon-cmd-tasks--records) now))
           (done (neomoon-cmd-tasks-glance (gethash "cmd-dots-2" neomoon-cmd-tasks--records) now))
           (failed (neomoon-cmd-tasks-glance (gethash "cmd-build-4" neomoon-cmd-tasks--records) now))
           (old (neomoon-cmd-tasks-glance (gethash "cmd-old-3" neomoon-cmd-tasks--records) now)))
      (should (equal (plist-get run :state) "running"))
      (should (equal (plist-get run :where) "claude-manager"))
      (should (equal (neomoon-cmd-tasks-step run) "flash"))
      (should (equal (substring-no-properties (neomoon-cmd-tasks-bar run 6)) "██░░░░ 1/3"))
      (should (equal (substring-no-properties (neomoon-cmd-tasks-line run))
                     "moon flash · flash · waiting for the bootloader"))
      (should (equal (plist-get done :where) "host1"))
      (should (eq (plist-get done :faded) :false))
      (should (equal (neomoon-cmd-tasks-step done) "done: pushed"))
      (should (eq (plist-get failed :faded) t))
      (should (equal (neomoon-cmd-tasks-step failed) "failed: nix build failed"))
      (should (equal (plist-get old :state) "cancelled"))
      (should (equal (neomoon-cmd-tasks-bar done 6) "")))))

(ert-deftest neomoon-cmd-tasks-test-ingest ()
  "A task.update event replaces the record; an older seq and other kinds change nothing."
  (neomoon-cmd-tasks-test--with-dir
    (neomoon-cmd-tasks--load)
    (progn
      (neomoon-cmd-tasks-ingest
       '(:seq 20 :src "task" :kind "task.update" :key "cmd-moon-1"
              :data (:id "cmd-moon-1" :kind "cmd" :title "moon flash" :state "running"
                         :progress (:done 2 :total 3 :current "restart"))))
      (should (equal (plist-get (plist-get (gethash "cmd-moon-1" neomoon-cmd-tasks--records) :progress) :current)
                     "restart"))
      (neomoon-cmd-tasks-ingest
       '(:seq 5 :src "task" :kind "task.update" :key "cmd-moon-1"
              :data (:id "cmd-moon-1" :kind "cmd" :title "stale" :state "running")))
      (should (equal (plist-get (gethash "cmd-moon-1" neomoon-cmd-tasks--records) :title) "moon flash"))
      (neomoon-cmd-tasks-ingest '(:seq 30 :src "task" :kind "task.start" :key "agent-y"
                                      :data (:id "agent-y" :kind "agent" :state "running")))
      (should-not (gethash "agent-y" neomoon-cmd-tasks--records)))))

(ert-deftest neomoon-cmd-tasks-test-expired-leave-the-table ()
  "A record past the linger is dropped from the table, also when it is ingested late."
  (neomoon-cmd-tasks-test--with-dir
    (neomoon-cmd-tasks--load)
    (should (gethash "cmd-old-3" neomoon-cmd-tasks--records))
    (neomoon-cmd-tasks neomoon-cmd-tasks-test--now)
    (should-not (gethash "cmd-old-3" neomoon-cmd-tasks--records))
    (should (gethash "cmd-dots-2" neomoon-cmd-tasks--records))
    (neomoon-cmd-tasks (+ neomoon-cmd-tasks-test--now 1000))
    (should-not (gethash "cmd-dots-2" neomoon-cmd-tasks--records))
    (progn
      (neomoon-cmd-tasks-ingest
       `(:seq 40 :src "task" :kind "task.end" :key "cmd-gone"
              :data (:id "cmd-gone" :kind "cmd" :state "done" :ended ,(- (float-time) 5000))))
      (should-not (gethash "cmd-gone" neomoon-cmd-tasks--records)))))

(ert-deftest neomoon-cmd-tasks-test-unchanged-dir-is-not-reread ()
  "Without the event log an unchanged directory is not read again; a changed file is."
  (neomoon-cmd-tasks-test--with-dir
    (let ((reads 0)
          (read (symbol-function 'neomoon-cmd-tasks--read-dir)))
      (cl-letf (((symbol-function 'neomoon-cmd-tasks--read-dir)
                 (lambda () (setq reads (1+ reads)) (funcall read))))
        (neomoon-cmd-tasks neomoon-cmd-tasks-test--now)
        (neomoon-cmd-tasks neomoon-cmd-tasks-test--now)
        (should (= reads 1))
        (let ((file (expand-file-name "cmd-moon-1.json" neomoon-cmd-tasks-records-dir)))
          (write-region (json-serialize '(:v 1 :id "cmd-moon-1" :kind "cmd" :title "changed" :state "running"))
                        nil file nil 'quiet)
          (set-file-times file (time-add (current-time) 5)))
        (should (equal (plist-get (seq-find (lambda (r) (equal (plist-get r :id) "cmd-moon-1"))
                                            (neomoon-cmd-tasks neomoon-cmd-tasks-test--now))
                                  :title)
                       "changed"))
        (should (= reads 2))))))

(ert-deftest neomoon-cmd-tasks-test-next-moment ()
  "The one timer waits for the next fade or expiry of an ended task."
  (neomoon-cmd-tasks-test--with-dir
    (neomoon-cmd-tasks--load)
    (setq neomoon-cmd-tasks--live t)
    ;; dots ended 10 s ago: it fades in 50 s
    (should (= (neomoon-cmd-tasks--next-moment neomoon-cmd-tasks-test--now) 50))))

(ert-deftest neomoon-cmd-tasks-test-board-tree ()
  "A cmd row goes under the container that ran it, after its sessions, unfolded."
  (let* ((main '(:kind main :role manager :transcript "/p/s1.jsonl" :running t :started 1))
         (cmd '(:kind cmd :id "cmd-a" :desc "a" :container "claude-manager" :running nil :started 2))
         (host '(:kind cmd :id "cmd-b" :desc "b" :container "host1" :running t :started 3))
         (rows (neomoon-board-tree-rows (neomoon-board-tree (list main cmd host)))))
    (should (equal (mapcar (lambda (r) (or (plist-get r :id) (plist-get r :desc) (plist-get r :kind))) rows)
                   '("claude-manager" main "cmd-a" "host1" "cmd-b")))
    (should (equal (plist-get (nth 2 rows) :depth) 1))))

(ert-deftest neomoon-cmd-tasks-test-phone ()
  "The phone's Work tab lists COMMANDS; the cmd view shows the detail."
  (neomoon-cmd-tasks-test--with-dir
    (let* ((now neomoon-cmd-tasks-test--now)
           (claude-phone-glance
            (list :cmds (vconcat (mapcar (lambda (r) (neomoon-cmd-tasks-glance r now))
                                         (neomoon-cmd-tasks now)))))
           (claude-phone-cmd "cmd-build-4"))
      (with-temp-buffer
        (neomoon-cmd-tasks-phone-section claude-phone-glance)
        (should (string-match-p "COMMANDS" (buffer-string)))
        (should (string-match-p "1 running" (buffer-string)))
        (should (string-match-p "flash  ███░░░░░░░ 1/3" (buffer-string)))
        (should (string-match-p "waiting for the bootloader" (buffer-string)))
        (should (string-match-p "done: pushed" (buffer-string))))
      (with-temp-buffer
        (neomoon-cmd-tasks-phone-view 'cmd claude-phone-glance)
        (should (string-match-p "result  nix build failed" (buffer-string)))
        (should (string-match-p "in step build" (buffer-string)))))))

(provide 'neomoon-cmd-tasks-test)
;;; neomoon-cmd-tasks-test.el ends here
