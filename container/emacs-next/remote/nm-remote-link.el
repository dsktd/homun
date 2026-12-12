;;; nm-remote-link.el --- The remote client's HTTP transport of nm-shim -*- lexical-binding: t -*-

;; A remote client (a phone, a laptop) follows a session through the gateway
;; instead of the socket (design/neomoon-next/PLAN.md, "The remote client").
;; The `remote' `nm-transport', registered at the end, is the pair of
;; functions `nm-shim' takes: OPEN starts a long poll of GET /state/<doc>?since=<epoch>-<seq>&wait=
;; (session/<role>, or a relayed document such as tasks and inbox), whose
;; lines go to `nm-shim-feed', and SEND turns the shim's writes into
;; requests: `hello' and `snapshot' restart the poll (with or without the
;; cursor), any other op is a POST /op whose ack is fed back as a line.  Every
;; poll is a hello at the owner, so each carries the shim's own list of kinds
;; and its schema (&kinds=...&schema=N), which the gateway passes on.  A
;; poll that fails calls `nm-shim-lost' with the reason, which the link
;; document, the strip and the compose header show (P4), and the shim opens
;; it again after its backoff (`nm-shim-retry': at once).  The request's own
;; callback drives the loop: no periodic job (P9).  Requests are HTTP/1.0 on a
;; process that trusts the pinned CA only; the device key is a header.
;; With `nm-remote-link-mux' (the default) none of that is per document: one
;; stream, `GET mux', carries every followed document, the roles, the bundle's
;; version and the acks, and `mux/up' takes the subscriptions, ops and telemetry
;; (see "The one channel" below, design/session-shim section 4).  A gateway
;; without it leaves the polls.
;; This file shares nothing with the old client (claude-remote*): its own
;; variables, its own state files.

;;; Code:

(require 'cl-lib)
(require 'nsm)
(require 'gnutls)
(require 'url-parse)
(require 'subr-x)
(require 'nm-sched)
(require 'nm-shim)
(require 'nm-transport)

;; The names before the rename (nm-phone-link-*): a client that updates in
;; place has them set, and an older boot sets them.  An alias made while the
;; new name is unbound hands its value over.
(defvaralias 'nm-phone-link-url 'nm-remote-link-url)
(defvaralias 'nm-phone-link-key 'nm-remote-link-key)
(defvaralias 'nm-phone-link-ca-file 'nm-remote-link-ca-file)

(defcustom nm-remote-link-url nil
  "The gateway's base URL, ending in /neomoon-gateway/."
  :type '(choice (const nil) string) :group 'nm)
(defvar nm-remote-link-key nil
  "This device's key, printed once by `neom open device add'.
Not a setting: the settings page must never show it.")
(defcustom nm-remote-link-ca-file nil
  "The proxy's root certificate, the only one trusted."
  :type '(choice (const nil) file) :group 'nm)
(defcustom nm-remote-link-wait 25 "Seconds the gateway holds a poll."
  :type 'integer :group 'nm)
(defcustom nm-remote-link-op-wait 20 "Seconds an op may take."
  :type 'integer :group 'nm)

(defvar nm-remote-link-request-function #'nm-remote-link--http
  "Called with (METHOD PATH BODY SECONDS CALLBACK); CALLBACK gets (CODE . TEXT).
CODE is nil when the request failed, and TEXT is then the reason.")

(defvar nm-remote-link--cells (make-hash-table :test #'eq)
  "For each open connection, (STOPPED . GENERATION) of its current poll.")
(defvar nm-remote-link--nsm nil "A scratch NSM settings file, made once.")

;;; HTTP

(defun nm-remote-link--strict (thunk)
  "Call THUNK trusting the pinned CA only, with no prompt and no saved exception."
  (unless (and nm-remote-link--nsm (file-exists-p nm-remote-link--nsm))
    (setq nm-remote-link--nsm (make-temp-file "nm-nsm")))
  (let ((gnutls-trustfiles (and nm-remote-link-ca-file
                                (list (expand-file-name nm-remote-link-ca-file))))
        (gnutls-verify-error t) (network-security-level 'high)
        (nsm-noninteractive t) (nsm-settings-file nm-remote-link--nsm)
        (nsm-permanent-host-settings nil) (nsm-temporary-host-settings nil))
    (funcall thunk)))

(defun nm-remote-link--done (proc reply)
  "Finish PROC once: close it and hand REPLY, (CODE . TEXT), to its callback."
  (unless (process-get proc 'done)
    (process-put proc 'done t)
    (nm-sched-cancel (list 'nm-remote-link proc))
    (set-process-sentinel proc #'ignore)
    (delete-process proc)
    (funcall (process-get proc 'callback) reply)))

(defun nm-remote-link--parse (proc)
  "The reply PROC got: (CODE . BODY and HEADER as a cons), or (nil . REASON)."
  (let ((text (apply #'concat (nreverse (process-get proc 'chunks)))))
    (if (string-match "\\`HTTP/[0-9.]+ \\([0-9]+\\)[^\n]*\n\\(?:.*\n\\)*?\r?\n" text)
        (let ((head (match-string 0 text)) (code (string-to-number (match-string 1 text))))
          (cons code (cons (decode-coding-string (substring text (match-end 0)) 'utf-8)
                           head)))
      (cons nil (if (process-get proc 'sent) "the gateway closed the connection"
                  "cannot connect to the gateway (network, or pair again if the CA changed)")))))

(defun nm-remote-link--step (proc &optional _event)
  "The sentinel of PROC: when open check the peer and send, when closed parse."
  (cond ((process-get proc 'done))
        ((eq (process-status proc) 'open)
         (unless (process-get proc 'sent)
           (if (not (or (not (process-get proc 'tls))
                        (nm-remote-link--strict
                         (lambda () (nsm-verify-connection proc (process-get proc 'host)
                                                           (process-get proc 'port))))))
               (nm-remote-link--done
                proc (cons nil "TLS check failed: the certificate does not match the pinned CA; pair again"))
             (process-put proc 'sent t)
             (process-send-string proc (process-get proc 'request)))))
        ((not (process-live-p proc))
         (nm-remote-link--done proc (nm-remote-link--parse proc)))))

(defun nm-remote-link--chunks (p s)
  "The filter of a request: keep S, what P received, for `nm-remote-link--parse'."
  (process-put p 'chunks (cons s (process-get p 'chunks))))

(defun nm-remote-link--connect (method path body filter callback)
  "Open a request METHOD PATH (and BODY) to the gateway; return its process.
FILTER takes the bytes the process receives, CALLBACK the final reply."
  (let* ((u (url-generic-parse-url nm-remote-link-url)) (host (url-host u))
         (tls (equal (url-type u) "https"))
         (head (format "%s %s%s HTTP/1.0\r\nHost: %s\r\nX-Homun-Key: %s\r\n%s\r\n"
                       method (file-name-as-directory (url-filename u)) path host
                       nm-remote-link-key
                       (if body (format "Content-Length: %d\r\n" (length body)) "")))
         (proc (nm-remote-link--strict
                (lambda ()
                  (make-network-process
                   :name "nm-remote-link" :host host :service (url-port u)
                   :nowait t :noquery t :coding 'binary
                   :filter filter
                   :sentinel #'nm-remote-link--step
                   :tls-parameters
                   (and tls (cons 'gnutls-x509pki
                                  (gnutls-boot-parameters
                                   :type 'gnutls-x509pki :hostname (puny-encode-domain host)))))))))
    (process-put proc 'host host)
    (process-put proc 'port (url-port u))
    (process-put proc 'tls tls)
    (process-put proc 'callback callback)
    (process-put proc 'request (concat (encode-coding-string head 'utf-8) body))
    proc))

(defun nm-remote-link--timeout (proc seconds)
  "Fail PROC's request when SECONDS pass without it finishing (or being re-armed)."
  ;; a named job is queued once: drop the old one, or a stream's first
  ;; deadline would stand and end it however lively it is
  (nm-sched-cancel (list 'nm-remote-link proc))
  (nm-defer (lambda () (nm-remote-link--done
                        proc (cons nil (if (process-get proc 'sent) "the gateway did not answer in time"
                                         "cannot connect to the gateway (TLS or network)"))))
            seconds (list 'nm-remote-link proc)))

(defun nm-remote-link--http (method path body seconds callback)
  "Send METHOD PATH (and BODY) to the gateway.
SECONDS and CALLBACK are as for `nm-remote-link-request-function'."
  (nm-remote-link--timeout
   (nm-remote-link--connect method path body #'nm-remote-link--chunks callback) seconds))

;;; A stream

(defcustom nm-remote-link-mux t
  "Non-nil follows every document through one channel, `GET mux'.
The gateway then pushes the documents, the roles that run, the bundle's
version and the acks of ops down one connection, and the client posts its
subscriptions, ops and telemetry to `mux/up'.  A gateway without it, or nil
here, leaves the per-document long polls."
  :type 'boolean :group 'nm)
(defcustom nm-remote-link-mux-idle 45
  "Seconds without a line before the channel is dropped.
The gateway pings every 15."
  :type 'integer :group 'nm)
(defvar nm-remote-link-mux-retry 600
  "Seconds after a gateway without a channel before the client asks again.
A wake or a network change asks at once.")

(defvar nm-remote-link-stream-function #'nm-remote-link--stream
  "Called with (PATH ON-LINE ON-END): GET PATH and keep the connection.
ON-LINE gets each line of a 200 body, ON-END (CODE WHY) the end: CODE is the
HTTP status when there was an answer, else nil.  It returns a function that
closes the stream without calling ON-END.")

(defvar nm-remote-link--batch nil
  "Non-nil while a chunk's lines are handed on; `fed' once one awaits a flush.")

(defun nm-remote-link--stream-lines (p s)
  "Hand ON-LINE of P each whole line in what it has so far plus S.
A chunk without a newline is only kept: a long line is joined once."
  (if (not (string-search "\n" s))
      (process-put p 'buf (cons s (process-get p 'buf)))
    (let ((parts (split-string (apply #'concat (nreverse (cons s (process-get p 'buf))))
                               "\n")))
      (process-put p 'buf (list (car (last parts))))
      (let ((nm-remote-link--batch t))
        (dolist (l (butlast parts))
          (unless (string-empty-p l)
            (funcall (process-get p 'on-line) (decode-coding-string l 'utf-8))))
        (when (eq nm-remote-link--batch 'fed) (nm-state-flush))))))

(defun nm-remote-link--stream-filter (p s)
  "The filter of a stream: read the status line once, then lines of a 200."
  (if (process-get p 'code)
      (when (eql (process-get p 'code) 200) (nm-remote-link--stream-lines p s))
    (let* ((acc (concat (process-get p 'head) s))
           (code (and (string-match "\\`HTTP/[0-9.]+ \\([0-9]+\\)" acc)
                      (string-to-number (match-string 1 acc))))
           (end (string-match "\r?\n\r?\n" acc))
           (from (and end (match-end 0))))
      (if (null end) (process-put p 'head acc)
        (process-put p 'code (or code 0))
        (process-put p 'head nil)
        (when (eql code 200) (nm-remote-link--stream-lines p (substring acc from))))))
  (when (and (not (process-get p 'done)) (eql (process-get p 'code) 200))
    (nm-remote-link--timeout p nm-remote-link-mux-idle)))

(defun nm-remote-link--stream (path on-line on-end)
  "The default `nm-remote-link-stream-function': a GET kept open."
  (let (proc)
    (setq proc (nm-remote-link--connect
                "GET" path nil #'nm-remote-link--stream-filter
                (lambda (reply)
                  (let ((code (process-get proc 'code)))
                    (funcall on-end (and code (> code 0) code)
                             (cond ((null code) (cdr reply))
                                   ((eql code 200) "the gateway closed the channel")
                                   (t (format "the gateway answered %s" code))))))))
    (process-put proc 'on-line on-line)
    (nm-remote-link--timeout proc 20)
    (lambda ()
      (unless (process-get proc 'done)
        (process-put proc 'done t)
        (nm-sched-cancel (list 'nm-remote-link proc))
        (set-process-sentinel proc #'ignore)
        (delete-process proc)))))

;;; The one channel
;;
;; With `nm-remote-link-mux' every connection the shim opens is a subscription
;; on one stream instead of a poll of its own.  The gateway's first line is
;; its hello with the id of the channel; what the client says goes to
;; `mux/up?s=ID' in batches.  A subscription carries the cursor the replica
;; holds, so a channel that ends is a resume for each document: the shim's own
;; backoff (1 to 30 s) opens every connection again and the first one opens the
;; stream.  A gateway that answers 400 or 404, or says nothing in 15 s (a proxy
;; that holds the stream back), is followed per document as before.

(cl-defstruct (nm-remote-link--chan (:constructor nm-remote-link--chan-make))
  closer sid subs acks queue)

(defvar nm-remote-link--chan nil "The open channel, or nil.")
(defvar nm-remote-link--muxed (make-hash-table :test #'eq)
  "The connections that are subscriptions of the channel.")
(defvar nm-remote-link--mux-off nil "When the gateway turned out to have no channel, or nil.")
(defvar nm-remote-link--roles :none "The roles the gateway last pushed.")
(defvar nm-remote-link-push-functions nil
  "Called with (TYPE VALUE) for what the gateway pushes beside documents.
TYPE is \"roles\" (a list of names), \"bundle\" (the version), \"upgrade\" or
\"check\" (nil).")

(defun nm-remote-link-mux-p ()
  "Non-nil while the channel is up."
  (and nm-remote-link--chan (nm-remote-link--chan-sid nm-remote-link--chan) t))

(defun nm-remote-link--mux-usable-p ()
  "Non-nil when connections should subscribe on the channel."
  (and nm-remote-link-mux
       (or (null nm-remote-link--mux-off)
           (> (- (float-time) nm-remote-link--mux-off) nm-remote-link-mux-retry))))

(defun nm-remote-link--mux-flush ()
  "Post the queued frames in one request."
  (let ((chan nm-remote-link--chan))
    (when (and chan (nm-remote-link--chan-sid chan) (nm-remote-link--chan-queue chan))
      (let ((frames (nreverse (nm-remote-link--chan-queue chan))))
        (setf (nm-remote-link--chan-queue chan) nil)
        (nm-remote-link--request
         "POST" (format "mux/up?s=%s" (nm-remote-link--chan-sid chan))
         (json-serialize `((frames . ,(vconcat frames)))) nm-remote-link-op-wait
         (lambda (reply)
           (unless (eql (car reply) 200)
             (nm-remote-link--mux-ended
              chan nil (if (car reply) (format "the gateway answered %s to the channel" (car reply))
                         (cdr reply))))))))))

(defun nm-remote-link--mux-queue (frame)
  "Say FRAME to the gateway with the others of this moment."
  (when nm-remote-link--chan
    (push frame (nm-remote-link--chan-queue nm-remote-link--chan))
    (when (nm-remote-link--chan-sid nm-remote-link--chan)
      (nm-defer #'nm-remote-link--mux-flush 0.02 'nm-remote-link-mux-flush))))

(defconst nm-remote-link--doc-re
  "\\`{\"doc\":\"\\([^\"]+\\)\",\"epoch\":\"[^\"]*\",\"seq\":[0-9]+,\"line\":"
  "The head of a document's frame; the owner's line is the rest but the last brace.")

(defun nm-remote-link--mux-line (chan line)
  "Take LINE, one frame of the gateway, for CHAN."
  (if (string-match nm-remote-link--doc-re line)
      (let ((conn (gethash (match-string 1 line) (nm-remote-link--chan-subs chan)))
            (from (match-end 0)))
        (when conn
          (let ((owner (substring line from (1- (length line)))))
            (cond ((not nm-remote-link--batch) (nm-shim-feed conn (concat owner "\n")))
                  ((nm-shim--conn-off conn))
                  ;; the chunk's end flushes once for all its frames
                  (t (nm-shim--line conn owner) (setq nm-remote-link--batch 'fed))))))
    (let* ((msg (condition-case nil (nm-shim--decode line) (error nil)))
           (type (and (consp msg) (alist-get 'type msg))))
      (pcase type
        ("hello" (setf (nm-remote-link--chan-sid chan) (alist-get 'sid msg))
         (nm-sched-cancel 'nm-remote-link-mux-hello)
         (nm-remote-link--mux-flush))
        ("ack" (let ((conn (gethash (alist-get 'id msg) (nm-remote-link--chan-acks chan))))
                 (remhash (alist-get 'id msg) (nm-remote-link--chan-acks chan))
                 (when conn (nm-shim-feed conn (concat line "\n")))))
        ("lost" (let ((conn (gethash (alist-get 'doc msg) (nm-remote-link--chan-subs chan))))
                  (when conn
                    (let ((why (or (alist-get 'why msg) "the owner closed")))
                      ;; a document with no owner is its own state; the link is fine
                      (if (eq (alist-get 'absent msg) t)
                          (nm-shim-absent conn why)
                        (nm-shim-lost conn why))))))
        ("roles" (setq nm-remote-link--roles (alist-get 'roles msg))
         (run-hook-with-args 'nm-remote-link-push-functions "roles" nm-remote-link--roles))
        ((or "bundle" "upgrade" "check")
         (run-hook-with-args 'nm-remote-link-push-functions type (alist-get 'version msg)))))))

(defun nm-remote-link--mux-ended (chan code why)
  "CHAN is over: CODE its HTTP status or nil, WHY the reason.
A gateway without a channel (or one that holds it back) sends the
connections to their per-document polls; any other end is a loss for each,
which the shim answers with its backoff and a resume."
  (when (eq chan nm-remote-link--chan)
    (setq nm-remote-link--chan nil)
    (nm-sched-cancel 'nm-remote-link-mux-hello)
    (nm-sched-cancel 'nm-remote-link-mux-flush)
    (when (nm-remote-link--chan-closer chan) (funcall (nm-remote-link--chan-closer chan)))
    (let ((conns (hash-table-keys nm-remote-link--muxed))
          (none (or (memq code '(400 404 405 501)) (eq code 'silent))))
      (when none (setq nm-remote-link--mux-off (float-time)))
      (dolist (conn conns)
        (nm-shim-lost conn (cond (none "no channel on the gateway: following each document")
                                 ((memq code '(401 403)) (nm-remote-link--reason code ""))
                                 (t (or why "the channel to the gateway closed"))))))))

(defun nm-remote-link--mux-ensure ()
  "Open the channel unless it is open."
  (unless nm-remote-link--chan
    (let ((chan (nm-remote-link--chan-make :subs (make-hash-table :test #'equal)
                                          :acks (make-hash-table :test #'equal))))
      (setq nm-remote-link--chan chan)
      (nm-defer (lambda () (nm-remote-link--mux-ended chan 'silent "no hello"))
                15 'nm-remote-link-mux-hello)
      (condition-case err
          (setf (nm-remote-link--chan-closer chan)
                (funcall nm-remote-link-stream-function "mux?caps=mux&v=1"
                         (lambda (line) (when (eq chan nm-remote-link--chan)
                                          (nm-remote-link--mux-line chan line)))
                         (lambda (code why) (nm-remote-link--mux-ended chan code why))))
        (error (let ((why (error-message-string err)))
                 (nm-defer (lambda () (nm-remote-link--mux-ended chan nil why)))))))))

(defun nm-remote-link--mux-reset ()
  "Drop the channel without a word, and forget that the gateway had none."
  (setq nm-remote-link--mux-off nil)
  (when-let* ((chan nm-remote-link--chan))
    (setq nm-remote-link--chan nil)
    (nm-sched-cancel 'nm-remote-link-mux-hello)
    (nm-sched-cancel 'nm-remote-link-mux-flush)
    (when (nm-remote-link--chan-closer chan) (funcall (nm-remote-link--chan-closer chan)))))

(defun nm-remote-link--mux-forget (conn)
  "CONN no longer follows: leave its document and its ops' acks."
  (when (gethash conn nm-remote-link--muxed)
    (remhash conn nm-remote-link--muxed)
    (when-let* ((chan nm-remote-link--chan))
      (maphash (lambda (doc c)
                 (when (eq c conn)
                   (remhash doc (nm-remote-link--chan-subs chan))
                   (nm-remote-link--mux-queue `((k . "unsub") (doc . ,doc)))))
               (nm-remote-link--chan-subs chan))
      (maphash (lambda (id c) (when (eq c conn) (remhash id (nm-remote-link--chan-acks chan))))
               (nm-remote-link--chan-acks chan)))))

(defun nm-remote-link--mux-send (conn op)
  "Say OP of CONN on the channel: hello and snapshot subscribe, an op is posted."
  (when-let* ((chan nm-remote-link--chan))
    (let ((name (alist-get 'op op)) (doc (nm-shim--key conn)))
      (if (member name '("hello" "snapshot"))
          (let ((since (and (equal name "hello") (alist-get 'since op)))
                (window (alist-get 'window op)))
            (puthash doc conn (nm-remote-link--chan-subs chan))
            (nm-remote-link--mux-queue
             `((k . "sub") (doc . ,doc) (kinds . ,(string-join (nm-shim-kinds) ","))
               (schema . ,nm-shim-schema) ,@(and since `((since . ,since)))
               ,@(and window `((window . ,window))))))
        (puthash (alist-get 'id op) conn (nm-remote-link--chan-acks chan))
        (nm-remote-link--mux-queue
         `((k . "op") (body . ((role . ,(nm-shim--conn-role conn)) ,@op))))))))

(defun nm-remote-link-act (action)
  "Send ACTION, an alist the gateway's /act takes, on the channel or by POST."
  (if (nm-remote-link-mux-p)
      (nm-remote-link--mux-queue `((k . "act") (body . ,action)))
    (nm-remote-link--request "POST" "act" (json-serialize action) 20 #'ignore)))

;;; Waking up

(defvar nm-remote-link--signals nil "The D-Bus registrations of `nm-remote-link-watch-network'.")

(defun nm-remote-link-nudge (&rest _)
  "Open every link again now (the laptop woke, or the network changed).
Several signals in a second make one retry.  The channel is dropped first:
after a sleep it cannot be told from a live one."
  (nm-defer (lambda () (nm-remote-link--mux-reset)
              (dolist (role (hash-table-keys nm-shim--conns))
                (nm-shim-retry role)))
            1 'nm-remote-link-nudge))

(defun nm-remote-link-watch-network ()
  "Retry at once on resume from sleep and on a network change (D-Bus).
Nothing is polled: the system bus calls `nm-remote-link-nudge'."
  (when (and (null nm-remote-link--signals) (fboundp 'dbus-register-signal)
             (not (eq system-type 'android)))
    (ignore-errors
      (push (dbus-register-signal :system "org.freedesktop.login1"
                                  "/org/freedesktop/login1"
                                  "org.freedesktop.login1.Manager" "PrepareForSleep"
                                  (lambda (going) (unless going (nm-remote-link-nudge))))
            nm-remote-link--signals)
      (push (dbus-register-signal :system "org.freedesktop.NetworkManager"
                                  "/org/freedesktop/NetworkManager"
                                  "org.freedesktop.NetworkManager" "StateChanged"
                                  (lambda (state) (when (>= state 50) (nm-remote-link-nudge))))
            nm-remote-link--signals))))

;;; The transport

(defun nm-remote-link--live-p (conn gen)
  "Non-nil while the poll numbered GEN is the current one of CONN."
  (let ((cell (gethash conn nm-remote-link--cells)))
    (and cell (not (car cell)) (= gen (cdr cell)))))

(defun nm-remote-link--reason (code text)
  "Why the gateway's answer CODE with TEXT ends a poll."
  (pcase code
    ((or 401 403) "the gateway refuses this device key; pair again")
    ((or 404 503) "the owner does not answer (it is down)")
    (_ (format "the gateway answered %s %s" code (string-trim (substring text 0 (min 80 (length text))))))))

(defun nm-remote-link--request (method path body seconds callback)
  "Call the request function; a request that cannot even start fails CALLBACK.
Without this a network that is down when a poll is renewed would signal
inside the previous poll's callback and end the loop for good."
  (if (and (equal method "GET") (equal path "roles") (listp nm-remote-link--roles)
           (nm-remote-link-mux-p))
      ;; the channel already pushes the roles: no request of their own
      (funcall callback (cons 200 (cons (json-serialize `((roles . ,(vconcat nm-remote-link--roles))))
                                        "")))
    (condition-case err
        (funcall nm-remote-link-request-function method path body seconds callback)
      (error (funcall callback (cons nil (error-message-string err)))))))

(defun nm-remote-link--poll (conn gen since &optional window)
  "Ask for the lines after SINCE (nil: a snapshot, of WINDOW turns if given).
GEN says which poll this is."
  (nm-remote-link--request "GET"
           (format "state/%s?wait=%d%s&kinds=%s&schema=%d%s" (nm-shim--key conn)
                   nm-remote-link-wait (if since (concat "&since=" since) "")
                   (string-join (nm-shim-kinds) ",") nm-shim-schema
                   (if window (format "&window=%d" window) ""))
           nil (+ nm-remote-link-wait 15)
           (lambda (reply)
             (when (nm-remote-link--live-p conn gen)
               (nm-remote-link--polled conn gen reply)))))

(defun nm-remote-link--polled (conn gen reply)
  "Take REPLY of the poll GEN of CONN: feed it and ask again, or give up."
  (let ((code (car reply)) (text (if (consp (cdr reply)) (cadr reply) (cdr reply))))
    (cond ((null code) (nm-shim-lost conn text))
          ((memq code '(200 204 502))
           (when (= code 200) (nm-shim-feed conn text))
           (cond ((= code 502) (nm-shim-lost conn "the owner reported an error"))
                 ((nm-remote-link--live-p conn gen)
                  (let ((meta (nm-state-meta (nm-shim--key conn))))
                    (nm-remote-link--poll
                     conn gen (and (plist-get meta :epoch)
                                   (format "%s-%d" (plist-get meta :epoch) (plist-get meta :seq))))))))
          ((= code 404) (nm-shim-absent conn "the gateway has no such document (yet)"))
          (t (nm-shim-lost conn (nm-remote-link--reason code text))))))

(defun nm-remote-link--ack (conn id ok error)
  "Hand the shim the ack of op ID, as the owner would write it."
  (nm-shim-feed conn (concat (json-serialize `((type . "ack") (id . ,id) (ok . ,(or ok :false))
                                                 ,@(and error `((error . ,error)))))
                             "\n")))

(defun nm-remote-link--post (conn op)
  "POST OP for CONN's role; its ack, or a reason, goes to the shim."
  (let ((id (alist-get 'id op)))
    (nm-remote-link--request "POST" "op"
             (json-serialize (cons (cons 'role (nm-shim--conn-role conn)) op))
             nm-remote-link-op-wait
             (lambda (reply)
               (let* ((code (car reply)) (text (if (consp (cdr reply)) (cadr reply) (cdr reply)))
                      (ack (and code (ignore-errors (nm-shim--decode text)))))
                 (cond ((null code) (nm-shim-lost conn text))
                       ((equal (alist-get 'type ack) "ack") (nm-shim-feed conn (concat text "\n")))
                       ((>= code 500) (nm-remote-link--ack conn id nil "disconnected"))
                       (t (nm-remote-link--ack conn id nil (nm-remote-link--reason code text)))))))))

(defun nm-remote-link--send (conn op)
  "The shim's SEND: restart the poll for `hello' and `snapshot', else POST OP."
  (let ((cell (gethash conn nm-remote-link--cells)) (name (alist-get 'op op)))
    (when cell
      (cond ((gethash conn nm-remote-link--muxed) (nm-remote-link--mux-send conn op))
            ((member name '("hello" "snapshot"))
             (nm-remote-link--poll conn (cl-incf (cdr cell))
                                  (and (equal name "hello") (alist-get 'since op))
                                  (alist-get 'window op)))
            (t (nm-remote-link--post conn op))))))

(defun nm-remote-link--open (conn)
  "The shim's OPEN: a cell for CONN, and the function that stops it."
  (let ((cell (cons nil 0)))
    (puthash conn cell nm-remote-link--cells)
    (nm-remote-link-watch-network)
    (when (nm-remote-link--mux-usable-p)
      (puthash conn t nm-remote-link--muxed)
      (nm-remote-link--mux-ensure))
    (lambda ()
      (setcar cell t)
      (remhash conn nm-remote-link--cells)
      (nm-remote-link--mux-forget conn))))

(nm-transport-register 'remote #'nm-remote-link--open #'nm-remote-link--send)

(provide 'nm-remote-link)
;;; nm-remote-link.el ends here
