;;; neomoon-events-test.el --- ERT for the Elisp event emitter and the compose/outbox events -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -l tests/el/neomoon-events-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'json)
(require 'claude-compose)
(require 'neomoon-events)

(defmacro neomoon-events-test--fake (&rest body)
  "Run BODY with a fake homund that appends its argv and stdin to LOG, and a temp fail log."
  (declare (indent 0))
  `(let* ((dir (make-temp-file "hev" t))
          (log (expand-file-name "log" dir))
          (script (expand-file-name "homund" dir))
          (neomoon-events-program script)
          (neomoon-events--logged nil)
          (neomoon-events-log-file (expand-file-name "failed.log" dir))
          (process-environment (cons (concat "HEV_LOG=" log) process-environment)))
     (with-temp-file script
       (insert "#!/bin/sh\n[ -z \"$HEV_FAIL\" ] || exit 1\nprintf '%s\\t%s\\n' \"$*\" \"$(cat)\" >>\"$HEV_LOG\"\n"))
     (set-file-modes script #o755)
     (unwind-protect (progn ,@body) (delete-directory dir t))))

(defun neomoon-events-test--wait (log n)
  "The events in LOG once N lines are there (or after 5 s), as parsed JSON objects."
  (let ((end (+ (float-time) 5)))
    (while (and (< (float-time) end)
                (< (length (and (file-exists-p log)
                                (split-string (with-temp-buffer (insert-file-contents log) (buffer-string))
                                              "\n" t)))
                   n))
      (accept-process-output nil 0.05)))
  (when (file-exists-p log)
    (mapcar (lambda (l) (json-parse-string (cadr (split-string l "\t")) :object-type 'plist))
            (split-string (with-temp-buffer (insert-file-contents log) (buffer-string)) "\n" t))))

(ert-deftest neomoon-events-emit-sends-the-event-on-stdin ()
  (neomoon-events-test--fake
    (neomoon-events-emit "compose" "msg.queued" "m1" '(:text-hash "abc"))
    (let ((e (car (neomoon-events-test--wait log 1))))
      (should (equal (plist-get e :kind) "msg.queued"))
      (should (equal (plist-get e :key) "m1"))
      (should (equal (plist-get (plist-get e :data) :text-hash) "abc")))))

(ert-deftest neomoon-events-emit-never-blocks ()
  "A slow homund does not hold the caller: the helper is a process, not call-process."
  (neomoon-events-test--fake
    (with-temp-file neomoon-events-program (insert "#!/bin/sh\nsleep 3\n"))
    (let ((start (float-time)))
      (should (null (neomoon-events-emit "compose" "msg.queued" "m1")))
      (should (< (- (float-time) start) 1.0)))))

(ert-deftest neomoon-events-emit-failure-is-logged-once-and-silent ()
  (neomoon-events-test--fake
    (let ((process-environment (cons "HEV_FAIL=1" process-environment)))
      (neomoon-events-emit "compose" "msg.queued" "m1")
      (neomoon-events-emit "compose" "msg.queued" "m2")
      (let ((end (+ (float-time) 3)))
        (while (and (< (float-time) end) (not (file-exists-p neomoon-events-log-file)))
          (accept-process-output nil 0.05)))
      (accept-process-output nil 0.3)
      (should (file-exists-p neomoon-events-log-file)))))

(ert-deftest neomoon-events-emit-no-program-does-not-signal ()
  (neomoon-events-test--fake
    (let ((neomoon-events-program "/nonexistent/homund"))
      (should (null (neomoon-events-emit "compose" "msg.queued" "m1")))
      (should (file-exists-p neomoon-events-log-file)))))

(ert-deftest neomoon-events-compose-lifecycle ()
  "Queued, sent, delivered and seen of one message, keyed by its id."
  (neomoon-events-test--fake
    (let ((claude-compose--outbox nil) (claude-compose-spin-min 0) (claude-compose-tick-keep 100))
      (cl-letf (((symbol-function 'claude-compose--changed) #'ignore))
        (let ((m (claude-compose--add "m1" "hello" 'pending)))
          (plist-put m :bus 'manager)
          (cl-letf (((symbol-function 'claude-bus-user-where) (lambda (&rest _) 'claimed)))
            (claude-compose--bus-sync))
          (should (eq (plist-get m :state) 'sent))
          (should (claude-compose-seen "hello")))))
    (let ((kinds (mapcar (lambda (e) (list (plist-get e :kind) (plist-get e :key)))
                         (neomoon-events-test--wait log 4))))
      (should (equal (sort (copy-sequence kinds) (lambda (a b) (string< (car a) (car b))))
                     '(("msg.delivered" "m1") ("msg.queued" "m1") ("msg.seen" "m1")
                       ("msg.sent" "m1")))))))

(ert-deftest neomoon-events-compose-failure-changes-nothing ()
  (neomoon-events-test--fake
    (let ((claude-compose--outbox nil) (neomoon-events-program "/nonexistent/homund"))
      (cl-letf (((symbol-function 'claude-compose--changed) #'ignore))
        (let ((m (claude-compose--add "m1" "hello" 'pending)))
          (claude-outbox-move m 'sent)
          (should (eq (plist-get m :state) 'sent))
          (should (claude-compose-seen "hello")))))))

;;; Pending overlay keyed by command id

(defmacro neomoon-events-test--pending (&rest body)
  (declare (indent 0))
  `(let ((neomoon-events--pending (make-hash-table :test 'equal))
         (neomoon-events-pending-changed-hook nil)
         (emitted nil))
     (cl-letf (((symbol-function 'neomoon-events-emit) (lambda (&rest args) (push args emitted) nil)))
       ,@body)))

(ert-deftest neomoon-events-command-emits-with-its-id-and-is-pending ()
  (neomoon-events-test--pending
    (let ((id (neomoon-events-command "board" "agent.stop" "a1" '(:why "x"))))
      (should (stringp id))
      (should (equal (plist-get (car (last (car emitted))) :cmd_id) id))
      (should (eq (plist-get (neomoon-events-pending-get id) :state) 'pending)))))

(ert-deftest neomoon-events-ingest-drops-the-entry-carrying-its-id ()
  (neomoon-events-test--pending
    (let ((id (neomoon-events-command "board" "setting.set" "k" '(:v 1)))
          (runs 0))
      (add-hook 'neomoon-events-pending-changed-hook (lambda () (cl-incf runs)))
      (should-not (neomoon-events-ingest '(:seq 1 :kind "other" :data (:cmd_id "nope"))))
      (should (neomoon-events-pending-get id))
      (should (neomoon-events-ingest (list :seq 2 :kind "setting.set" :data (list :cmd_id id))))
      (should-not (neomoon-events-pending-get id))
      (should (= runs 1)))))

(ert-deftest neomoon-events-overlay-is-confirmed-plus-pending ()
  (neomoon-events-test--pending
    (neomoon-events-command "board" "setting.set" "k" '(:v 2))
    (should (equal (neomoon-events-overlay "k" 1 (lambda (_s e) (plist-get (plist-get e :data) :v))) 2))
    (should (equal (neomoon-events-overlay "other" 1 (lambda (_s e) (plist-get (plist-get e :data) :v))) 1))))

(ert-deftest neomoon-events-approval-is-never-optimistic ()
  (neomoon-events-test--pending
    (let ((id (neomoon-events-command "approve" "approve.answer" "r1" '(:allow t) :approval t)))
      (should (equal (neomoon-events-overlay "r1" 'asking (lambda (_s _e) 'allowed)) 'asking))
      (should (equal (neomoon-events-pending-label "r1") "requested"))
      (neomoon-events-ingest (list :kind "approve.answer" :data (list :cmd_id id)))
      (should-not (neomoon-events-pending-label "r1")))))

(ert-deftest neomoon-events-timeout-shows-failure-and-retry-reemits ()
  (neomoon-events-test--pending
    (let ((id (neomoon-events-command "board" "agent.stop" "a1" nil :timeout 5)))
      (neomoon-events-sweep (+ (float-time) 1))
      (should (eq (plist-get (neomoon-events-pending-get id) :state) 'pending))
      (neomoon-events-sweep (+ (float-time) 10))
      (should (eq (plist-get (neomoon-events-pending-get id) :state) 'failed))
      (should (string-match-p "timed out" (neomoon-events-pending-label "a1")))
      ;; a failed entry no longer changes the view
      (should (equal (neomoon-events-overlay "a1" 0 (lambda (_s _e) 9)) 0))
      (let ((new (neomoon-events-retry id)))
        (should-not (equal new id))
        (should-not (neomoon-events-pending-get id))
        (should (eq (plist-get (neomoon-events-pending-get new) :state) 'pending))))))

(ert-deftest neomoon-events-rejection-event-fails-the-entry ()
  (neomoon-events-test--pending
    (let ((id (neomoon-events-command "board" "agent.stop" "a1")))
      (neomoon-events-ingest (list :kind "cmd.rejected" :key id :data (list :why "refused")))
      (should (eq (plist-get (neomoon-events-pending-get id) :state) 'failed))
      (should (string-match-p "refused" (neomoon-events-pending-label "a1"))))))

(ert-deftest neomoon-events-test-read-done-reports-bad-line ()
  (let (seen (buf (generate-new-buffer " *ev-test*")))
    (with-current-buffer buf (insert "{not json\n"))
    (cl-letf (((symbol-function 'claude-errwatch-record) (lambda (_k label _e &rest _) (push label seen))))
      (neomoon-events--read-done buf))
    (should (member "events-parse" seen))))

(ert-deftest neomoon-events-test-failed-read-is-not-parsed ()
  (let* ((prog (make-temp-file "events-prog" nil nil "#!/bin/sh\necho 'events: down' >&2\nexit 1\n"))
         (neomoon-events-program prog)
         (neomoon-events--subscribers (list (cons 'test #'ignore)))
         (neomoon-events--seq 0)
         (neomoon-events--reading nil)
         seen)
    (set-file-modes prog #o755)
    (unwind-protect
        (cl-letf (((symbol-function 'neomoon-events--tail-seq) (lambda () 5))
                  ((symbol-function 'claude-errwatch-record) (lambda (_k label _e &rest _) (push label seen))))
          (neomoon-events-wake)
          (let ((deadline (+ (float-time) 10)))
            (while (and neomoon-events--reading (< (float-time) deadline))
              (accept-process-output nil 0.1)))
          (should-not neomoon-events--reading)
          (should-not seen))
      (delete-file prog))))

(provide 'neomoon-events-test)
;;; neomoon-events-test.el ends here
