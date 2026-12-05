;;; neomoon-wisp-chat-test.el --- ERT for the wisp chat -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -L container/emacs/apps -l tests/el/neomoon-wisp-chat-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'cl-lib)
(require 'neomoon-wisp-chat)

(defmacro neomoon-wisp-chat-test--with (events &rest body)
  "Run BODY with the transport replaced: it feeds EVENTS (SSE objects) and ends; `sent' holds what it got."
  (declare (indent 1))
  `(let ((neomoon-wisp-chat--calls nil) (neomoon-wisp-chat--history nil) (neomoon-wisp-chat--cost 0.0)
         (neomoon-wisp-chat-personas '(("manager" :name "the manager"))) (neomoon-wisp-chat-backend 'api)
         (sent nil))
     (cl-letf (((symbol-function 'neomoon-wisp-chat--stream)
                (lambda (system messages on-event on-done)
                  (setq sent (list system messages))
                  (dolist (e ,events) (funcall on-event e))
                  (funcall on-done nil)))
               ((symbol-function 'neomoon-wisp-chat--board) (lambda () "- agent x (running)"))
               ((symbol-function 'neomoon-wisp-chat--budget) (lambda () "Plan usage: 10%.")))
       ,@body)))

(defun neomoon-wisp-chat-test--events (text)
  `(((type . "message_start") (message . ((usage . ((input_tokens . 1000))))))
    ((type . "content_block_delta") (delta . ((text . ,text))))
    ((type . "message_delta") (usage . ((output_tokens . 100))))))

(ert-deftest neomoon-wisp-chat-sse-parses-split-chunks ()
  (let ((state (list "")) got)
    (neomoon-wisp-chat--sse state "event: x\ndata: {\"type\":\"a\"}\n\ndata: {\"ty" (lambda (o) (push o got)))
    (should (equal (length got) 1))
    (neomoon-wisp-chat--sse state "pe\":\"b\"}\n" (lambda (o) (push o got)))
    (should (equal (mapcar (lambda (o) (alist-get 'type o)) got) '("b" "a")))))

(ert-deftest neomoon-wisp-chat-system-has-state-and-rules ()
  (neomoon-wisp-chat-test--with nil
    (let ((s (neomoon-wisp-chat-system "manager")))
      (should (string-match-p "agent x (running)" s))
      (should (string-match-p "Plan usage" s))
      (should (string-match-p "\\[\\[WORK\\]\\]" s)))))

(ert-deftest neomoon-wisp-chat-ask-answers-keeps-history-and-costs ()
  (neomoon-wisp-chat-test--with (neomoon-wisp-chat-test--events "Hello there.")
    (let (res)
      (neomoon-wisp-chat-ask "manager" "hi" #'ignore (lambda (a p c) (setq res (list a p c))))
      (should (equal (car res) "Hello there."))
      (should-not (cadr res))
      (should (> (nth 2 res) 0.0))
      (should (= neomoon-wisp-chat--cost (nth 2 res)))
      (should (equal (alist-get "manager" neomoon-wisp-chat--history nil nil #'equal)
                     '(("user" . "hi") ("assistant" . "Hello there.")))))))

(ert-deftest neomoon-wisp-chat-rate-limited ()
  (neomoon-wisp-chat-test--with (neomoon-wisp-chat-test--events "ok")
    (let (res (calls 0))
      (neomoon-wisp-chat-ask "manager" "a" #'ignore #'ignore)
      (cl-letf (((symbol-function 'neomoon-wisp-chat--stream) (lambda (&rest _) (cl-incf calls))))
        (neomoon-wisp-chat-ask "manager" "b" #'ignore (lambda (_a p _c) (setq res p))))
      (should (= calls 0))
      (should (string-match-p "Slow down" res)))))

(ert-deftest neomoon-wisp-chat-work-marker-and-forward ()
  (should (neomoon-wisp-chat-work-p "I'll pass it on.\n[[WORK]]"))
  (should-not (neomoon-wisp-chat-work-p "Just chatting."))
  (should (equal (neomoon-wisp-chat-clean "Sure.\n[[WORK]]") "Sure."))
  (let (queued)
    (cl-letf (((symbol-function 'claude-compose--wire) (lambda (text _) (concat "W:" text)))
              ((symbol-function 'claude-compose--enqueue) (lambda (text) (setq queued text)))
              ((symbol-function 'require) (lambda (&rest _) t)))
      (neomoon-wisp-chat-forward "fix it"))
    (should (equal queued "W:fix it"))))

(ert-deftest neomoon-wisp-chat-tail-reads-text-turns ()
  (let ((file (make-temp-file "wisp-chat-tr")))
    (unwind-protect
        (progn
          (with-temp-file file
            (insert "{\"message\":{\"role\":\"user\",\"content\":\"hello\"}}\n"
                    "{\"type\":\"x\"}\n"
                    "{\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"hi back\"},{\"type\":\"tool_use\"}]}}\n"))
          (should (equal (neomoon-wisp-chat--tail file) "user: hello\nassistant: hi back\n")))
      (delete-file file))))

(ert-deftest neomoon-wisp-chat-service-is-default-and-free ()
  (should (eq (default-value 'neomoon-wisp-chat-backend) 'service))
  (neomoon-wisp-chat-test--with (neomoon-wisp-chat-test--events "Hello there.")
    (let (res (neomoon-wisp-chat-backend 'service))
      (neomoon-wisp-chat-ask "manager" "hi" #'ignore (lambda (a p c) (setq res (list a p c))))
      (should (equal res '("Hello there." nil 0.0))))))

(ert-deftest neomoon-wisp-chat-service-posts-newest-text-over-the-socket ()
  (let ((neomoon-wisp-chat-backend 'service) (neomoon-wisp-chat-socket "/tmp/s.sock")
        (neomoon-wisp-chat--id "manager") cmd body)
    (cl-letf (((symbol-function 'make-process)
               (lambda (&rest args)
                 (setq cmd (plist-get args :command))
                 (setq body (with-temp-buffer
                              (insert-file-contents (substring (nth (1+ (cl-position "--data-binary" cmd :test #'equal)) cmd) 1))
                              (json-parse-string (buffer-string) :object-type 'alist)))
                 'proc)))
      (should (eq (neomoon-wisp-chat--stream "SYS" '(("user" . "a") ("assistant" . "b") ("user" . "c")) #'ignore #'ignore)
                  'proc)))
    (should (member "--unix-socket" cmd))
    (should (member "/tmp/s.sock" cmd))
    (should (equal body '((id . "manager") (system . "SYS") (text . "c"))))))

(ert-deftest neomoon-wisp-chat-role-persona-from-registry ()
  (let ((neomoon-wisp-chat-personas nil))
    (cl-letf (((symbol-function 'neomoon-tools--roles)
               (lambda () '((rev (job . "Reviews.") (identity . "You are rev.") (pronouns . "x/y")))))
              ((symbol-function 'claude-role-name) (lambda (k) (concat "N-" k)))
              ((symbol-function 'claude-board--mains)
               (lambda () '((:role rev :transcript "/t/sess1.jsonl")))))
      (should (equal (plist-get (neomoon-wisp-chat-persona "rev") :name) "N-rev"))
      (should (equal (plist-get (neomoon-wisp-chat-persona "sess1") :warm) "rev"))
      (should (string-match-p "Your job: Reviews" (funcall (plist-get (neomoon-wisp-chat-persona "rev") :identity))))
      (should (equal (funcall (plist-get (neomoon-wisp-chat-persona "rev") :transcript)) "/t/sess1.jsonl"))
      (should-not (neomoon-wisp-chat--role-persona "nobody")))))

(ert-deftest neomoon-wisp-chat-subagent-persona-and-forward-mentions-agent ()
  (let ((neomoon-wisp-chat-personas nil) queued
        (file (make-temp-file "wisp-sub")))
    (unwind-protect
        (progn
          (with-temp-file file
            (insert "{\"message\":{\"role\":\"user\",\"content\":\"Fix the bug\"}}\n"))
          (cl-letf (((symbol-function 'neomoon-tools--roles) (lambda () nil))
                    ((symbol-function 'claude-board--mains) (lambda () nil))
                    ((symbol-function 'claude-agent--subagent)
                     (lambda (id) (and (equal id "abc") (list :type "coder" :description "d" :state "busy" :transcript file))))
                    ((symbol-function 'claude-compose--wire) (lambda (text _) text))
                    ((symbol-function 'claude-compose--enqueue) (lambda (text) (setq queued text)))
                    ((symbol-function 'require) (lambda (&rest _) t)))
            (let ((p (neomoon-wisp-chat-persona "agent-abc")))
              (should (equal (plist-get p :name) "a coder subagent"))
              (should (string-match-p "Fix the bug" (funcall (plist-get p :identity)))))
            (should-not (neomoon-wisp-chat-persona "zzz"))
            (neomoon-wisp-chat-forward "do x" "abc")
            (should (string-match-p "coder subagent, id abc.*do x" queued))))
      (delete-file file))))

(ert-deftest neomoon-wisp-chat-block-shows-tool-calls ()
  (should (equal (neomoon-wisp-chat--block '((type . "tool_use") (name . "Read") (input . ((file_path . "/a/b")))))
                 "[tool Read /a/b]")))

(ert-deftest neomoon-wisp-chat-last-reply-restores-history ()
  (let ((neomoon-wisp-chat--history '(("a" ("user" . "q") ("assistant" . "one") ("user" . "r") ("assistant" . "two")))))
    (should (equal (neomoon-wisp-chat--last-reply "a") "two"))
    (should-not (neomoon-wisp-chat--last-reply "b"))))

(ert-deftest neomoon-wisp-chat-close-returns-focus-and-drops-hook ()
  (let ((neomoon-wisp-chat--frame nil) (neomoon-wisp-chat--from (selected-window)) selected)
    (add-hook 'pre-command-hook #'neomoon-wisp-chat--outside-click)
    (cl-letf (((symbol-function 'select-frame-set-input-focus) #'ignore)
              ((symbol-function 'select-window) (lambda (w &rest _) (setq selected w))))
      (neomoon-wisp-chat-close t))
    (should (eq selected (selected-window)))
    (should-not (memq #'neomoon-wisp-chat--outside-click pre-command-hook))
    (should-not neomoon-wisp-chat--from)))

(ert-deftest neomoon-wisp-chat-transcript-click-at-point-max ()
  "A right-click at the end of the buffer falls through to the help gesture."
  (with-temp-buffer
    (insert "text")
    (let (helped)
      (cl-letf (((symbol-function 'posn-point) (lambda (_) (point-max)))
                ((symbol-function 'event-start) (lambda (_) nil))
                ((symbol-function 'neomoon-wisp-help-here) (lambda (_) (setq helped t))))
        (neomoon-wisp-chat-transcript '(down-mouse-3 nil))
        (should helped)))))

(ert-deftest neomoon-wisp-chat-talk-hook-registered ()
  (should (memq #'neomoon-wisp-chat-open neomoon-wisp-talk-functions)))
