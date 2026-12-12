;;; claude-test.el --- ERT for claude-browse-url and claude-portal -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -l tests/el/claude-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'cl-lib)
(defvar claude-service-dir (make-temp-file "svc" t))
(load (expand-file-name "claude.el" (file-name-directory (locate-library "claude-agent"))) nil t)
(require 'claude-portal)

(defmacro claude-test--portal (answers &rest body)
  "Run BODY with gdbus stubbed: each call takes the next of ANSWERS, (ERR OUT);
past the end a call succeeds with \"(true,)\".  `calls' holds the argument lists."
  `(let ((claude-portal-state 'ok) (claude-portal-since nil) (claude-portal-error nil)
         (claude-portal--queue nil) (claude-portal--retry nil) (claude-portal--pinging nil)
         (claude-portal--reported nil) (calls nil) (noted nil) (kill-ring nil)
         (answers ,answers) (inhibit-message t))
     (cl-letf (((symbol-function 'claude-portal--call)
                (lambda (args done)
                  (push args calls)
                  (apply done (or (pop answers) '(nil "(true,)")))))
               ((symbol-function 'run-at-time) (lambda (&rest _) 'timer))
               ((symbol-function 'cancel-timer) #'ignore)
               ((symbol-function 'claude-errwatch-record) (lambda (&rest a) (push a noted))))
       ,@body)))

(ert-deftest claude-browse-url-calls-openuri ()
  (claude-test--portal nil
    (claude-browse-url "https://example.org/")
    (should (member "org.freedesktop.portal.OpenURI.OpenURI" (car calls)))
    (should (member "\"https://example.org/\"" (car calls)))))

(ert-deftest claude-browse-url-refuses-file ()
  (claude-test--portal nil
    (claude-browse-url "file:///etc/passwd")
    (should-not calls)))

(ert-deftest claude-portal-string-quotes ()
  (should (equal (claude-portal--string "a\"b") "\"a\\\"b\"")))

(ert-deftest claude-portal-failed-open-queues-and-opens-when-back ()
  (claude-test--portal '(("no reply" "") ("no reply" ""))
    (claude-portal-open "https://example.org/q")
    (should (eq claude-portal-state 'reconnecting))
    (should (equal (caar claude-portal--queue) "https://example.org/q"))
    (should (string-match-p "reconnecting" (claude-portal-indicator)))
    (claude-portal-ping)                ; still failing
    (should claude-portal--queue)
    (claude-portal-ping)                ; healthy: flush
    (should (eq claude-portal-state 'ok))
    (should-not claude-portal--queue)
    (should (equal (claude-portal-indicator) ""))
    (should (member "\"https://example.org/q\"" (car calls)))
    (should-not kill-ring)
    (should-not noted)))

(ert-deftest claude-portal-gives-up-after-patience-and-reports-once ()
  (claude-test--portal '(("no reply" "") ("no reply" "") ("no reply" ""))
    (claude-portal-open "https://example.org/late")
    (setq claude-portal-since (- (float-time) 60))
    (setcdr (car claude-portal--queue) (- (float-time) 60))
    (claude-portal-ping)
    (should (eq claude-portal-state 'down))
    (should (equal (car kill-ring) "https://example.org/late"))
    (should-not claude-portal--queue)
    (claude-portal-ping)
    (should (= (length noted) 1))
    (should (equal (car (car noted)) "error"))))

(ert-deftest claude-portal-ping-without-owner-is-down ()
  (claude-test--portal '((nil "(false,)"))
    (claude-portal-ping)
    (should (eq claude-portal-state 'reconnecting))))

(ert-deftest claude-portal-open-while-down-waits-for-ping ()
  (claude-test--portal '(("no reply" ""))
    (claude-portal-ping)
    (should (eq claude-portal-state 'reconnecting))
    (claude-portal-open "https://example.org/w")
    ;; the ping it sent answered: the queued link went out
    (should (eq claude-portal-state 'ok))
    (should (member "\"https://example.org/w\"" (car calls)))))

(ert-deftest claude-portal-call-real-process ()
  "The subprocess path: a fake gdbus that prints and exits."
  (let* ((dir (make-temp-file "gdbus" t))
         (bin (expand-file-name "gdbus" dir))
         result)
    (with-temp-file bin (insert "#!/bin/sh\necho '(true,)'\n"))
    (set-file-modes bin #o755)
    (let ((claude-portal--gdbus bin))
      (claude-portal--call '("x") (lambda (err out) (setq result (list err out))))
      (with-timeout (5) (while (not result) (accept-process-output nil 0.05))))
    (should (equal result '(nil "(true,)")))))

;;; claude-test.el ends here
