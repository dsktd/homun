;;; claude-remote-report-caught-test.el --- ERT for errors Emacs caught itself -*- lexical-binding: t -*-

(require 'ert)
(require 'claude-remote-report)
(defvar claude-remote--handlers)

(ert-deftest claude-remote-report-caught-errors-are-errors ()
  "Hook, timer and redisplay errors in *Messages* are queued as errors."
  (let ((claude-remote-report--queue nil)
        (claude-remote-report--sigs (make-hash-table :test #'equal))
        (claude-remote-connected nil))
    (claude-remote-report--message-errors
     '("Mark set" "Error in post-command-hook (foo): (void-function bar)"
       "Error during redisplay: (eval x) signaled (error \"y\")"))
    (should (equal '("error" "error") (mapcar (lambda (e) (plist-get e :type)) claude-remote-report--queue)))))

(ert-deftest claude-remote-report-user-input-is-not-an-error ()
  "The debugger hook skips quits, stray events and a command's read-only refusal."
  (let ((claude-remote-report--queue nil) (claude-remote-report--inside nil)
        (claude-remote-report--sigs (make-hash-table :test #'equal))
        (claude-remote-connected nil))
    (let ((this-command 'forward-char))
      (claude-remote-report--debugger-fn 'error '(quit))
      (claude-remote-report--debugger-fn 'error '(minibuffer-quit))
      (claude-remote-report--debugger-fn 'error '(text-read-only))
      (claude-remote-report--debugger-fn 'error '(error "Non-character input-event")))
    (should-not claude-remote-report--queue)
    (let ((this-command nil))
      (claude-remote-report--debugger-fn 'error '(text-read-only)))
    (should (= 1 (length claude-remote-report--queue)))))

(ert-deftest claude-remote-report-timer-names-its-closure ()
  "A lambda timer is named after the first function of ours it calls."
  (let ((n 1))
    (should (equal "lambda:claude-remote-report--hitch-flush"
                   (claude-remote-report--timer-name
                    (lambda () (setq n (1+ n)) (claude-remote-report--hitch-flush)))))
    (should (equal "lambda:claude-remote-report--hitch-flush"
                   (claude-remote-report--timer-name
                    (byte-compile `(lambda () (car ',(list n)) (claude-remote-report--hitch-flush))))))
    (should (equal "lambda" (claude-remote-report--timer-name (lambda () n))))
    (should (eq 'ignore (claude-remote-report--timer-name 'ignore)))))

(ert-deftest claude-remote-report-names-a-slow-clock-client ()
  "A clock client over 50 ms is counted as \"clock ID\", a buffer-keyed ID by its name."
  (let ((claude-remote-report--hitches (make-hash-table :test #'equal)))
    (claude-remote-report--hitch-client (cons 'claude-board "b") (- (float-time) 0.08))
    (claude-remote-report--hitch-client 'quick (float-time))
    (let (keys) (maphash (lambda (k _) (push k keys)) claude-remote-report--hitches)
         (should (equal 1 (length keys)))
         (should (string-match-p "\\`clock claude-board " (car keys))))))

(ert-deftest claude-remote-report-names-a-slow-event-handler ()
  "A record that takes over 50 ms is counted by its kind and handler; a quick one is not."
  (let ((claude-remote-report--hitches (make-hash-table :test #'equal))
        (claude-remote--handlers (list (cons "slow" #'ignore) (cons "quick" #'ignore))))
    (claude-remote-report--hitch-dispatch (lambda (&rest _) (sleep-for 0.08)) "slow" "s" nil)
    (claude-remote-report--hitch-dispatch #'ignore "quick" "s" nil)
    (let (keys) (maphash (lambda (k _) (push k keys)) claude-remote-report--hitches)
         (should (equal 1 (length keys)))
         (should (string-match-p "\\`event slow ignore " (car keys))))))

(ert-deftest claude-remote-report-names-an-anonymous-event-handler ()
  "A handler that is a lambda is named by the function of ours it calls."
  (let ((claude-remote-report--hitches (make-hash-table :test #'equal))
        (claude-remote--handlers
         (list (cons "widget" (lambda (_k _s d) (claude-remote-report--hitch-flush) d)))))
    (claude-remote-report--hitch-dispatch (lambda (&rest _) (sleep-for 0.08)) "widget" "s" nil)
    (let (keys) (maphash (lambda (k _) (push k keys)) claude-remote-report--hitches)
         (should (string-match-p "\\`event widget lambda:claude-remote-report--hitch-flush "
                                 (car keys))))))
