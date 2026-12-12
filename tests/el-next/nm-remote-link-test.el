;;; nm-remote-link-test.el --- the phone's HTTP transport against a scripted gateway -*- lexical-binding: t -*-

;; The request function is replaced by a queue: each request waits for the
;; test to answer it, as the gateway would, so the loop of polls and the
;; acks of ops are driven one step at a time.

(require 'ert)
(require 'nm-op)
(require 'nm-compose)
(require 'nm)
(require 'nm-remote-link)

(defvar nm-remote-link-test--queue nil "Requests not answered yet, oldest last.")

(defun nm-remote-link-test--request (method path body _secs callback)
  "Queue the request instead of sending it."
  (push (list method path body callback) nm-remote-link-test--queue))

(defun nm-remote-link-test--answer (code text &optional method)
  "Answer the oldest request (of METHOD) with CODE and TEXT, a body or a reason."
  (let ((req (car (last (seq-filter (lambda (r) (or (null method) (equal (car r) method)))
                                    nm-remote-link-test--queue)))))
    (setq nm-remote-link-test--queue (delq req nm-remote-link-test--queue))
    (funcall (nth 3 req) (if code (cons code (cons text "")) (cons nil text)))
    req))

(defmacro nm-remote-link-test--with (&rest body)
  "Run BODY with a fresh replica, a scripted gateway and a temporary root."
  (declare (indent 0))
  `(let* ((nm-state--docs (make-hash-table :test #'equal))
          (nm-state--dirty nil) (nm-state--subs nil)
          (nm-shim--conns (make-hash-table :test #'equal))
          (nm-remote-link--cells (make-hash-table :test #'eq))
          (nm-remote-link-mux nil) (nm-remote-link--chan nil)
          (nm-remote-link--muxed (make-hash-table :test #'eq))
          (nm-op--inflight (make-hash-table :test #'equal))
          (nm-op--watched (make-hash-table :test #'equal))
          (nm-root (make-temp-file "nmpl" t))
          (nm-remote-link-url "https://gw.invalid/neomoon-gateway/")
          (nm-remote-link-key "k")
          (nm-transport 'remote)
          (nm-remote-link-request-function #'nm-remote-link-test--request)
          (nm-remote-link-test--queue nil))
     (unwind-protect (progn (nm-op-restore) ,@body)
       (nm-shim-disconnect "m")
       (delete-directory nm-root t))))

(defconst nm-remote-link-test--snap
  "{\"type\":\"snapshot\",\"epoch\":\"e1\",\"seq\":3,\"v\":1,\"state\":{\"session\":{\"v\":1},\"blocks\":[]}}\n")

(ert-deftest nm-remote-link-follows-with-the-cursor-and-applies-deltas ()
  (nm-remote-link-test--with
    (nm-shim-connect "m")
    (let ((req (nm-remote-link-test--answer 200 nm-remote-link-test--snap)))
      (should (equal (car req) "GET"))
      (should-not (string-match-p "since" (cadr req)))
      ;; every poll is a hello: it names the shim's own kinds and schema
      ;; the first snapshot of a session is asked for its newest turns only
      (should (string-suffix-p (format "&kinds=%s&schema=%d&window=3" (string-join (nm-shim-kinds) ",")
                                       nm-shim-schema)
                               (cadr req)))
      (should (string-match-p "\\`[a-z/?=&0-9.,]+\\'" (cadr req))))
    (should (eq (nm-get "ui/shim/m" 'state) 'live))
    (should (string-match-p "since=e1-3" (cadr (car nm-remote-link-test--queue))))
    (nm-remote-link-test--answer
     200 "{\"type\":\"delta\",\"seq\":4,\"op\":\"add\",\"path\":\"/blocks\",\"value\":{\"text\":\"hi\"}}\n")
    (should (equal (nm-get "session/m" 'blocks 0 'text) "hi"))
    (nm-remote-link-test--answer 204 "")
    (should (string-match-p "since=e1-4" (cadr (car nm-remote-link-test--queue))))))

(ert-deftest nm-remote-link-draws-the-newest-turns-first-then-fills-in ()
  "The first snapshot is windowed; the plain one follows and replaces it; a resume or a
document other than a session asks for no window."
  (nm-remote-link-test--with
    (let (later)
      (cl-letf (((symbol-function 'nm-defer) (lambda (fn &rest _) (push fn later))))
        (nm-shim-connect "m")
        (nm-shim-connect "tasks" nil "tasks")
        (let ((reqs (reverse nm-remote-link-test--queue)))
          (should (string-match-p "&window=3" (cadr (car reqs))))
          (should-not (string-match-p "window" (cadr (cadr reqs)))))
        (nm-remote-link-test--answer 200 nm-remote-link-test--snap)
        (nm-remote-link-test--answer 200 "{\"type\":\"snapshot\",\"epoch\":\"e2\",\"seq\":1,\"state\":{}}\n")
        (should (= (length later) 1))
        ;; the view is live on the newest turns; the older ones are asked for after a moment
        (should (eq (nm-get "ui/shim/m" 'state) 'live))
        (should (= (length later) 1))
        (funcall (car later))
        (let ((req (pop nm-remote-link-test--queue))) ; the newest: the plain snapshot's
          (should-not (string-match-p "since\\|window" (cadr req)))
          (funcall (nth 3 req)
                   (cons 200 (cons (replace-regexp-in-string
                                    "\"blocks\":\\[\\]" "\"blocks\":[{\"text\":\"old\"}]"
                                    nm-remote-link-test--snap)
                                   ""))))
        (should (equal (nm-get "session/m" 'blocks 0 'text) "old"))
        ;; the fill is asked once: a plain snapshot, with no window and no cursor
        (should-not (cl-find-if (lambda (r) (string-match-p "window" (cadr r)))
                                nm-remote-link-test--queue))))))

(ert-deftest nm-remote-link-a-say-is-posted-and-acked ()
  (nm-remote-link-test--with
    (nm-shim-connect "m")
    (nm-remote-link-test--answer 200 nm-remote-link-test--snap)
    (let ((id (nm-op-say "m" "héllo")))
      (should (nm-op-list "m"))
      (let ((req (nth 0 (last nm-remote-link-test--queue 2))))
        (should (equal (car req) "POST"))
        (should (string-match-p (regexp-quote id) (nth 2 req))))
      (nm-remote-link-test--answer 200 (format "{\"type\":\"ack\",\"id\":\"%s\",\"ok\":true}" id) "POST")
      (should-not (nm-op-list "m")))))

(ert-deftest nm-remote-link-a-refusal-shows-and-link-loss-keeps-the-say ()
  (nm-remote-link-test--with
    (nm-shim-connect "m")
    (nm-remote-link-test--answer 200 nm-remote-link-test--snap)
    (let ((id (nm-op-say "m" "one")))
      (nm-remote-link-test--answer
       200 (format "{\"type\":\"ack\",\"id\":\"%s\",\"ok\":false,\"error\":\"input disabled\"}" id) "POST")
      (should (equal (alist-get 'error (car (nm-op-list "m"))) "input disabled"))
      (nm-op-discard id))
    ;; the poll fails: the reason is state, and a say made now waits
    (nm-remote-link-test--answer nil "cannot connect to the gateway")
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
    (setq nm-remote-link-test--queue nil)
    (nm-shim-retry "m")
    (should (string-match-p "since=e1-3" (cadr (car nm-remote-link-test--queue))))))

(ert-deftest nm-remote-link-a-key-the-gateway-refuses-says-so ()
  (nm-remote-link-test--with
    (nm-shim-connect "m")
    (nm-remote-link-test--answer 401 "unknown device key")
    (should (eq (nm-get "ui/shim/m" 'state) 'down))
    (should (string-match-p "pair again" (nm-get "ui/shim/m" 'text)))))

(ert-deftest nm-remote-link-the-sentinel-takes-the-process-and-its-event ()
  ;; Emacs calls a sentinel with (PROC EVENT): a finished process is left alone
  (let ((proc (make-pipe-process :name "nm-remote-link-test" :noquery t)))
    (unwind-protect
        (progn (process-put proc 'done t)
               (should (nm-remote-link--step proc "open\n")))
      (delete-process proc))))

(ert-deftest nm-remote-link-a-real-request-reaches-a-server-and-brings-its-answer ()
  ;; the request itself, not the scripted queue: connect, send, read, parse
  (let* (got reply
         (server (make-network-process
                  :name "nm-remote-link-test-server" :server t :host "127.0.0.1" :service t
                  :family 'ipv4 :noquery t :coding 'binary
                  :filter (lambda (p s)
                            (setq got (concat got s))
                            (when (string-search "\r\n\r\n" got)
                              (process-send-string p "HTTP/1.0 200 OK\r\nX-Neomoon-Cursor: e1-1\r\n\r\nhello\n")
                              (delete-process p)))))
         (nm-remote-link-url (format "http://127.0.0.1:%d/neomoon-gateway/" (process-contact server :service)))
         (nm-remote-link-key "k"))
    (unwind-protect
        (progn
          (nm-remote-link--http "GET" "state/tasks?wait=0" nil 10 (lambda (r) (setq reply r)))
          (with-timeout (10 (ert-fail "no answer")) (while (not reply) (accept-process-output nil 0.05)))
          (should (eql (car reply) 200))
          (should (equal (cadr reply) "hello\n"))
          (should (string-match-p "\\`GET /neomoon-gateway/state/tasks\\?wait=0 HTTP/1.0\r\n" got))
          (should (string-match-p "X-Homun-Key: k\r\n" got)))
      (delete-process server))))

(ert-deftest nm-remote-link-follows-a-document-that-is-no-session ()
  (nm-remote-link-test--with
    (unwind-protect
        (progn
          (nm-shim-connect "tasks" nil "tasks")
          (let ((req (nm-remote-link-test--answer
                      200 "{\"type\":\"snapshot\",\"epoch\":\"d1\",\"seq\":0,\"v\":1,\"state\":{\"tasks\":{}}}\n")))
            (should (string-prefix-p "state/tasks?" (cadr req))))
          (should (eq (nm-get "ui/shim/tasks" 'state) 'live))
          (nm-remote-link-test--answer
           200 "{\"type\":\"delta\",\"seq\":1,\"op\":\"set\",\"path\":\"/tasks/t1\",\"value\":{\"id\":\"t1\"}}\n")
          (should (equal (nm-get "tasks" 'tasks 't1 'id) "t1"))
          (should (string-match-p "state/tasks.*since=d1-1" (cadr (car nm-remote-link-test--queue))))
          ;; no socket at the owner: the document is absent, with the reason as state
          (nm-remote-link-test--answer 404 "no such document")
          (should (eq (nm-get "ui/shim/tasks" 'state) 'absent))
          (should (string-match-p "no such document" (nm-get "ui/shim/tasks" 'text))))
      (nm-shim-disconnect "tasks"))))

(ert-deftest nm-remote-link-a-request-that-cannot-start-ends-in-down-not-in-silence ()
  ;; the network is gone when the poll is renewed: the loop must not die
  (nm-remote-link-test--with
    (nm-shim-connect "m")
    (let ((nm-remote-link-request-function
           (lambda (&rest _) (error "Network is unreachable"))))
      (nm-remote-link-test--answer 200 nm-remote-link-test--snap))
    (should (eq (nm-get "ui/shim/m" 'state) 'down))
    (should (string-match-p "unreachable" (nm-get "ui/shim/m" 'text)))
    ;; the link comes back: retry opens a poll from the cursor, a snapshot makes it live
    (setq nm-remote-link-test--queue nil)
    (nm-shim-retry "m")
    (should (string-match-p "since=e1-3" (cadr (car nm-remote-link-test--queue))))
    (nm-remote-link-test--answer 200 nm-remote-link-test--snap)
    (should (eq (nm-get "ui/shim/m" 'state) 'live))))

(ert-deftest nm-remote-link-a-wake-or-network-change-retries-at-once ()
  (nm-remote-link-test--with
    (nm-shim-connect "m")
    (nm-remote-link-test--answer nil "cannot connect")
    (should (eq (nm-get "ui/shim/m" 'state) 'down))
    (setq nm-remote-link-test--queue nil)
    (cl-letf (((symbol-function 'nm-defer) (lambda (fn &rest _) (funcall fn))))
      (nm-remote-link-nudge))
    (should (= 1 (length nm-remote-link-test--queue)))))

;;; The one channel

(defvar nm-remote-link-test--streams nil "The streams opened, newest first: (PATH ON-LINE ON-END).")

(defun nm-remote-link-test--stream (path on-line on-end)
  "A fake stream: remember it, the test plays the gateway."
  (push (list path on-line on-end) nm-remote-link-test--streams)
  #'ignore)

(defmacro nm-remote-link-test--mux (&rest body)
  "Run BODY with the channel on, a fake stream and a scripted request function."
  (declare (indent 0))
  `(nm-remote-link-test--with
     (let ((nm-remote-link-mux t) (nm-remote-link--mux-off nil) (nm-remote-link--roles :none)
           (nm-remote-link-stream-function #'nm-remote-link-test--stream)
           (nm-remote-link-test--streams nil) (nm-remote-link-push-functions nil))
       (unwind-protect (progn ,@body)
         (nm-shim-disconnect "tasks")
         (nm-sched-cancel 'nm-remote-link-mux-hello)
         (nm-sched-cancel 'nm-remote-link-mux-flush)))))

(defun nm-remote-link-test--down (&rest lines)
  "The gateway of the newest stream says LINES."
  (dolist (l lines) (funcall (nth 1 (car nm-remote-link-test--streams)) l)))

(defun nm-remote-link-test--frame (doc epoch seq line)
  "The gateway's frame of DOC carrying the owner's LINE."
  (format "{\"doc\":\"%s\",\"epoch\":\"%s\",\"seq\":%d,\"line\":%s}" doc epoch seq (string-trim line)))

(defun nm-remote-link-test--posted ()
  "The frames of the oldest unanswered POST to mux/up, decoded; the request is answered."
  (let ((req (car (last (seq-filter (lambda (r) (string-prefix-p "mux/up" (cadr r)))
                                    nm-remote-link-test--queue)))))
    (nm-remote-link-test--answer 200 "{\"ok\":true}" "POST")
    (alist-get 'frames (json-parse-string (nth 2 req) :object-type 'alist :array-type 'list))))

(ert-deftest nm-remote-link-mux-one-connection-carries-every-document ()
  (nm-remote-link-test--mux
    (nm-shim-connect "m")
    (nm-shim-connect "tasks" nil "tasks")
    (should (= 1 (length nm-remote-link-test--streams)))
    (should (equal (car (car nm-remote-link-test--streams)) "mux?caps=mux&v=1"))
    (should-not nm-remote-link-test--queue)       ; no poll of any document
    (nm-remote-link-test--down "{\"type\":\"hello\",\"mux\":1,\"sid\":\"s1\"}")
    (should (nm-remote-link-mux-p))
    (let ((frames (nm-remote-link-test--posted)))
      (should (equal (sort (mapcar (lambda (f) (alist-get 'doc f)) frames) #'string<)
                     '("session/m" "tasks")))
      (should (equal (alist-get 'k (car frames)) "sub"))
      (should (equal (alist-get 'kinds (car frames)) (string-join (nm-shim-kinds) ","))))
    (nm-remote-link-test--down
     (nm-remote-link-test--frame "session/m" "e1" 3 nm-remote-link-test--snap)
     (nm-remote-link-test--frame "tasks" "e9" 1
                                "{\"type\":\"snapshot\",\"epoch\":\"e9\",\"seq\":1,\"v\":1,\"state\":{\"tasks\":{}}}")
     (nm-remote-link-test--frame
      "session/m" "e1" 4
      "{\"type\":\"delta\",\"epoch\":\"e1\",\"seq\":4,\"op\":\"add\",\"path\":\"/blocks\",\"value\":{\"text\":\"hi\"}}"))
    (should (equal (nm-get "session/m" 'blocks 0 'text) "hi"))
    (should (eq (nm-get "ui/shim/m" 'state) 'live))
    (should (eq (nm-get "ui/shim/tasks" 'state) 'live))
    ;; an op is one frame on the channel and its ack comes back on the stream
    (let ((id (nm-op-say "m" "héllo")))
      (nm-remote-link--mux-flush)
      (let ((f (car (nm-remote-link-test--posted))))
        (should (equal (alist-get 'k f) "op"))
        (should (equal (alist-get 'id (alist-get 'body f)) id))
        (should (equal (alist-get 'role (alist-get 'body f)) "m")))
      (nm-remote-link-test--down (format "{\"type\":\"ack\",\"id\":\"%s\",\"ok\":true}" id))
      (should-not (nm-op-list "m")))
    ;; telemetry rides the channel too
    (nm-remote-link-act '((id . "a1") (kind . "telemetry")))
    (nm-remote-link--mux-flush)
    (should (equal (alist-get 'k (car (nm-remote-link-test--posted))) "act"))
    (should-not (seq-filter (lambda (r) (equal (car r) "GET")) nm-remote-link-test--queue))
    (should (= 1 (length nm-remote-link-test--streams)))))

(ert-deftest nm-remote-link-mux-resumes-each-document-from-its-cursor ()
  (nm-remote-link-test--mux
    (nm-shim-connect "m")
    (nm-remote-link-test--down "{\"type\":\"hello\",\"mux\":1,\"sid\":\"s1\"}"
                              (nm-remote-link-test--frame "session/m" "e1" 3 nm-remote-link-test--snap)
                              (nm-remote-link-test--frame
                               "session/m" "e1" 4
                               "{\"type\":\"delta\",\"epoch\":\"e1\",\"seq\":4,\"op\":\"add\",\"path\":\"/blocks\",\"value\":{\"text\":\"hi\"}}"))
    (nm-remote-link-test--posted)
    ;; the stream drops: the link shows down, and a wake opens it again at once
    (funcall (nth 2 (car nm-remote-link-test--streams)) nil "the gateway closed the channel")
    (should (eq (nm-get "ui/shim/m" 'state) 'down))
    (should-not nm-remote-link--chan)
    (nm-shim-retry "m")
    (should (= 2 (length nm-remote-link-test--streams)))
    (nm-remote-link-test--down "{\"type\":\"hello\",\"mux\":1,\"sid\":\"s2\"}")
    (let ((f (car (nm-remote-link-test--posted))))
      (should (equal (alist-get 'doc f) "session/m"))
      (should (equal (alist-get 'since f) "e1-4")))
    ;; the owner closing one document is a loss of that document only
    (nm-remote-link-test--down "{\"type\":\"lost\",\"doc\":\"session/m\",\"why\":\"the owner closed the connection\"}")
    (should (eq (nm-get "ui/shim/m" 'state) 'down))))

(ert-deftest nm-remote-link-mux-falls-back-to-the-poll-when-the-gateway-has-none ()
  (nm-remote-link-test--mux
    (nm-shim-connect "m")
    (funcall (nth 2 (car nm-remote-link-test--streams)) 404 "the gateway answered 404")
    (should nm-remote-link--mux-off)
    (should (eq (nm-get "ui/shim/m" 'state) 'down))
    (nm-shim-retry "m")
    (should (= 1 (length nm-remote-link-test--streams)))
    (should (string-prefix-p "state/session/m" (cadr (car nm-remote-link-test--queue))))
    (nm-remote-link-test--answer 200 nm-remote-link-test--snap)
    (should (eq (nm-get "ui/shim/m" 'state) 'live))
    ;; a wake forgets that the gateway had none
    (let ((defer (symbol-function 'nm-defer)))
      (cl-letf (((symbol-function 'nm-defer)
                 (lambda (fn &optional secs name)
                   (if (eq name 'nm-remote-link-nudge) (funcall fn) (funcall defer fn secs name)))))
        (nm-remote-link-nudge)))
    (should-not nm-remote-link--mux-off)
    (should (= 2 (length nm-remote-link-test--streams)))))

(ert-deftest nm-remote-link-mux-a-silent-gateway-is-a-gateway-without-a-channel ()
  (nm-remote-link-test--mux
    (nm-shim-connect "m")
    (nm-remote-link--mux-ended nm-remote-link--chan 'silent "no hello")
    (should nm-remote-link--mux-off)
    (nm-shim-retry "m")
    (should (string-prefix-p "state/session/m" (cadr (car nm-remote-link-test--queue))))))

(ert-deftest nm-remote-link-a-missing-document-is-absent-not-a-link-down ()
  (nm-remote-link-test--mux
    (nm-shim-connect "m")
    (nm-shim-connect "stage" nil "stage")
    (nm-remote-link-test--down "{\"type\":\"hello\",\"mux\":1,\"sid\":\"s1\"}"
                              (nm-remote-link-test--frame "session/m" "e1" 3 nm-remote-link-test--snap)
                              "{\"type\":\"lost\",\"doc\":\"stage\",\"why\":\"no such document\",\"absent\":true}")
    (should (eq (nm-get "ui/shim/stage" 'state) 'absent))
    (should (eq (nm-get "ui/shim/m" 'state) 'live))
    (should (nm-remote-link-mux-p))                       ; the channel is untouched
    (should-not (string-match-p "link" (nm-link-strip)))   ; nothing is said of the link
    ;; the same for the per-document poll of a gateway that answers 404
    (nm-shim-disconnect "m")
    (nm-shim-disconnect "stage")
    (let ((nm-remote-link-mux nil))
      (nm-shim-connect "stage" nil "stage")
      (nm-remote-link-test--answer 404 "no such document")
      (should (eq (nm-get "ui/shim/stage" 'state) 'absent))
      (should-not (string-match-p "link" (nm-link-strip))))
    ;; a lost one (owner refused) still is a link down
    (nm-shim-disconnect "stage")
    (nm-shim-connect "m")
    (nm-remote-link-test--down "{\"type\":\"hello\",\"mux\":1,\"sid\":\"s2\"}"
                              "{\"type\":\"lost\",\"doc\":\"session/m\",\"why\":\"x\",\"absent\":false}")
    (should (string-match-p "link down" (nm-link-strip)))))

(ert-deftest nm-remote-link-mux-pushes-roles-and-versions ()
  (nm-remote-link-test--mux
    (let (pushed)
      (add-hook 'nm-remote-link-push-functions (lambda (type v) (push (cons type v) pushed)))
      (nm-shim-connect "m")
      (nm-remote-link-test--down "{\"type\":\"hello\",\"mux\":1,\"sid\":\"s1\"}"
                                "{\"type\":\"roles\",\"roles\":[\"manager\",\"scout\"]}"
                                "{\"type\":\"bundle\",\"version\":\"abc\"}"
                                "{\"type\":\"upgrade\"}"
                                "{\"type\":\"check\"}"
                                "{\"type\":\"ping\"}")
      (should (equal (reverse pushed) '(("roles" "manager" "scout") ("bundle" . "abc") ("upgrade") ("check"))))
      ;; the roles ask of nm-remote is answered from the push, not by a request
      (let (got)
        (nm-remote-link--request "GET" "roles" nil 15 (lambda (r) (setq got r)))
        (should (equal (car got) 200))
        (should (equal (json-parse-string (cadr got) :object-type 'alist :array-type 'list)
                       '((roles "manager" "scout")))))
      (should-not (seq-filter (lambda (r) (equal (cadr r) "roles")) nm-remote-link-test--queue)))))

(ert-deftest nm-remote-link-timeout-is-re-armed ()
  "A line moves the stream's deadline: the first one does not stand."
  (let ((p (make-pipe-process :name "nm-remote-link-test" :noquery t)))
    (unwind-protect
        (progn
          (nm-remote-link--timeout p 20)
          (nm-remote-link--timeout p 45)
          (let ((timer (gethash (list 'nm-remote-link p) nm-sched--pending)))
            (should (> (float-time (time-subtract (timer--time timer) nil)) 30))))
      (nm-sched-cancel (list 'nm-remote-link p))
      (delete-process p))))

(ert-deftest nm-remote-link-stream-joins-lines-across-chunks ()
  "A line cut over several chunks arrives whole, once, in order."
  (let ((p (make-pipe-process :name "nm-remote-link-test" :noquery t)) got)
    (unwind-protect
        (progn
          (process-put p 'on-line (lambda (l) (push l got)))
          (dolist (s '("ab" "c" "d\nef" "" "g\n\nh"))
            (nm-remote-link--stream-lines p s))
          (should (equal (reverse got) '("abcd" "efg")))
          (nm-remote-link--stream-lines p "\n")
          (should (equal (car got) "h")))
      (delete-process p))))

(ert-deftest nm-remote-link-a-chunk-of-frames-flushes-once ()
  "Every document frame of one chunk is applied, then the replica flushes once."
  (let* ((p (make-pipe-process :name "nm-remote-link-test" :noquery t))
         (chan (nm-remote-link--chan-make :subs (make-hash-table :test #'equal)
                                          :acks (make-hash-table :test #'equal)))
         (conn (nm-shim--conn-make :role "m")) (fed 0) (flushes 0)
         (count-fed (lambda (&rest _) (cl-incf fed)))
         (count-flush (lambda () (cl-incf flushes))))
    (puthash "session/m" conn (nm-remote-link--chan-subs chan))
    (advice-add 'nm-shim--line :before count-fed)
    (advice-add 'nm-state-flush :before count-flush)
    (unwind-protect
        (progn
          (process-put p 'on-line (lambda (l) (nm-remote-link--mux-line chan l)))
          (nm-remote-link--stream-lines
           p (mapconcat (lambda (i) (format "{\"doc\":\"session/m\",\"epoch\":\"e\",\"seq\":%d,\"line\":{\"type\":\"notice\"}}\n" i))
                        '(1 2 3) ""))
          (should (= fed 3))
          (should (= flushes 1)))
      (advice-remove 'nm-shim--line count-fed)
      (advice-remove 'nm-state-flush count-flush)
      (delete-process p))))

(provide 'nm-remote-link-test)
;;; nm-remote-link-test.el ends here
