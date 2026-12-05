;;; nm-phone-link-test.el --- the phone's HTTP transport against a scripted gateway -*- lexical-binding: t -*-

;; The request function is replaced by a queue: each request waits for the
;; test to answer it, as the gateway would, so the loop of polls and the
;; acks of ops are driven one step at a time.

(require 'ert)
(require 'nm-op)
(require 'nm-compose)
(require 'nm-phone-link)

(defvar nm-phone-link-test--queue nil "Requests not answered yet, oldest last.")

(defun nm-phone-link-test--request (method path body _secs callback)
  "Queue the request instead of sending it."
  (push (list method path body callback) nm-phone-link-test--queue))

(defun nm-phone-link-test--answer (code text &optional method)
  "Answer the oldest request (of METHOD) with CODE and TEXT, a body or a reason."
  (let ((req (car (last (seq-filter (lambda (r) (or (null method) (equal (car r) method)))
                                    nm-phone-link-test--queue)))))
    (setq nm-phone-link-test--queue (delq req nm-phone-link-test--queue))
    (funcall (nth 3 req) (if code (cons code (cons text "")) (cons nil text)))
    req))

(defmacro nm-phone-link-test--with (&rest body)
  "Run BODY with a fresh replica, a scripted gateway and a temporary root."
  (declare (indent 0))
  `(let* ((nm-state--docs (make-hash-table :test #'equal))
          (nm-state--dirty nil) (nm-state--subs nil)
          (nm-shim--conns (make-hash-table :test #'equal))
          (nm-phone-link--cells (make-hash-table :test #'eq))
          (nm-op--inflight (make-hash-table :test #'equal))
          (nm-op--watched (make-hash-table :test #'equal))
          (nm-root (make-temp-file "nmpl" t))
          (nm-phone-link-url "https://gw.invalid/neomoon-gateway/")
          (nm-phone-link-key "k")
          (nm-shim-transport nm-phone-link-transport)
          (nm-phone-link-request-function #'nm-phone-link-test--request)
          (nm-phone-link-test--queue nil))
     (unwind-protect (progn (nm-op-restore) ,@body)
       (nm-shim-disconnect "m")
       (delete-directory nm-root t))))

(defconst nm-phone-link-test--snap
  "{\"type\":\"snapshot\",\"epoch\":\"e1\",\"seq\":3,\"v\":1,\"state\":{\"session\":{\"v\":1},\"blocks\":[]}}\n")

(ert-deftest nm-phone-link-follows-with-the-cursor-and-applies-deltas ()
  (nm-phone-link-test--with
    (nm-shim-connect "m")
    (let ((req (nm-phone-link-test--answer 200 nm-phone-link-test--snap)))
      (should (equal (car req) "GET"))
      (should-not (string-match-p "since" (cadr req)))
      ;; every poll is a hello: it names the shim's own kinds and schema
      (should (string-suffix-p (format "&kinds=%s&schema=%d" (string-join (nm-shim-kinds) ",")
                                       nm-shim-schema)
                               (cadr req)))
      (should (string-match-p "\\`[a-z/?=&0-9.,]+\\'" (cadr req))))
    (should (eq (nm-get "ui/shim/m" 'state) 'live))
    (should (string-match-p "since=e1-3" (cadr (car nm-phone-link-test--queue))))
    (nm-phone-link-test--answer
     200 "{\"type\":\"delta\",\"seq\":4,\"op\":\"add\",\"path\":\"/blocks\",\"value\":{\"text\":\"hi\"}}\n")
    (should (equal (nm-get "session/m" 'blocks 0 'text) "hi"))
    (nm-phone-link-test--answer 204 "")
    (should (string-match-p "since=e1-4" (cadr (car nm-phone-link-test--queue))))))

(ert-deftest nm-phone-link-a-say-is-posted-and-acked ()
  (nm-phone-link-test--with
    (nm-shim-connect "m")
    (nm-phone-link-test--answer 200 nm-phone-link-test--snap)
    (let ((id (nm-op-say "m" "héllo")))
      (should (nm-op-list "m"))
      (let ((req (nth 0 (last nm-phone-link-test--queue 2))))
        (should (equal (car req) "POST"))
        (should (string-match-p (regexp-quote id) (nth 2 req))))
      (nm-phone-link-test--answer 200 (format "{\"type\":\"ack\",\"id\":\"%s\",\"ok\":true}" id) "POST")
      (should-not (nm-op-list "m")))))

(ert-deftest nm-phone-link-a-refusal-shows-and-link-loss-keeps-the-say ()
  (nm-phone-link-test--with
    (nm-shim-connect "m")
    (nm-phone-link-test--answer 200 nm-phone-link-test--snap)
    (let ((id (nm-op-say "m" "one")))
      (nm-phone-link-test--answer
       200 (format "{\"type\":\"ack\",\"id\":\"%s\",\"ok\":false,\"error\":\"input disabled\"}" id) "POST")
      (should (equal (alist-get 'error (car (nm-op-list "m"))) "input disabled"))
      (nm-op-discard id))
    ;; the poll fails: the reason is state, and a say made now waits
    (nm-phone-link-test--answer nil "cannot connect to the gateway")
    (should (eq (nm-get "ui/shim/m" 'state) 'down))
    (should (string-match-p "cannot connect" (nm-get "ui/shim/m" 'text)))
    (with-current-buffer (nm-compose-open "m")
      (should (string-match-p "link down: cannot connect" (nm-compose--status))))
    (nm-op-say "m" "two")
    (let ((rec (car (nm-op-list "m"))))
      (should (eq (alist-get 'state rec) 'pending))
      (should (string-match-p "two" (with-temp-buffer
                                      (insert-file-contents (nm-ui-file "ops"))
                                      (buffer-string)))))
    ;; retry now opens a new poll, from the cursor held
    (setq nm-phone-link-test--queue nil)
    (nm-shim-retry "m")
    (should (string-match-p "since=e1-3" (cadr (car nm-phone-link-test--queue))))))

(ert-deftest nm-phone-link-a-key-the-gateway-refuses-says-so ()
  (nm-phone-link-test--with
    (nm-shim-connect "m")
    (nm-phone-link-test--answer 401 "unknown device key")
    (should (eq (nm-get "ui/shim/m" 'state) 'down))
    (should (string-match-p "pair again" (nm-get "ui/shim/m" 'text)))))

(ert-deftest nm-phone-link-the-sentinel-takes-the-process-and-its-event ()
  ;; Emacs calls a sentinel with (PROC EVENT): a finished process is left alone
  (let ((proc (make-pipe-process :name "nm-phone-link-test" :noquery t)))
    (unwind-protect
        (progn (process-put proc 'done t)
               (should (nm-phone-link--step proc "open\n")))
      (delete-process proc))))

(ert-deftest nm-phone-link-a-real-request-reaches-a-server-and-brings-its-answer ()
  ;; the request itself, not the scripted queue: connect, send, read, parse
  (let* (got reply
         (server (make-network-process
                  :name "nm-phone-link-test-server" :server t :host "127.0.0.1" :service t
                  :family 'ipv4 :noquery t :coding 'binary
                  :filter (lambda (p s)
                            (setq got (concat got s))
                            (when (string-search "\r\n\r\n" got)
                              (process-send-string p "HTTP/1.0 200 OK\r\nX-Neomoon-Cursor: e1-1\r\n\r\nhello\n")
                              (delete-process p)))))
         (nm-phone-link-url (format "http://127.0.0.1:%d/neomoon-gateway/" (process-contact server :service)))
         (nm-phone-link-key "k"))
    (unwind-protect
        (progn
          (nm-phone-link--http "GET" "state/tasks?wait=0" nil 10 (lambda (r) (setq reply r)))
          (with-timeout (10 (ert-fail "no answer")) (while (not reply) (accept-process-output nil 0.05)))
          (should (eql (car reply) 200))
          (should (equal (cadr reply) "hello\n"))
          (should (string-match-p "\\`GET /neomoon-gateway/state/tasks\\?wait=0 HTTP/1.0\r\n" got))
          (should (string-match-p "X-Homun-Key: k\r\n" got)))
      (delete-process server))))

(ert-deftest nm-phone-link-follows-a-document-that-is-no-session ()
  (nm-phone-link-test--with
    (unwind-protect
        (progn
          (nm-shim-connect "tasks" nil nil "tasks")
          (let ((req (nm-phone-link-test--answer
                      200 "{\"type\":\"snapshot\",\"epoch\":\"d1\",\"seq\":0,\"v\":1,\"state\":{\"tasks\":{}}}\n")))
            (should (string-prefix-p "state/tasks?" (cadr req))))
          (should (eq (nm-get "ui/shim/tasks" 'state) 'live))
          (nm-phone-link-test--answer
           200 "{\"type\":\"delta\",\"seq\":1,\"op\":\"set\",\"path\":\"/tasks/t1\",\"value\":{\"id\":\"t1\"}}\n")
          (should (equal (nm-get "tasks" 'tasks 't1 'id) "t1"))
          (should (string-match-p "state/tasks.*since=d1-1" (cadr (car nm-phone-link-test--queue))))
          ;; no socket at the owner: the reason is state
          (nm-phone-link-test--answer 404 "no such document")
          (should (string-match-p "owner does not answer" (nm-get "ui/shim/tasks" 'text))))
      (nm-shim-disconnect "tasks"))))

(provide 'nm-phone-link-test)
;;; nm-phone-link-test.el ends here
