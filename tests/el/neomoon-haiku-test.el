;;; neomoon-haiku-test.el --- ERT for the client of the haiku service -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -l tests/el/neomoon-haiku-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'cl-lib)
(require 'neomoon-haiku)

(defvar claude-bus-transport)
(defvar claude-remote-device)

(defmacro neomoon-haiku-test--with-service (answer &rest body)
  "Run BODY with `neomoon-haiku-socket' a fake service that sends the string ANSWER (nil:
nothing) and closes; `got' collects what it received."
  (declare (indent 1))
  `(let* ((neomoon-haiku-socket (make-temp-name "/tmp/haiku-test-")) (got "")
          (claude-bus-transport nil)
          (server (make-network-process
                   :name "haiku-test" :family 'local :service neomoon-haiku-socket :server t
                   :coding 'binary :noquery t
                   :filter (lambda (proc text)
                             (setq got (concat got text))
                             (when-let* ((answer ,answer))
                               (process-send-string proc answer)
                               (delete-process proc))))))
     (unwind-protect (progn ,@body)
       (delete-process server)
       (ignore-errors (delete-file neomoon-haiku-socket)))))

(defun neomoon-haiku-test--wait (done)
  (with-timeout (5 (ert-fail "no answer")) (while (not (funcall done)) (accept-process-output nil 0.05))))

(defun neomoon-haiku-test--http (status json)
  (format "HTTP/1.0 %s\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n%s"
          status (string-bytes json) json))

(ert-deftest neomoon-haiku-posts-to-the-service-and-returns-its-text ()
  (let (answer)
    (neomoon-haiku-test--with-service
        (neomoon-haiku-test--http "200 OK" "{\"text\": \"caf\303\251 ok\", \"latency_ms\": 7}")
      (setq neomoon-haiku-last-latency nil)
      (should (processp (neomoon-haiku-request "sys" "what is λ" 40
                                             (lambda (text error) (setq answer (list text error)))
                                             "actions")))
      (neomoon-haiku-test--wait (lambda () answer))
      (should (equal answer '("café ok" nil)))
      (should (numberp neomoon-haiku-last-latency))
      (should (string-prefix-p "POST / HTTP/1.0\r\n" got))
      (pcase-let ((`(,head ,body) (split-string got "\r\n\r\n")))
        (should (string-search (format "Content-Length: %d" (string-bytes body)) head))
        (should (equal (json-parse-string (decode-coding-string body 'utf-8) :object-type 'alist)
                       '((kind . "actions") (system . "sys") (prompt . "what is λ")
                         (max_tokens . 40))))))))

(ert-deftest neomoon-haiku-kind-defaults-to-explain ()
  (let (answer)
    (neomoon-haiku-test--with-service (neomoon-haiku-test--http "200 OK" "{\"text\": \"x\"}")
      (neomoon-haiku-request "s" "u" 10 (lambda (&rest a) (setq answer a)))
      (neomoon-haiku-test--wait (lambda () answer))
      (should (string-search "\"kind\":\"explain\"" got)))))

(ert-deftest neomoon-haiku-hands-on-the-service-error ()
  (let (answer)
    (neomoon-haiku-test--with-service
        (neomoon-haiku-test--http "429 Too Many Requests" "{\"error\": \"over 30 requests a minute\"}")
      (neomoon-haiku-request "s" "u" 10 (lambda (&rest a) (setq answer a)))
      (neomoon-haiku-test--wait (lambda () answer))
      (should (equal answer '(nil "over 30 requests a minute")))))
  (should (equal (neomoon-haiku--answer "") '(nil . "the haiku service gave no answer")))
  (should (equal (neomoon-haiku--answer "HTTP/1.0 200 OK\r\n\r\n{\"text\": \"\"}") '(nil . "haiku service 200")))
  (should (equal (neomoon-haiku--answer "HTTP/1.0 500 no\r\n\r\n{\"text\": \"x\"}") '(nil . "haiku service 500"))))

(ert-deftest neomoon-haiku-deleting-the-process-cancels ()
  (let (called (neomoon-haiku-timeout 0.2))
    (neomoon-haiku-test--with-service nil
      (let ((proc (neomoon-haiku-request "s" "u" 10 (lambda (&rest _) (setq called t)))))
        ;; The request reached the service, so the call is really in flight
        (neomoon-haiku-test--wait (lambda () (string-search "\r\n\r\n" got)))
        (delete-process proc)
        (should-not called)
        ;; ... and its timeout went with it: nothing is called later either
        (sleep-for 0.3)
        (should-not called)))))

(ert-deftest neomoon-haiku-times-out ()
  (let (answers (neomoon-haiku-timeout 0.1))
    (neomoon-haiku-test--with-service nil
      (let ((proc (neomoon-haiku-request "s" "u" 10 (lambda (&rest a) (push a answers)))))
        (neomoon-haiku-test--wait (lambda () answers))
        (accept-process-output nil 0.05)
        ;; once: the connection the timeout closes does not answer a second time
        (should (equal answers '((nil "the haiku service timed out"))))
        (should-not (process-live-p proc))))))

(ert-deftest neomoon-haiku-answers-once-when-the-reply-comes-in-pieces ()
  (let (answers (neomoon-haiku-timeout 0.3)
        (reply (neomoon-haiku-test--http "200 OK" "{\"text\": \"whole\"}")))
    (neomoon-haiku-test--with-service nil
      (set-process-filter
       server (lambda (proc _text)
                (process-send-string proc (substring reply 0 20))
                (accept-process-output nil 0.02)
                (process-send-string proc (substring reply 20))
                (delete-process proc)))
      (neomoon-haiku-request "s" "u" 10 (lambda (&rest a) (push a answers)))
      (neomoon-haiku-test--wait (lambda () answers))
      (sleep-for 0.4)                   ; past the timeout: it was cancelled
      (should (equal answers '(("whole" nil)))))))

(ert-deftest neomoon-haiku-json-finds-the-first-value ()
  (should (equal (neomoon-haiku-json "Sure:\n```json\n[\"a\", 1]\n```\nbye") '("a" 1)))
  (should (equal (neomoon-haiku-json "{\"k\": [true]} trailing") '((k . (t)))))
  (should-not (neomoon-haiku-json "no json"))
  (should-not (neomoon-haiku-json "{\"k\": "))
  (should-not (neomoon-haiku-json "")))

(ert-deftest neomoon-haiku-quiet-where-unavailable ()
  "No socket, or a socket nobody listens on: nil, and the callback is never called."
  (let ((claude-bus-transport nil) called)
    (let ((neomoon-haiku-socket "/nonexistent/sock"))
      (should-not (neomoon-haiku-available-p))
      (should-not (neomoon-haiku-request "s" "u" 10 (lambda (&rest _) (setq called t)))))
    (let ((neomoon-haiku-socket (make-temp-file "haiku-stale-")))
      (unwind-protect
          (should-not (neomoon-haiku-request "s" "u" 10 (lambda (&rest _) (setq called t))))
        (delete-file neomoon-haiku-socket)))
    (should-not called)))

(ert-deftest neomoon-haiku-device-posts-the-gateway-action ()
  "On a device the call is one POST of the gateway's haiku action; no socket is touched."
  (let ((claude-bus-transport '(:remote t)) (claude-remote-device "phone")
        (neomoon-haiku-socket "/nonexistent/sock") posted reply answer)
    (cl-letf (((symbol-function 'claude-remote--request)
               (lambda (method path body cb) (push (list method path body) posted) (setq reply cb))))
      (let ((proc (neomoon-haiku-request "sys" "u" 40 (lambda (&rest a) (setq answer a)) "complete")))
        (should (process-live-p proc))
        (pcase-let ((`(,method ,path ,body) (car posted)))
          (should (equal (list method path) '("POST" "act")))
          (should (equal (plist-get body :kind) "haiku"))
          (should (string-prefix-p "phone-haiku-" (plist-get body :id)))
          (should (equal (plist-get body :args)
                         '(:kind "complete" :system "sys" :prompt "u" :max_tokens "40"))))
        (funcall reply '(200 :ok t :reply "{\"text\":\"[\\\"a\\\"]\",\"latency_ms\":9}"))
        (should (equal answer '("[\"a\"]" nil)))
        (should-not (process-live-p proc)))
      ;; the gateway's refusal is the error; a deleted handle drops the answer
      (setq answer nil)
      (neomoon-haiku-request "s" "u" 10 (lambda (&rest a) (setq answer a)))
      (funcall reply '(200 :ok nil :error "over 20 requests a minute"))
      (should (equal answer '(nil "over 20 requests a minute")))
      ;; so is a gateway that answers with a status only, or cannot be reached
      (neomoon-haiku-request "s" "u" 10 (lambda (&rest a) (setq answer a)))
      (funcall reply '(502))
      (should (equal answer '(nil "gateway 502")))
      (neomoon-haiku-request "s" "u" 10 (lambda (&rest a) (setq answer a)))
      (funcall reply '(nil))
      (should (equal answer '(nil "the gateway cannot be reached")))
      (setq answer nil)
      (delete-process (neomoon-haiku-request "s" "u" 10 (lambda (&rest a) (setq answer a))))
      (funcall reply '(200 :ok t :reply "{\"text\":\"late\"}"))
      (should-not answer))))

(provide 'neomoon-haiku-test)
;;; neomoon-haiku-test.el ends here
