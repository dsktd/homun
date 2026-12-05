;;; neomoon-stage-agent-test.el --- The agent preset: a subagent stream live on the Stage -*- lexical-binding: t -*-

(require 'ert)
(require 'neomoon-stage-agent)

(defconst neomoon-stage-agent-test--fixture
  (expand-file-name "agent-fixture.jsonl" (file-name-directory (or load-file-name buffer-file-name))))

(defmacro neomoon-stage-agent-test--with (&rest body)
  `(let* ((neomoon-stage-dir (file-name-as-directory (make-temp-file "stage" t)))
          (neomoon-stage-scenes (make-hash-table :test #'equal))
          (neomoon-stage-bindings (make-hash-table :test #'equal))
          (neomoon-stage-bind--times (make-hash-table :test #'equal))
          (neomoon-stage-bind--born (make-hash-table :test #'equal))
          (neomoon-stage-bind--dirty nil) (neomoon-stage-stale nil)
          (neomoon-stage-bind--no-timer t)
          (neomoon-stage-agent--runs (make-hash-table :test #'equal))
          (neomoon-clock--clients nil))
     (cl-letf (((symbol-function 'neomoon-clock-dirty) #'ignore))
       (unwind-protect (progn ,@body)
         (dolist (b (buffer-list))
           (when (string-prefix-p "*stage " (buffer-name b)) (kill-buffer b)))
         (delete-directory neomoon-stage-dir t)))))

(defun neomoon-stage-agent-test--face-at (text)
  (let ((pos (string-search text (buffer-string))))
    (get-text-property pos 'face (buffer-string))))

(ert-deftest neomoon-stage-agent-live-stream ()
  (neomoon-stage-agent-test--with
   (let* ((id (neomoon-stage-agent-open neomoon-stage-agent-test--fixture))
          (steps (gethash (format "agent.%s.steps" id) neomoon-stage-bindings)))
     (should (gethash id neomoon-stage-scenes))
     (should (string-search "Fix the widget" (gethash (format "agent.%s.head" id) neomoon-stage-bindings)))
     (should (string-search "» Looking at the widget first." steps))
     (should-not (string-search "Second line" steps))
     (should (string-search "$ " steps))
     (should (eq (let ((s steps)) (get-text-property (string-search "+(defun w () t)" s) 'face s))
                 'diff-added))
     (should (eq (let ((s steps)) (get-text-property (string-search "-(defun w ())" s) 'face s))
                 'diff-removed))
     ;; the bound scene draws it
     (neomoon-stage-bind--frame nil)
     (with-current-buffer (neomoon-stage-buffer-name id)
       (should (string-search "» Looking at the widget first." (buffer-string)))))))

(defconst neomoon-stage-agent-test--stream
  (expand-file-name "../fixtures/stream/events.jsonl"
                    (file-name-directory (or load-file-name buffer-file-name))))

(ert-deftest neomoon-stage-agent-every-stream-event-is-handled ()
  (neomoon-stage-agent-test--with
   (let* ((claude-bus-dir (file-name-as-directory neomoon-stage-dir)) (claude-bus-unhandled-count 0)
          (claude-bus--unhandled-seen (make-hash-table :test #'equal))
          (log (expand-file-name "unhandled.jsonl" neomoon-stage-dir))
          (id (neomoon-stage-agent--open "session-test" "Test" neomoon-stage-agent-test--stream 0 1))
          (head (gethash (format "agent.%s.head" id) neomoon-stage-bindings))
          (steps (gethash (format "agent.%s.steps" id) neomoon-stage-bindings)))
     (dolist (want '("session claude-test · /work" "∴ Pondering widgets." "» Looking now."
                     "⇢ researcher: Probe" "⇠ Probe completed · 512 tok" "denied Bash: [Destructive]"
                     "rate limit five_hour: allowed_warning" "done · $0.0123 · 2.5 s · 40 out"
                     "fresh session (role-recycle)" "session process exited (0)" "title Tester"))
       (should (string-search want steps)))
     (should-not (string-search "subagent words" steps))
     (should (string-search "5h 83% 7d 40%" head))
     (should (string-search "2 unhandled" head))
     (let ((kept (with-temp-buffer
                   (insert-file-contents log)
                   (mapcar (lambda (l) (json-parse-string l :object-type 'alist))
                           (split-string (buffer-string) "\n" t)))))
       (should (equal '("system/brand_new_thing" "unparsed") (mapcar (lambda (k) (alist-get 'alarm k)) kept)))
       (should (equal (abbreviate-file-name neomoon-stage-agent-test--stream) (alist-get 'inbox (car kept))))))))

(ert-deftest neomoon-stage-agent-grows-with-the-transcript ()
  (neomoon-stage-agent-test--with
   (let* ((file (make-temp-file "agent-" nil ".jsonl"))
          (id (progn (write-region "{\"type\":\"user\",\"message\":{\"content\":\"Go\"}}\n" nil file)
                     (neomoon-stage-agent-open file)))
          (topic (format "agent.%s.steps" id)))
     (should (equal "" (gethash topic neomoon-stage-bindings)))
     (write-region (concat "{\"type\":\"assistant\",\"message\":{\"content\":"
                           "[{\"type\":\"text\",\"text\":\"Now\"}]}}\n")
                   nil file t)
     (should (neomoon-stage-agent--poll id))
     (should (string-search "» Now" (gethash topic neomoon-stage-bindings)))
     (delete-file file))))

(ert-deftest neomoon-stage-agent-live-tool-use ()
  "A tool_use block being streamed shows its name and the input so far."
  (let* ((run (list :live ""))
        (ev (lambda (e) (neomoon-stage-agent--delta run (json-parse-string e :object-type 'alist)))))
    (funcall ev "{\"type\":\"content_block_start\",\"content_block\":{\"type\":\"tool_use\",\"name\":\"Read\"}}")
    (funcall ev "{\"type\":\"content_block_delta\",\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"file\"}}")
    (should (string-match-p "Read" (plist-get run :live)))
    (should (string-match-p "{\"file" (plist-get run :live)))))
