;;; nm-phone-link.el --- The remote client's HTTP transport of nm-shim -*- lexical-binding: t -*-

;; A remote client (a phone, a laptop) follows a session through the gateway
;; instead of the socket (design/neomoon-next/PLAN.md, "The remote client").
;; `nm-phone-link-transport' is the pair of functions `nm-shim' takes: OPEN
;; starts a long poll of GET /state/<doc>?since=<epoch>-<seq>&wait=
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

(defcustom nm-phone-link-url nil
  "The gateway's base URL, ending in /neomoon-gateway/."
  :type '(choice (const nil) string) :group 'nm)
(defvar nm-phone-link-key nil
  "This device's key, printed once by `neom open device add'.
Not a setting: the settings page must never show it.")
(defcustom nm-phone-link-ca-file nil
  "The proxy's root certificate, the only one trusted."
  :type '(choice (const nil) file) :group 'nm)
(defcustom nm-phone-link-wait 25 "Seconds the gateway holds a poll."
  :type 'integer :group 'nm)
(defcustom nm-phone-link-op-wait 20 "Seconds an op may take."
  :type 'integer :group 'nm)

(defvar nm-phone-link-request-function #'nm-phone-link--http
  "Called with (METHOD PATH BODY SECONDS CALLBACK); CALLBACK gets (CODE . TEXT).
CODE is nil when the request failed, and TEXT is then the reason.")

(defvar nm-phone-link--cells (make-hash-table :test #'eq)
  "For each open connection, (STOPPED . GENERATION) of its current poll.")
(defvar nm-phone-link--nsm nil "A scratch NSM settings file, made once.")

;;; HTTP

(defun nm-phone-link--strict (thunk)
  "Call THUNK trusting the pinned CA only, with no prompt and no saved exception."
  (unless (and nm-phone-link--nsm (file-exists-p nm-phone-link--nsm))
    (setq nm-phone-link--nsm (make-temp-file "nm-nsm")))
  (let ((gnutls-trustfiles (and nm-phone-link-ca-file
                                (list (expand-file-name nm-phone-link-ca-file))))
        (gnutls-verify-error t) (network-security-level 'high)
        (nsm-noninteractive t) (nsm-settings-file nm-phone-link--nsm)
        (nsm-permanent-host-settings nil) (nsm-temporary-host-settings nil))
    (funcall thunk)))

(defun nm-phone-link--done (proc reply)
  "Finish PROC once: close it and hand REPLY, (CODE . TEXT), to its callback."
  (unless (process-get proc 'done)
    (process-put proc 'done t)
    (nm-sched-cancel (list 'nm-phone-link proc))
    (set-process-sentinel proc #'ignore)
    (delete-process proc)
    (funcall (process-get proc 'callback) reply)))

(defun nm-phone-link--parse (proc)
  "The reply PROC got: (CODE . BODY and HEADER as a cons), or (nil . REASON)."
  (let ((text (apply #'concat (nreverse (process-get proc 'chunks)))))
    (if (string-match "\\`HTTP/[0-9.]+ \\([0-9]+\\)[^\n]*\n\\(?:.*\n\\)*?\r?\n" text)
        (let ((head (match-string 0 text)) (code (string-to-number (match-string 1 text))))
          (cons code (cons (decode-coding-string (substring text (match-end 0)) 'utf-8)
                           head)))
      (cons nil (if (process-get proc 'sent) "the gateway closed the connection"
                  "cannot connect to the gateway (network, or pair again if the CA changed)")))))

(defun nm-phone-link--step (proc &optional _event)
  "The sentinel of PROC: when open check the peer and send, when closed parse."
  (cond ((process-get proc 'done))
        ((eq (process-status proc) 'open)
         (unless (process-get proc 'sent)
           (if (not (or (not (process-get proc 'tls))
                        (nm-phone-link--strict
                         (lambda () (nsm-verify-connection proc (process-get proc 'host)
                                                           (process-get proc 'port))))))
               (nm-phone-link--done
                proc (cons nil "TLS check failed: the certificate does not match the pinned CA; pair again"))
             (process-put proc 'sent t)
             (process-send-string proc (process-get proc 'request)))))
        ((not (process-live-p proc))
         (nm-phone-link--done proc (nm-phone-link--parse proc)))))

(defun nm-phone-link--http (method path body seconds callback)
  "Send METHOD PATH (and BODY) to the gateway.
SECONDS and CALLBACK are as for `nm-phone-link-request-function'."
  (let* ((u (url-generic-parse-url nm-phone-link-url)) (host (url-host u))
         (tls (equal (url-type u) "https"))
         (head (format "%s %s%s HTTP/1.0\r\nHost: %s\r\nX-Homun-Key: %s\r\n%s\r\n"
                       method (file-name-as-directory (url-filename u)) path host
                       nm-phone-link-key
                       (if body (format "Content-Length: %d\r\n" (length body)) "")))
         (proc (nm-phone-link--strict
                (lambda ()
                  (make-network-process
                   :name "nm-phone-link" :host host :service (url-port u)
                   :nowait t :noquery t :coding 'binary
                   :filter (lambda (p s) (process-put p 'chunks (cons s (process-get p 'chunks))))
                   :sentinel #'nm-phone-link--step
                   :tls-parameters
                   (and tls (cons 'gnutls-x509pki
                                  (gnutls-boot-parameters
                                   :type 'gnutls-x509pki :hostname (puny-encode-domain host)))))))))
    (process-put proc 'host host)
    (process-put proc 'port (url-port u))
    (process-put proc 'tls tls)
    (process-put proc 'callback callback)
    (process-put proc 'request (concat (encode-coding-string head 'utf-8) body))
    (nm-defer (lambda () (nm-phone-link--done
                          proc (cons nil (if (process-get proc 'sent) "the gateway did not answer in time"
                                           "cannot connect to the gateway (TLS or network)"))))
              seconds (list 'nm-phone-link proc))))

;;; The transport

(defun nm-phone-link--live-p (conn gen)
  "Non-nil while the poll numbered GEN is the current one of CONN."
  (let ((cell (gethash conn nm-phone-link--cells)))
    (and cell (not (car cell)) (= gen (cdr cell)))))

(defun nm-phone-link--reason (code text)
  "Why the gateway's answer CODE with TEXT ends a poll."
  (pcase code
    ((or 401 403) "the gateway refuses this device key; pair again")
    ((or 404 503) "the owner does not answer (it is down)")
    (_ (format "the gateway answered %s %s" code (string-trim (substring text 0 (min 80 (length text))))))))

(defun nm-phone-link--poll (conn gen since)
  "Ask for the lines after SINCE (nil: a snapshot); GEN says which poll this is."
  (funcall nm-phone-link-request-function "GET"
           (format "state/%s?wait=%d%s&kinds=%s&schema=%d" (nm-shim--key conn)
                   nm-phone-link-wait (if since (concat "&since=" since) "")
                   (string-join (nm-shim-kinds) ",") nm-shim-schema)
           nil (+ nm-phone-link-wait 15)
           (lambda (reply)
             (when (nm-phone-link--live-p conn gen)
               (nm-phone-link--polled conn gen reply)))))

(defun nm-phone-link--polled (conn gen reply)
  "Take REPLY of the poll GEN of CONN: feed it and ask again, or give up."
  (let ((code (car reply)) (text (if (consp (cdr reply)) (cadr reply) (cdr reply))))
    (cond ((null code) (nm-shim-lost conn text))
          ((memq code '(200 204 502))
           (when (= code 200) (nm-shim-feed conn text))
           (cond ((= code 502) (nm-shim-lost conn "the owner reported an error"))
                 ((nm-phone-link--live-p conn gen)
                  (let ((meta (nm-state-meta (nm-shim--key conn))))
                    (nm-phone-link--poll
                     conn gen (and (plist-get meta :epoch)
                                   (format "%s-%d" (plist-get meta :epoch) (plist-get meta :seq))))))))
          (t (nm-shim-lost conn (nm-phone-link--reason code text))))))

(defun nm-phone-link--ack (conn id ok error)
  "Hand the shim the ack of op ID, as the owner would write it."
  (nm-shim-feed conn (concat (json-serialize `((type . "ack") (id . ,id) (ok . ,(or ok :false))
                                                 ,@(and error `((error . ,error)))))
                             "\n")))

(defun nm-phone-link--post (conn op)
  "POST OP for CONN's role; its ack, or a reason, goes to the shim."
  (let ((id (alist-get 'id op)))
    (funcall nm-phone-link-request-function "POST" "op"
             (json-serialize (cons (cons 'role (nm-shim--conn-role conn)) op))
             nm-phone-link-op-wait
             (lambda (reply)
               (let* ((code (car reply)) (text (if (consp (cdr reply)) (cadr reply) (cdr reply)))
                      (ack (and code (ignore-errors (nm-shim--decode text)))))
                 (cond ((null code) (nm-shim-lost conn text))
                       ((equal (alist-get 'type ack) "ack") (nm-shim-feed conn (concat text "\n")))
                       ((>= code 500) (nm-phone-link--ack conn id nil "disconnected"))
                       (t (nm-phone-link--ack conn id nil (nm-phone-link--reason code text)))))))))

(defun nm-phone-link--send (conn op)
  "The shim's SEND: restart the poll for `hello' and `snapshot', else POST OP."
  (let ((cell (gethash conn nm-phone-link--cells)) (name (alist-get 'op op)))
    (when cell
      (if (member name '("hello" "snapshot"))
          (nm-phone-link--poll conn (cl-incf (cdr cell))
                               (and (equal name "hello") (alist-get 'since op)))
        (nm-phone-link--post conn op)))))

(defun nm-phone-link--open (conn)
  "The shim's OPEN: a cell for CONN, and the function that stops it."
  (let ((cell (cons nil 0)))
    (puthash conn cell nm-phone-link--cells)
    (lambda () (setcar cell t) (remhash conn nm-phone-link--cells))))

(defconst nm-phone-link-transport (cons #'nm-phone-link--open #'nm-phone-link--send)
  "The (OPEN . SEND) of `nm-shim-transport' that goes through the gateway.")

(provide 'nm-phone-link)
;;; nm-phone-link.el ends here
