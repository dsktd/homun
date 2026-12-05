;;; claude-remote-link-test.el --- ERT for the phone's link faults -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -L container/emacs/widgetry -l tests/el/claude-remote-link-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'claude-remote)
(require 'claude-remote-link)

(defvar claude-remote-link-test--fail nil "The error the fake transport signals, or nil.")
(defvar claude-remote-link-test--pushed nil "The report entries queued, newest first.")

(defmacro claude-remote-link-test--with (&rest body)
  "Run BODY with a fake transport: connecting signals `claude-remote-link-test--fail' when set."
  `(let ((claude-remote-link--fault nil) (_ (neomoon-sched-cancel 'remote-reconnect)) (claude-remote--process nil)
         (claude-remote--retry 2) (claude-remote--lost nil) (claude-remote-connected nil)
         (claude-remote-url "https://h.example:8443/neomoon-gateway/")
         (claude-remote-link-test--pushed nil) (claude-remote-link-test--fail nil))
     (cl-letf (((symbol-function 'make-network-process)
                (lambda (&rest _) (when claude-remote-link-test--fail (error "%s" claude-remote-link-test--fail))))
               ((symbol-function 'claude-remote-report--push)
                (lambda (type text &rest more) (push (cons type (cons text more)) claude-remote-link-test--pushed))))
       ,@body)))

(ert-deftest claude-remote-link-classify ()
  "Each failure text lands in one class that names what to try."
  (dolist (case '(("make client process failed: Network is unreachable, :host, h" . network)
                  ("make client process failed: Name or service not known" . network)
                  ("make client process failed: Software caused connection abort" . network)
                  ("make client process failed: Connection refused" . refused)
                  ("make client process failed: Connection timed out" . timeout)
                  ("silent for 80 s" . timeout)
                  ("GnuTLS error: #<process claude-remote>, -110" . timeout)
                  ("TLS handshake failed: the proxy's certificate does not match" . tls)
                  ("HTTP/1.1 401 Unauthorized" . key)
                  ("HTTP/1.1 403 Forbidden" . key)
                  ("HTTP/1.1 403 Forbidden\r\n\r\nNo proxy password is set: run claude-services proxy-password" . proxy)
                  ("HTTP/1.1 502 Bad Gateway" . gateway)
                  ("HTTP/1.1 503 Service Unavailable" . gateway)
                  ("something odd" . other)))
    (should (eq (car (claude-remote-link-classify (car case))) (cdr case))))
  (should (string-match-p "VPN" (cdr (claude-remote-link-classify "Connection timed out"))))
  (should (string-match-p "pair" (cdr (claude-remote-link-classify "HTTP/1.1 401 Unauthorized")))))

(ert-deftest claude-remote-link-connect-failure-is-shown ()
  (claude-remote-link-test--with
   (setq claude-remote-link-test--fail "make client process failed: Connection timed out")
   (claude-remote--connect)
   (should (eq (car claude-remote-link--fault) 'timeout))
   (should (string-match-p "VPN" (substring-no-properties (claude-remote-link-line))))
   (should (string-match-p "retry now" (substring-no-properties (claude-remote-link-line))))
   ;; backing off, not hammering
   (should (neomoon-sched-next-time 'remote-reconnect))
   (claude-remote--connect)
   (should (> claude-remote--retry 2))))

(ert-deftest claude-remote-link-retry-now-resets-the-backoff ()
  (claude-remote-link-test--with
   (setq claude-remote-link-test--fail "Network is unreachable")
   (claude-remote--connect) (claude-remote--connect)
   (should (> claude-remote--retry 2))
   (let ((tries 0))
     (cl-letf (((symbol-function 'claude-remote--connect) (lambda () (cl-incf tries))))
       (claude-remote-link-retry))
     (should (= tries 1))
     (should (= claude-remote--retry 2)))))

(ert-deftest claude-remote-link-recovery-reports-the-outage ()
  "The outage is queued as an error record when the link comes back, once."
  (claude-remote-link-test--with
   (setq claude-remote-link-test--fail "Connection refused")
   (claude-remote--connect)
   (setf (nth 2 claude-remote-link--fault) (- (float-time) 120))
   (claude-remote-link-ok)
   (should (null claude-remote-link--fault))
   (should (equal (claude-remote-link-line) ""))
   (should (= (length claude-remote-link-test--pushed) 1))
   (let ((entry (car claude-remote-link-test--pushed)))
     (should (equal (car entry) "error"))
     (should (string-match-p "refused" (cadr entry)))
     (should (string-match-p "12[0-9] s" (cadr entry)))
     (should (stringp (plist-get (cddr entry) :sig))))
   (claude-remote-link-ok)
   (should (= (length claude-remote-link-test--pushed) 1))))

(ert-deftest claude-remote-link-stream-answer-is-classified ()
  (claude-remote-link-test--with
   (claude-remote-link-failed "HTTP/1.1 403 Forbidden\r\n\r\nNo proxy password is set")
   (should (eq (car claude-remote-link--fault) 'proxy))))
