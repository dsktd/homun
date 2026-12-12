;;; claude-transcript-tools-live-test.el --- ERT: tool blocks show only while running -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'claude-transcript-view)

(defconst claude-tools-live-tests--cases
  `(("running" (:name "Bash") running)
    ("done" (:name "Bash" :result ((content . "ok"))) done)
    ("failed" (:name "Bash" :result ((content . "no") (is_error . t))) failed)
    ("agent async" (:name "Agent" :result ((content . "Async agent launched x"))) running)
    ("agent finished" (:name "Agent" :result ((content . "Async agent launched x"))
                       :finish (:status "completed"))
     done))
  "Name, node data and its state.")

(ert-deftest claude-tools-live-state ()
  (pcase-dolist (`(,name ,data ,state) claude-tools-live-tests--cases)
    (should (equal (list name (claude-transcript-view-tool-state data)) (list name state)))))

(ert-deftest claude-tools-live-shown-by-setting ()
  (let ((want '((summary running t) (summary done t) (summary failed t)
                (running running t) (running done nil) (running failed row)
                (all running t) (all done t) (all failed t)
                (none running nil) (none done nil) (none failed nil))))
    (pcase-dolist (`(,setting ,state ,shown) want)
      (let ((neomoon-transcript-tools setting)
            (data (cadr (seq-find (lambda (c) (eq (nth 2 c) state)) claude-tools-live-tests--cases))))
        (should (equal (list setting state (claude-transcript-view-tool-shown data))
                       (list setting state shown)))))))

(ert-deftest claude-tools-live-finish-empties-only-its-region ()
  "A finished tool redraws its own node empty; the text around stays as drawn.
The entries share one message id: a call that a later message follows counts as interrupted."
  (with-temp-buffer
    (claude-transcript-mode)
    (setq claude-transcript--file "/nonexistent/s.jsonl")
    (let*((neomoon-transcript-tools 'running)
           (model (claude-transcript-model-create))
           (claude-transcript-view--model model)
           (claude-transcript-view--folds (make-hash-table :test #'equal))
           (entries
            (list '((type . "user") (uuid . "p") (message (role . "user") (content . "go")))
                  '((type . "assistant") (uuid . "a")
                    (message (id . "m1") (role . "assistant")
                             (content . [((type . "text") (text . "BEFORE"))
                                         ((type . "tool_use") (id . "t1") (name . "Bash")
                                          (input (command . "TOOLCMD")))])))
                  '((type . "assistant") (uuid . "b")
                    (message (id . "m1") (role . "assistant") (content . [((type . "text") (text . "AFTER"))])))))
           (prints 0))
      (claude-transcript-model-ingest model entries)
      (neomoon-view-draw (claude-transcript-view--list) #'claude-transcript-view--print)
      (should (string-search "TOOLCMD" (buffer-string)))
      (cl-letf* ((print (symbol-function 'claude-transcript-view--print))
                 ((symbol-function 'claude-transcript-view--print)
                  (lambda (d) (cl-incf prints) (funcall print d))))
        (pcase-let ((`(,_ . ,dirty)
                     (claude-transcript-model-ingest
                      model (list '((type . "user") (uuid . "r")
                                    (message (role . "user")
                                             (content . [((type . "tool_result") (tool_use_id . "t1")
                                                          (content . "ok"))])))))))
          (dolist (key dirty) (claude-transcript-view-redraw key))))
      (should (= prints 1))
      (should-not (string-search "TOOLCMD" (buffer-string)))
      (should (string-search "BEFORE" (buffer-string)))
      (should (string-search "AFTER" (buffer-string))))))

;;;; Runs of rows

(ert-deftest claude-tools-live-run-folds-when-the-reply-comes ()
  "Rows stay while the turn works; the reply folds them into one summary row, TAB opens it."
  (with-temp-buffer
    (claude-transcript-mode)
    (setq claude-transcript--file "/nonexistent/s.jsonl")
    (let* ((neomoon-transcript-tools 'summary)
           (model (claude-transcript-model-create))
           (claude-transcript-view--model model)
           (claude-transcript-view--folds (make-hash-table :test #'equal))
           (call (lambda (n name) (claude-tools-live-tests--asst
                                   (format "a%d" n) (format "m%d" n) 5
                                   `((type . "tool_use") (id . ,(format "t%d" n)) (name . ,name)
                                     (input (command . ,(format "CMD%d" n))))))))
      (claude-transcript-model-ingest
       model (list (claude-tools-live-tests--user "p" 9 "go") (funcall call 1 "Bash")
                   (funcall call 2 "Bash") (funcall call 3 "Read")))
      (claude-transcript-view--runs-refresh)
      (neomoon-view-draw (claude-transcript-view--list) #'claude-transcript-view--print)
      (should (string-search "CMD1" (buffer-string)))
      (should (string-search "CMD2" (buffer-string)))
      (pcase-let ((`(,_ . ,_) (claude-transcript-model-ingest
                               model (list (claude-tools-live-tests--asst
                                            "b" "m9" 1 '((type . "text") (text . "REPLY")))))))
        (dolist (key (claude-transcript-view--runs-refresh)) (claude-transcript-view-redraw key))
        (neomoon-view-draw (claude-transcript-view--list) #'claude-transcript-view--print))
      (should-not (string-search "CMD1" (buffer-string)))
      (should (string-search "3 commands: 2 Bash, 1 Read" (buffer-string)))
      (goto-char (point-min))
      (search-forward "3 commands")
      (claude-transcript-view-toggle)
      (should (string-search "CMD2" (buffer-string)))
      (should (string-search "▾ 3 commands" (buffer-string))))))

;;;; Interrupted calls

(defun claude-tools-live-tests--ts (ago)
  "An ISO timestamp AGO seconds back."
  (format-time-string "%Y-%m-%dT%H:%M:%S.000Z" (time-subtract nil ago) t))

(defun claude-tools-live-tests--asst (id msg ago &rest blocks)
  "An assistant entry ID of message MSG, AGO seconds old, with BLOCKS."
  `((type . "assistant") (uuid . ,id) (timestamp . ,(claude-tools-live-tests--ts ago))
    (message (id . ,msg) (role . "assistant") (content . ,(vconcat blocks)))))

(defun claude-tools-live-tests--call (id)
  `((type . "tool_use") (id . ,id) (name . "Bash") (input (command . "x"))))

(defun claude-tools-live-tests--user (id ago text)
  `((type . "user") (uuid . ,id) (timestamp . ,(claude-tools-live-tests--ts ago))
    (message (role . "user") (content . ,text))))

(defun claude-tools-live-tests--state (ago entries &optional live)
  "The state of call t1 after ENTRIES, the first one made AGO seconds back."
  (let ((model (claude-transcript-model-create))
        (claude-transcript-view-live-function (lambda () live)))
    (claude-transcript-model-ingest
     model (cons (claude-tools-live-tests--user "p" (+ ago 5) "go")
                 (cons (claude-tools-live-tests--asst "a" "m1" ago (claude-tools-live-tests--call "t1"))
                       entries)))
    (claude-transcript-view-tool-state
     (claude-transcript-node-data (claude-transcript-model-node model '(tool "t1"))))))

(ert-deftest claude-tools-live-recent-call-runs ()
  (should (eq (claude-tools-live-tests--state 60 nil) 'running)))

(ert-deftest claude-tools-live-old-call-interrupted ()
  (should (eq (claude-tools-live-tests--state 7200 nil) 'interrupted)))

(ert-deftest claude-tools-live-old-call-runs-while-live ()
  (should (eq (claude-tools-live-tests--state 7200 nil t) 'running)))

(ert-deftest claude-tools-live-later-text-interrupts ()
  (should (eq (claude-tools-live-tests--state
               60 (list (claude-tools-live-tests--asst
                         "b" "m2" 30 '((type . "text") (text . "more"))))
               t)
              'interrupted)))

(ert-deftest claude-tools-live-later-user-interrupts ()
  (should (eq (claude-tools-live-tests--state
               60 (list (claude-tools-live-tests--user "u" 30 "hello")))
              'interrupted)))

(ert-deftest claude-tools-live-sibling-keeps-running ()
  "A second call of the same message, and its result, leave the first running."
  (should (eq (claude-tools-live-tests--state
               60 (list (claude-tools-live-tests--asst "a2" "m1" 59 (claude-tools-live-tests--call "t2"))
                        '((type . "user") (uuid . "r2")
                          (message (role . "user")
                                   (content . [((type . "tool_result") (tool_use_id . "t2")
                                                (content . "ok"))])))))
              'running)))

(ert-deftest claude-tools-live-all-shows-closed-interrupted-row ()
  (let ((data (list :name "Bash" :time (- (float-time) 7200))))
    (let ((neomoon-transcript-tools 'running))
      (should-not (claude-transcript-view-tool-shown data)))
    (let ((neomoon-transcript-tools 'all))
      (should (eq (claude-transcript-view-tool-shown data) 'row)))))

(ert-deftest claude-tools-live-agent-async-interrupted-only-when-far-behind ()
  (let* ((result '((content . "Async agent launched x")))
         (old (- (float-time) 10000)))
    (should (eq (claude-transcript-view-tool-state
                 (list :name "Agent" :result result :time old :later t))
                'interrupted))
    (should (eq (claude-transcript-view-tool-state
                 (list :name "Agent" :result result :time old))
                'running))
    (should (eq (claude-transcript-view-tool-state
                 (list :name "Agent" :result result :time (- (float-time) 600) :later t))
                'running))))

;;; claude-transcript-tools-live-test.el ends here
