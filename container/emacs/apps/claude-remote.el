;;; claude-remote.el --- Neomoon in another Emacs, through the Neomoon gateway -*- lexical-binding: t -*-

;; The `remote' flavour of Neomoon (design 3.6b): the same Elisp in an Emacs off the host,
;; Android Emacs first, reading one authenticated event stream instead of the host's files.
;;
;; The gateway (container/neomoon-gateway, at /neomoon-gateway/ behind the proxy, and at /cockpit-gateway/ for devices paired under the old name) serves
;; /snapshot, /stream (server-sent events, resumable by cursor) and /act (one typed action).
;; `claude-remote-start' points `claude-bus-dir' and `neomoon-stage-dir' at a local cache and
;; sets `claude-bus-transport', so the code that tails inboxes, sends alarms and queues the
;; user's words works unchanged:
;;
;;   bus records       to the handlers of `claude-bus-tail' for bus/<to>/inbox.jsonl
;;   scene records     the approval queue is rebuilt from the requests it carries (`claude-approve-scene');
;;                     a `closed' record closes it; a press sends an approve action
;;   other records     to `claude-remote-record-functions' (KIND SOURCE DATA)
;;   compose, alarms   compose and alarm actions; the gateway files them as this device
;;   offline           actions wait in <cache>/outbox/ and go out with their own time when the
;;                     stream is back; the buffers keep what they drew meanwhile
;;
;; Each record is handed on once: its bus id (or kind and seq) is remembered, and the cursor
;; and those ids are kept in `claude-remote-state-file', so a restart or a gateway reset does
;; not announce old alarms again.  Raw eval never crosses: the gateway takes typed actions only.
;;
;; Setup: "Pair phone" in desktop Neomoon (`claude-pair-phone') shows a QR code of a page
;; whose line writes the bootstrap block (homun-init.el) into init.el.  The block pairs once,
;; fetches this code from the gateway (client.go) with the CA pinned, and starts it.  The
;; gateway checks every request itself (the proxy's login is not asked for on /neomoon-gateway/).

(defvar claude-agent-name)
(defvar claude-role-names)
(require 'cl-lib)
(require 'filenotify)
(require 'gnutls)
(require 'json)
(require 'map)
(require 'subr-x)
(require 'url)
(require 'url-http)
(require 'claude-bus)
(require 'claude-approve)
(require 'claude-phone)
(require 'neomoon-button)
(require 'claude-remote-link)
(require 'neomoon-clock)
(require 'neomoon-sched)
(require 'claude-remote-update)        ; loads neomoon-boot.el when the init.el block is an old one
(require 'neomoon-data)
(defvar claude-approve-answer-function)
(defvar neomoon-stage-dir)
(defvar neomoon-stage-scenes)
(declare-function neomoon-box-chat-record "neomoon-box-chat")
(declare-function claude-remote-home "claude-remote-home")
(declare-function claude-remote-home-draw "claude-remote-home")
(declare-function claude-remote-report-start "claude-remote-report")
(declare-function claude-remote-swipe-setup "claude-remote-swipe")

(defgroup claude-remote nil "Neomoon through the Neomoon gateway." :group 'applications)

(defcustom claude-remote-url nil
  "The gateway's base URL, ending in /neomoon-gateway/.
An old /cockpit-gateway/ works too."
  :type '(choice (const nil) string))

(defcustom claude-remote-key nil
  "This device's key, printed once by `neom open device add'."
  :type '(choice (const nil) string))

(defcustom claude-remote-device "neomoon-phone"
  "This device's name on the host (the one given to `neom open device add').
An old init.el line may still say phone; the gateway takes it for neomoon-phone."
  :type 'string)

(defcustom claude-remote-ca-file nil
  "The proxy's root certificate (Caddy's internal CA), added to
`gnutls-trustfiles'."
  :type '(choice (const nil) file))

(defcustom claude-remote-dir (locate-user-emacs-file "homun-remote/")
  "Where the remote Neomoon keeps its cache: bus, approve, state."
  :type 'directory)

(defvar claude-remote-record-functions nil
  "Called with KIND SOURCE DATA for each record that is neither bus nor approve.")

(defvar claude-remote-state-file nil "The cursor and seen ids; set by `claude-remote-start'.")

(defvar claude-remote-unhandled nil "Alist (KIND . COUNT) of records no handler knows, shown on Status.")
(defvar claude-remote--cursor nil "The stream cursor of the last record handled.")
;; (HASH HEAD TAIL): a set for lookups and a FIFO of the keys, oldest first, for eviction.
(defvar claude-remote--seen nil "The last `claude-remote--seen-max' record keys handed on.")
(defvar claude-remote--tails nil "Alist (FILE . HANDLER) of the inboxes followed.")
(defvar claude-remote--process nil "The stream's network process.")
(defvar claude-remote--retry 2 "Seconds before the next reconnect.")
(defvar claude-remote--lost nil "When the stream went down (a float time) and how many tries since: (TIME .
TRIES).")
(declare-function claude-transcript--button-load-earlier "claude-transcript")
(defvar claude-remote--device nil "This device's record from the snapshot (its permissions).")
(defvar claude-remote--roles nil "The bus's recipients from the snapshot, for `claude-bus-roles'.")
(defvar claude-remote--boxes nil "The roles (strings) whose program the gateway chats with, from the snapshot.")
(defvar claude-remote-connected nil "Non-nil while the stream is open.")
(defvar claude-remote-connected-hook nil "Run each time the stream comes up.")
(defvar claude-remote-disconnected-hook nil "Run each time the stream goes down.")

(defconst claude-remote--seen-max 8000)

;;; Helpers

(defun claude-remote--path (&rest parts)
  (let ((path (file-name-as-directory (expand-file-name claude-remote-dir))))
    (dolist (part parts path) (setq path (expand-file-name part (file-name-as-directory path))))))

(defun claude-remote--url (path)
  (concat (file-name-as-directory claude-remote-url) path))

(defun claude-remote--headers ()
  (list (cons "X-Homun-Key" claude-remote-key)))

(defun claude-remote--json (text)
  (neomoon-data-json text 'plist))

(require 'nsm)
(require 'gnutls)
(declare-function claude-remote-home-text-restore "claude-remote-home")
(declare-function claude-settings-load "claude-settings")
(declare-function neomoon-apps-load "neomoon-apps")
(declare-function set-fontset-font "fontset")

(defvar claude-remote--nsm-file nil "The one scratch NSM settings file, made on first use.")

(defun claude-remote--nsm-file ()
  "A scratch NSM settings file, made once (one per request cost time and leaked)."
  (if (and claude-remote--nsm-file (file-exists-p claude-remote--nsm-file))
      claude-remote--nsm-file
    (setq claude-remote--nsm-file (make-temp-file "nsm"))))

(defmacro claude-remote--strict (&rest body)
  "Run BODY trusting the pinned CA only: no system roots, no saved exceptions, no
prompts.  A chain to that root is the whole trust: NSM starts empty on every
call (no leaf fingerprint is stored or compared, so a rotated leaf never asks)
and cannot prompt (`nsm-noninteractive'); an unknown root still fails the
handshake."
  `(let ((gnutls-trustfiles (and claude-remote-ca-file (list (expand-file-name claude-remote-ca-file))))
         (gnutls-verify-error t) (network-security-level 'high)
         (nsm-noninteractive t)
         (nsm-settings-file (claude-remote--nsm-file))
         (nsm-permanent-host-settings nil) (nsm-temporary-host-settings nil))
     ,@body))

(defun claude-remote-nsm-forget ()
  "Drop every saved NSM entry of the gateway host, in memory and in
`nsm-settings-file'."
  (let ((host (url-host (url-generic-parse-url claude-remote-url))))
    (when host
      (let ((keep (lambda (l) (seq-remove (lambda (e) (string-match-p (regexp-quote host) (format "%s" (car-safe e)))) l))))
        (setq nsm-permanent-host-settings (funcall keep nsm-permanent-host-settings)
              nsm-temporary-host-settings (funcall keep nsm-temporary-host-settings))
        (when (file-exists-p nsm-settings-file) (ignore-errors (nsm-write-settings)))))))
(when (bound-and-true-p claude-remote-url) (ignore-errors (claude-remote-nsm-forget)))

(defun claude-remote--json-ascii (body)
  "BODY as JSON text with every non-ASCII character escaped: url-http refuses a
request that mixes raw UTF-8 bytes with a multibyte header (a key read from a
file), so the body stays plain."
  (replace-regexp-in-string
   "[^\0-\177]"
   (lambda (m)
     (let ((c (aref m 0)))
       (if (< c #x10000) (format "\\u%04x" c)
         (let ((c (- c #x10000)))
           (format "\\u%04x\\u%04x" (+ #xd800 (ash c -10)) (+ #xdc00 (logand c #x3ff)))))))
   (decode-coding-string (json-serialize body) 'utf-8) t t))

(defun claude-remote--open (name host port tls filter sentinel)
  "A non-blocking process to HOST:PORT (the cached address when known), its TLS
handshake against the pinned CA only; SENTINEL finishes the connect.  Verify the
peer with `claude-remote--verify' before sending anything."
  (let ((proc (claude-remote--strict
               (make-network-process
                :name name :host (claude-remote--addr-for host) :service port
                :nowait t :noquery t :coding 'binary :filter filter :sentinel sentinel
                :tls-parameters (and tls (cons 'gnutls-x509pki
                                               (gnutls-boot-parameters
                                                :type 'gnutls-x509pki
                                                :hostname (puny-encode-domain host))))))))
    (process-put proc 'host host)
    (process-put proc 'port port)
    (process-put proc 'tls tls)
    proc))

(defun claude-remote--verify (proc)
  "Non-nil when PROC is plain, or its TLS peer passes NSM under the strict
settings (the handshake already ran against the pinned CA only)."
  (or (not (process-get proc 'tls))
      (claude-remote--strict (nsm-verify-connection proc (process-get proc 'host) (process-get proc 'port)))))

(defvar claude-remote-http-timeout 30
  "Seconds a gateway request may go silent before it fails.")
(defvar claude-remote-http-cap 1800 "Seconds a gateway request may take in all, however steady.")

(defun claude-remote--http-done (proc reply)
  "Finish PROC once: close it and hand REPLY, (CODE . BODY) or (nil . REASON), on."
  (unless (process-get proc 'done)
    (process-put proc 'done t)
    (set-process-sentinel proc #'ignore)
    (delete-process proc)
    (funcall (process-get proc 'callback) reply)))

(defun claude-remote--http-step (proc what)
  "The sentinel of a request: on open verify the peer, then send; on close parse."
  (cond
   ((process-get proc 'done))
   ((eq (process-status proc) 'open)
    (unless (process-get proc 'sent)
      (if (not (claude-remote--verify proc))
          (claude-remote--http-done
           proc (cons nil "TLS handshake failed: the proxy's certificate does not match the pinned CA; pair again"))
        (process-put proc 'sent t)
        (process-put proc 'active (float-time))
        (claude-remote--addr-remember (process-get proc 'host) proc)
        (process-send-string proc (process-get proc 'request)))))
   ((not (process-live-p proc))
    (let ((text (apply #'concat (nreverse (process-get proc 'chunks)))))
      (claude-remote--http-done
       proc (if (string-match "\\`HTTP/[0-9.]+ \\([0-9]+\\)[^\n]*\n\\(?:.*\n\\)*?\r?\n" text)
                (let* ((head (match-string 0 text)) (code (string-to-number (match-string 1 text)))
                       (body (substring text (match-end 0)))
                       (want (let ((case-fold-search t))
                               (and (string-match "^content-length:[ \t]*\\([0-9]+\\)" head)
                                    (string-to-number (match-string 1 head))))))
                  (if (and want (< (length body) want))
                      (cons nil (format "the gateway closed early (%d of %d bytes)" (length body) want))
                    (cons code body)))
              (progn (unless (process-get proc 'sent) (claude-remote--addr-forget))
                     (cons nil (format "cannot reach the gateway (%s)" (string-trim what))))))))))

(defun claude-remote--http (method path headers body callback)
  "Send METHOD PATH to the gateway without blocking: CALLBACK gets
\(CODE . BODY) with BODY the raw bytes, or (nil . REASON) when the TLS check,
the connect, a body shorter than its Content-Length or
`claude-remote-http-timeout' seconds of silence fails (nothing is sent after a
bad check).  HEADERS is an alist, BODY a unibyte string or nil."
  (let* ((u (url-generic-parse-url claude-remote-url))
         (host (url-host u))
         (proc (claude-remote--open "claude-remote-http" host (url-port u) (equal (url-type u) "https")
                                    (lambda (p s)
                                      (process-put p 'chunks (cons s (process-get p 'chunks)))
                                      (process-put p 'active (float-time))
                                      (process-put p 'bytes (+ (length s) (or (process-get p 'bytes) 0))))
                                    #'claude-remote--http-step))
         (name (cons 'remote-http proc)))
    (process-put proc 'callback (lambda (reply) (neomoon-sched-cancel name) (funcall callback reply)))
    (process-put proc 'request
                 (concat (encode-coding-string
                          (concat method " " (url-filename (url-generic-parse-url (claude-remote--url path)))
                                  " HTTP/1.0\r\nHost: " host "\r\n"
                                  (mapconcat (lambda (h) (format "%s: %s\r\n" (car h) (cdr h)))
                                             (append (claude-remote--headers) headers) "")
                                  (and body (format "Content-Length: %d\r\n" (length body)))
                                  "\r\n")
                          'utf-8)
                         body))
    ;; Emacs runs no sentinel when a TLS handshake fails after a non-blocking
    ;; connect, so look every second, which also enforces the timeout
    (let ((t0 (float-time)))
      (process-put proc 'active t0)
      (neomoon-sched-every 1 (lambda ()
                               (cond ((or (> (- (float-time) (process-get proc 'active)) claude-remote-http-timeout)
                                          (> (- (float-time) t0) claude-remote-http-cap))
                                      (claude-remote--http-done proc (cons nil "the gateway timed out")))
                                     ((not (eq (process-status proc) 'connect))
                                      (claude-remote--http-step proc (format "%s" (process-status proc))))))
                           name :always t))
    proc))

(defun claude-remote--request (method path body callback)
  "METHOD PATH on the gateway with the JSON BODY (a plist or nil); CALLBACK
gets (STATUS . DATA)."
  (claude-remote--http
   method path (and body '(("Content-Type" . "application/json")))
   (and body (claude-remote--json-ascii body))
   (lambda (reply)
     (unless (car reply) (claude-remote-link-failed (cdr reply)))
     (funcall callback
              (cons (car reply)
                    (and (car reply) (ignore-errors
                                       (claude-remote--json (decode-coding-string (cdr reply) 'utf-8)))))))))

;;; Records

(defun claude-remote--seen-list ()
  "The remembered keys, newest first."
  (reverse (cadr claude-remote--seen)))

(defun claude-remote--seen-p (key)
  "Non-nil when KEY was handed on before; else remember it, forgetting the oldest
past the bound.  O(1)."
  (unless claude-remote--seen
    (setq claude-remote--seen (list (make-hash-table :test #'equal) nil nil)))
  (let ((set (car claude-remote--seen)))
    (or (gethash key set)
        (let ((cell (list key)))
          (puthash key t set)
          (if (cadr claude-remote--seen)
              (setcdr (nth 2 claude-remote--seen) cell)
            (setf (cadr claude-remote--seen) cell))
          (setf (nth 2 claude-remote--seen) cell)
          (when (> (hash-table-count set) claude-remote--seen-max)
            (remhash (pop (cadr claude-remote--seen)) set))
          nil))))

;; Live reload over a running Emacs may keep an old value (a list, newest first, or a bare
;; hash table): re-add its keys.
(when (and claude-remote--seen (not (and (consp claude-remote--seen)
                                         (hash-table-p (car claude-remote--seen)))))
  (let ((old claude-remote--seen) keys)
    (if (hash-table-p old)
        (maphash (lambda (k _) (push k keys)) old)
      (setq keys (copy-sequence old)))
    (setq claude-remote--seen nil)
    (dolist (k (nreverse keys)) (claude-remote--seen-p k))))

(defun claude-remote--key (rec)
  (let ((data (plist-get rec :data)))
    (if (and (equal (plist-get rec :kind) "bus") (plist-get data :id))
        (concat "bus:" (plist-get data :id))
      ;; The approval queue is one scene id that changes: its records are told apart by content
      (format "%s:%s:%s" (plist-get rec :kind) (plist-get rec :source)
              (or (and (not (member (plist-get rec :kind) '("scene" "closed"))) (plist-get data :id))
                  (sxhash-equal data))))))

(defvar neomoon-remote--transcript-pending nil
  "Alist of a session to its transcript lines not yet written, newest first.")

(defconst neomoon-remote-transcript-delay 0.25
  "Seconds the stream filter waits to write the transcript lines it queued, so a
burst of records is one write per session.")

(defun neomoon-remote-transcript-flush ()
  "Append the queued transcript lines to their session files, one write each."
  (let ((pending (nreverse neomoon-remote--transcript-pending)))
    (setq neomoon-remote--transcript-pending nil)
    (pcase-dolist (`(,session . ,lines) pending)
      (let ((file (expand-file-name (concat session ".jsonl") (claude-remote--path "transcript"))))
        (with-demoted-errors "claude-remote: transcript write %S"
          (make-directory (file-name-directory file) t)
          (write-region (apply #'concat (nreverse lines)) nil file t 'quiet))))))

(defun claude-remote--transcript (session data)
  "Queue the transcript entry DATA of SESSION for its local file, the one the
viewer follows; one timer writes what came in together."
  (unless (plist-get data :truncated)
    (let ((cell (or (assoc session neomoon-remote--transcript-pending)
                    (car (push (list session) neomoon-remote--transcript-pending)))))
      (push (concat (json-serialize data) "\n") (cdr cell)))
    (neomoon-sched-after-idle 0 #'neomoon-remote-transcript-flush 'remote-transcript
                              :wait neomoon-remote-transcript-delay)))

;; History: the gateway's ring holds a session's last 64 KB, so the head offers the host's lines before
(defun neomoon-remote-history-fetch (file)
  "Nil unless FILE is a copy the gateway streamed, else a command that puts a
page of the lines before its first record in front of it (a new file)."
  (let ((dir (file-name-as-directory (claude-remote--path "transcript"))))
    (when (and file (string-prefix-p dir (expand-file-name file)))
      (lambda ()
        (claude-remote--try
         (lambda (err) (message "Earlier lines: %s" err))
         "GET" (format "history?source=%s&before=%s"
                       (url-hexify-string (file-name-sans-extension (file-relative-name file dir)))
                       (with-temp-buffer
                         (insert-file-contents file nil 0 (* 64 1024))
                         (url-hexify-string (if (re-search-forward "\"uuid\":\"\\([^\"]+\\)\"" nil t)
                                                (match-string 1) ""))))
         nil
         (lambda (reply)
           (if-let* ((lines (and (eql (car reply) 200) (append (plist-get (cdr reply) :lines) nil))))
               (neomoon-remote--history-prepend file lines)
             (message "Earlier lines: none on the host (%s)" (car reply)))))))))

(defun neomoon-remote-history-button (file)
  "A newline and the button that fetches the lines before FILE's first,
when FILE is a copy the gateway streamed, else nil."
  (when-let* ((fetch (neomoon-remote-history-fetch file)))
    (concat "\n" (neomoon-button "Load earlier from the host" 'secondary fetch))))

(defun neomoon-remote--history-prepend (file lines)
  "Write LINES (parsed records) in front of FILE, as a new file, and show them."
  (let ((tmp (make-temp-name (concat file ".history-"))))
    (with-temp-file tmp
      (dolist (line lines) (insert (json-serialize line) "\n"))
      (insert-file-contents file))
    (rename-file tmp file t))
  (dolist (buffer (buffer-list))
    (with-current-buffer buffer
      (when (equal (bound-and-true-p claude-transcript--file) file)
        (claude-transcript--button-load-earlier)))))

;; An answer another device gave to a transcript widget: kept, then drawn in the open transcript
(defun claude-remote--widget (data)
  "Keep the widget answer DATA (:text) and draw it."
  (when (and (stringp (plist-get data :text)) (fboundp 'claude-transcript--widget-record))
    (claude-transcript--widget-record (plist-get data :text))
    (claude-transcript-widget-apply)))

;; Every record kind has one handler here; a kind with none is counted as unhandled, nowhere else.
(defun claude-remote--on-bus (_kind source data)
  "Hand the bus record DATA of SOURCE to the tail that watches that inbox."
  (let ((file (expand-file-name (claude-bus-path source "inbox.jsonl"))))
    (dolist (tail claude-remote--tails)
      (when (equal (car tail) file)
        (with-demoted-errors "claude-remote: %S" (funcall (cdr tail) data))))))

(defun claude-remote--on-transcript (_kind source data)
  "Write the transcript record DATA of SOURCE to its file, and refresh the Home
view."
  (claude-remote--transcript source data)
  (when (fboundp 'claude-remote-home-soon) (claude-remote-home-soon)))

;; The gateway logs a box role's chat per device (source ROLE/DEVICE); this device's turns go to
;; the log the chat view of `neomoon-box-chat' reads.
(defun claude-remote--on-boxchat (_kind source data)
  "Log the turn DATA of SOURCE (ROLE/DEVICE) when DEVICE is this one."
  (pcase (split-string source "/")
    (`(,role ,device)
     (when (equal device (plist-get claude-remote--device :name))
       (require 'neomoon-box-chat)
       (neomoon-box-chat-record role (neomoon-client) data)))))

(defun claude-remote--on-hook (kind source data)
  "Hand a KIND record of SOURCE and DATA to the hooks of
`claude-remote-record-functions'."
  (run-hook-with-args 'claude-remote-record-functions kind source data))

(defconst claude-remote--handlers
  `(("bus" . claude-remote--on-bus)
    ("scene" . ,(lambda (_kind source data)
                  (claude-remote--approve-scene (file-name-sans-extension source)
                                                (neomoon-stage-parse (json-serialize data)))))
    ("closed" . ,(lambda (_kind source _data)
                   (claude-remote--approve-closed (file-name-sans-extension source))))
    ("widget" . ,(lambda (_kind _source data) (claude-remote--widget data)))
    ("transcript" . claude-remote--on-transcript)
    ("boxchat" . claude-remote--on-boxchat)
    ("live" . ,(lambda (_kind _source data)
                 (require 'claude-transcript-stream) (claude-transcript-stream-set data)))
    ("glance" . claude-remote--on-hook)
    ("reload" . claude-remote--on-hook)
    ("device" . claude-remote--on-hook))
  "Alist (KIND . HANDLER); a handler is called with KIND SOURCE DATA.
A kind the phone deliberately ignores gets `ignore' with a comment saying why.")

(defun claude-remote--dispatch (kind source data)
  "Call the handler of KIND with SOURCE and DATA; with none, count KIND as
unhandled.
Unknown kinds still reach the record hooks, for add-ons that know them."
  (if-let* ((handler (alist-get kind claude-remote--handlers nil nil #'equal)))
      (funcall handler kind source data)
    (cl-incf (alist-get kind claude-remote-unhandled 0 nil #'equal))
    (claude-remote--on-hook kind source data)))

(defun claude-remote--handle (rec &optional quiet)
  "Hand the record REC on, once.  QUIET only remembers it (a first snapshot is
history)."
  (unless (claude-remote--seen-p (claude-remote--key rec))
    (let ((kind (plist-get rec :kind)))
      ;; Transcript records are history too: the file is the view.
      (when (or (not quiet) (member kind '("transcript" "boxchat")))
        (claude-remote--dispatch kind (plist-get rec :source) (plist-get rec :data))))))

;; The gateway streams the manager's sessions as SESSION, another role's as ROLE/SESSION.
(defvar claude-remote-home-role)

(defun claude-remote-transcript-file (&optional role)
  "The newest transcript the gateway streamed of ROLE (default: the recipient of
compose), or nil."
  (let* ((role (or role (bound-and-true-p claude-remote-home-role) "manager"))
         (dir (claude-remote--path "transcript" (if (equal role "manager") "" role))))
    (and (file-directory-p dir)
         (car (sort (directory-files dir t "\\.jsonl\\'") #'file-newer-than-file-p)))))

(defun neomoon-remote-transcript-role (file)
  "The role whose session the gateway streamed to FILE, or nil."
  (pcase (file-name-split (file-relative-name file (claude-remote--path "transcript")))
    (`(,_) "manager")
    (`(,role ,_) (unless (equal role "..") role))))

;;; Approve: the scene the desktop draws, answered through the gateway

(declare-function neomoon-layout-window "neomoon-layout")
(declare-function neomoon-layout-marquee-toggle "neomoon-layout")

(defun claude-remote--stage-open (open)
  "Open the narrow layout's stage marquee when OPEN, else close it, if it is not so
already."
  (when-let* ((window (neomoon-layout-window 'stage)))
    (when (eq (and open t) (<= (window-body-height window) 1))
      (ignore-errors (neomoon-layout-marquee-toggle)))
    (unless open (when-let* ((main (neomoon-layout-window 'transcript))) (select-window main)))))

(defun claude-remote--approve-scene (scene data)
  "Show the approval queue SCENE (DATA is the record's) rebuilt here from the
requests it carries, so the card guard runs on this clock; mirror other scenes."
  (if (not (equal scene claude-approve-scene-id))
      (claude-remote--mirror-scene scene data)
    (claude-remote--approve-from (alist-get 'root data))
    (unless neomoon-layout-phone ; on the phone the approval card shows it
      (when (gethash scene neomoon-stage-scenes)
        (neomoon-stage-display scene)
        (claude-remote--stage-open t)))))

(defun claude-remote--approve-from (root)
  "Draw the queue from the scene ROOT the desktop drew: its requests still in their
window."
  (claude-approve-render
   (cl-remove-if #'claude-approve--stale-p (append (alist-get 'requests root) nil))
   (eq t (alist-get 'waiting root))
   (let ((ticker (alist-get 'ticker root))) (and (stringp ticker) (not (string-empty-p ticker)) ticker))))

(defun claude-remote--mirror-scene (scene data)
  "Show the desktop's scene SCENE, as the homund store keeps it in DATA, in the
local store."
  (when-let* ((root (alist-get 'root data)))
    (neomoon-stage-show (or (alist-get 'owner_role data) "cal") scene (alist-get 'title data) root
                      (or (alist-get 'lifetime data) "turn") (alist-get 'stale_ms data))))

(defun claude-remote--approve-closed (scene)
  "The desktop closed SCENE: close it here."
  (if (equal scene claude-approve-scene-id)
      (claude-approve-render nil)
    (when (gethash scene neomoon-stage-scenes)
      (neomoon-stage-close "cal" scene)))
  (unless (gethash claude-approve-scene-id neomoon-stage-scenes)
    (claude-remote--stage-open nil))
  (when (fboundp 'claude-remote-home-soon) (claude-remote-home-soon)))

(defun claude-remote--arm-loaded ()
  "Draw the queue read back from the cache again: its actions and guard live in
memory only."
  (when-let* ((s (gethash claude-approve-scene-id neomoon-stage-scenes)))
    (claude-remote--approve-from (neomoon-stage-scene-root s))))

(defun claude-remote--approve-answer (id verdict)
  "Send the answer VERDICT of request ID to the gateway (`claude-approve-answer'
then drops its card)."
  (claude-remote-act "approve"
                     (if (string-prefix-p "{\"behavior\":\"deny\"" verdict)
                         (list :id id :answer "deny"
                               :reason (gethash "message" (json-parse-string verdict)))
                       (list :id id :answer verdict)))
  (when (fboundp 'claude-remote-home-soon) (claude-remote-home-soon)))

;;; Actions: an outbox that survives a lost connection

;; Each action is first written to <cache>/outbox/<id>.eld, then sent, one at a time and oldest
;; first, with the time the user acted.  A reply removes it; no reply (offline, the gateway
;; down) keeps it for the next connect; a refusal drops it with a message.  One older than
;; `claude-remote-stale' asks before it goes.  The gateway answers a resent id with its first
;; result, so an action whose reply was lost is never done twice.

(defcustom claude-remote-stale 600
  "Seconds after which a queued action asks before it is sent."
  :type 'integer)

(defcustom claude-remote-send-timeout 20
  "Seconds a send may stay unanswered before it is given up and sent again (the
gateway answers a resent id with its first result).  url.el has no timeout of
its own: a request on a connection the phone's sleep cut can hang for minutes,
and the whole outbox behind it."
  :type 'integer)

(defvar claude-remote--sending nil "The send in flight, (FILE), or nil.")
(defvar claude-remote--send-buffer nil "The url buffer of the send in flight.")
(defvar claude-remote--callbacks (make-hash-table :test #'equal) "Action id -> callback.")
(defvar claude-remote-queued 0 "Actions waiting in the outbox; the phone's bottom line shows them.")

(defun claude-remote--outbox ()
  (let ((dir (claude-remote--path "outbox")))
    (and (file-directory-p dir) (directory-files dir t "\\.eld\\'"))))

(defun claude-remote--count ()
  "Count the outbox again for the indicator."
  (setq claude-remote-queued (length (claude-remote--outbox)))
  (force-mode-line-update t))

(defun claude-remote--abandon-send (why)
  "Give up the send in flight, logging WHY, and kill its connection; it is resent
by the next flush."
  (when claude-remote--sending
    (message "claude-remote: send %s %s, resending" (file-name-base (car claude-remote--sending)) why)
    (when (buffer-live-p claude-remote--send-buffer)
      (let ((proc (get-buffer-process claude-remote--send-buffer)))
        (when proc (set-process-sentinel proc #'ignore) (delete-process proc)))
      (kill-buffer claude-remote--send-buffer))
    (setq claude-remote--sending nil)))

(defun claude-remote--retry-send (seconds)
  "Flush again in SECONDS, dropping a send still in flight then (it is resent)."
  ;; a timeout: it fires on time, busy or not
  (neomoon-sched-every 3600 (lambda ()
                              (neomoon-sched-cancel 'remote-send)
                              (claude-remote--abandon-send (format "unanswered after %d s" seconds))
                              (claude-remote-flush))
                       'remote-send :always t :delay seconds))

(defun claude-remote--compose-file (action)
  "The local queued copy of a compose ACTION in `claude-bus-user-dir', or nil."
  (when-let* ((name (plist-get action :local)))
    (expand-file-name name (claude-bus-user-dir (plist-get (plist-get action :args) :role)))))

(defun claude-remote--done (file action)
  (ignore-errors (delete-file file))
  (when-let* ((local (claude-remote--compose-file action))) (ignore-errors (delete-file local)))
  (setq claude-remote--sending nil)
  (claude-remote--count))

(defvar claude-remote--asking nil "The queued action whose stale question is open.")

(defun claude-remote--asking-open-p ()
  "Non-nil while a stale-send question is drawn in a window with room.
Another question (or closing the window) replaces it without an answer, which
would leave the outbox waiting on a question no one can answer."
  (and (boundp 'claude-phone-ask-buffer)
       (when-let* ((window (get-buffer-window claude-phone-ask-buffer)))
         (and (> (window-body-height window) 0)
              (with-current-buffer claude-phone-ask-buffer
                (and (stringp claude-phone-ask-prompt)
                     (string-prefix-p "Send the " claude-phone-ask-prompt)
                     (string-match-p "Yes" (buffer-string))))))))

(defvar claude-remote--stale-ok 0
  "Actions queued before this time (`float-time') were confirmed to send.")

(defun claude-remote--stale-p (action)
  "Non-nil when ACTION waited past `claude-remote-stale', unconfirmed."
  (let ((ts (plist-get action :ts)))
    (and (> (- (float-time) ts) claude-remote-stale)
         (> ts claude-remote--stale-ok))))

(defun claude-remote--stale-no (file action)
  "True when the stale ACTION in FILE is not to be sent now.
One question covers every stale action: Yes sends them all, No drops them
all, and either flushes again.  A question already open is not asked
twice, one that is gone is asked again."
  (unless (and (equal claude-remote--asking file) (claude-remote--asking-open-p))
    (setq claude-remote--asking file)
    (let ((count (length (seq-filter #'claude-remote--stale-p
                                     (mapcar #'neomoon-data-read-eld (claude-remote--outbox))))))
      (claude-phone-confirm
       (format "Send the %s from %s anyway?%s" (plist-get action :kind)
               (format-time-string "%H:%M" (plist-get action :ts))
               (if (> count 1) (format " (and %d more)" (1- count)) ""))
       (lambda () (setq claude-remote--asking nil
                        claude-remote--stale-ok (float-time))
         (claude-remote-flush))
       (lambda () (setq claude-remote--asking nil)
         (dolist (f (claude-remote--outbox))
           (when-let* ((a (neomoon-data-read-eld f))
                       ((claude-remote--stale-p a)))
             (claude-remote--done f a)))
         (claude-remote-flush)))))
  t)

(defun claude-remote--head ()
  "The oldest queued (FILE . ACTION), or nil.
A file that does not read, or has no id or time, would block everything
behind it: it is set aside as FILE.bad and the next one is taken."
  (let (head)
    (while (and (not head) (claude-remote--outbox))
      (let* ((file (car (claude-remote--outbox)))
             (action (neomoon-data-read-eld file)))
        (if (and (proper-list-p action) (stringp (plist-get action :id))
                 (numberp (plist-get action :ts)))
            (setq head (cons file action))
          (message "claude-remote: outbox entry %s unreadable, set aside"
                   (file-name-base file))
          (rename-file file (concat file ".bad") t)
          (claude-remote--count))))
    head))

(defun claude-remote--try (failed &rest args)
  "`claude-remote--request' with ARGS; when it signals, FAILED gets the error's
text and nil returns."
  (condition-case err (apply #'claude-remote--request args)
    (error (funcall failed (error-message-string err)) nil)))

(defun claude-remote-flush ()
  "Send the oldest queued action, then the next, until the outbox is empty or a
send fails."
  (interactive)
  (unless claude-remote--sending
    (when-let* ((head (claude-remote--head))
                (file (car head))
                (action (cdr head)))
      (if (and (claude-remote--stale-p action)
               (claude-remote--stale-no file action))
          nil
        (let ((token (list file))) ; this send, not a resend of the same file
          (setq claude-remote--sending token)
          (claude-remote--retry-send claude-remote-send-timeout)
          (setq claude-remote--send-buffer
                (claude-remote--try
                 (lambda (err)
                   ;; url.el can signal before it has a connection (a TLS handshake cut, -110)
                   (message "claude-remote: send %s failed: %s" (file-name-base file) err)
                   (setq claude-remote--sending nil)
                   (claude-remote--retry-send 5))
                 "POST" "act" (map-delete (copy-sequence action) :local)
                 (lambda (reply)
                   (let ((code (car reply)) (res (cdr reply))
                         (callback (gethash (plist-get action :id) claude-remote--callbacks)))
                     (cond
                      ((not (eq claude-remote--sending token))) ; given up: its resend answers
                      ((or (null code) (>= code 500))
                       ;; offline: kept, tried again soon and on the next connect
                       (setq claude-remote--sending nil)
                       (claude-remote--retry-send 5))
                      (t
                       (neomoon-sched-cancel 'remote-send)
                       (unless (plist-get res :ok)
                         (message "claude-remote: %s refused: %s" (plist-get action :kind)
                                  (or (plist-get res :error) code)))
                       (remhash (plist-get action :id) claude-remote--callbacks)
                       (claude-remote--done file action)
                       (when callback (funcall callback res))
                       (claude-remote-flush))))))))))))

(defun claude-remote-upload (file callback)
  "Upload FILE to the gateway; CALLBACK gets (OK . PATH-OR-ERROR-TEXT).
The gateway saves it under the device's uploads directory and answers the path."
  (claude-remote--http
   "POST" (concat "upload?name=" (url-hexify-string (file-name-nondirectory file)))
   '(("Content-Type" . "application/octet-stream"))
   (with-temp-buffer
     (set-buffer-multibyte nil)
     (insert-file-contents-literally file)
     (buffer-string))
   (lambda (reply)
     (let* ((code (car reply))
            (body (and code (decode-coding-string (cdr reply) 'utf-8)))
            (res (and (eql code 200) (ignore-errors (claude-remote--json body)))))
       (funcall callback
                (if (plist-get res :path)
                    (cons t (plist-get res :path))
                  (cons nil (cond ((null code) "the gateway cannot be reached")
                                  ((eql code 413) (format "too big: %s" (string-trim (or body ""))))
                                  (t (format "%s %s" code (string-trim (or body ""))))))))))))

(defun claude-remote-download (name file callback)
  "Fetch NAME from the gateway's downloads into FILE; CALLBACK gets
\(OK . FILE-OR-ERROR-TEXT).
Returns the request's process, whose `bytes' property counts what arrived."
  (claude-remote--http
   "GET" (concat "download?name=" (url-hexify-string name)) nil nil
   (lambda (reply)
     (funcall callback
              (cond ((null (car reply)) (cons nil (cdr reply)))
                    ((not (eql (car reply) 200))
                     (cons nil (format "%s %s" (car reply) (string-trim (decode-coding-string (cdr reply) 'utf-8)))))
                    (t (condition-case err
                           (let ((coding-system-for-write 'binary))
                             (write-region (cdr reply) nil file nil 'silent)
                             (cons t file))
                         (error (cons nil (format "cannot save %s: %s" file (error-message-string err)))))))))))


(defun claude-remote--link-listing (dir)
  "Turn each entry line of this buffer's listing of DIR into a link.
DIR is sent as written: a leading ~ is the host's home."
  (forward-line 1)
  (while (not (eobp))
    (let ((name (buffer-substring (point) (line-end-position))))
      (unless (string-empty-p name)
        (let ((target (concat (file-name-as-directory dir) name)))
          (neomoon-button-region (point) (line-end-position)
                                 (lambda () (claude-remote-view-file target)) target))))
    (forward-line 1)))

(defconst claude-remote--image-types
  '(("svg" . svg) ("png" . png) ("jpg" . jpeg) ("jpeg" . jpeg) ("gif" . gif) ("webp" . webp))
  "File extensions shown as images, with their image types.")

(defun claude-remote--insert-image (body type)
  "Insert BODY, the raw bytes of an image, as an image of TYPE.
It is fitted to the window width."
  (let* ((win (or (get-buffer-window (current-buffer)) (selected-window)))
         (width (max 1 (- (window-body-width win t) 4))))
    (insert-image (create-image body type t :max-width width))
    (insert "\n")))

(defun claude-remote-view-file (path &optional callback)
  "Fetch host file PATH through the gateway and show it read only.
An image (svg, png, jpg, gif, webp) shows fitted to the window width.
The buffer is named after the file, in `markdown-mode' or `org-mode' if there.
CALLBACK gets the buffer, or nil after a message when the fetch fails."
  (claude-remote--http
   "GET" (concat "file?path=" (url-hexify-string path)) nil nil
   (lambda (reply)
     (if (eql (car reply) 200)
         (let ((buf (get-buffer-create (format "*host: %s*" (file-name-nondirectory path))))
               (ext (downcase (or (file-name-extension path) ""))))
           (with-current-buffer buf
             (let ((inhibit-read-only t))
               (erase-buffer)
               (if-let* ((type (cdr (assoc ext claude-remote--image-types)))
                         ((display-images-p))
                         ((image-type-available-p type)))
                   (claude-remote--insert-image (cdr reply) type)
                 (insert (decode-coding-string (cdr reply) 'utf-8))
                 (goto-char (point-min))
                 (when (looking-at "Directory listing$") (claude-remote--link-listing path))))
             (cond ((and (assoc ext claude-remote--image-types) (get-text-property (point-min) 'display))
                    (special-mode))
                   ((and (member ext '("md" "markdown")) (fboundp 'markdown-mode)) (markdown-mode))
                   ((and (equal ext "org") (fboundp 'org-mode)) (org-mode))
                   (t (text-mode)))
             (setq buffer-read-only t)
             (set-buffer-modified-p nil))
           (pop-to-buffer buf)
           (when callback (funcall callback buf)))
       (message "Cannot open %s: %s" path
                (if (car reply)
                    (string-trim (decode-coding-string (cdr reply) 'utf-8))
                  (cdr reply)))
       (when callback (funcall callback nil))))))

(defun claude-remote-act (kind args &optional argv callback local)
  "Queue the action KIND with ARGS (a plist of strings), or the API words ARGV for
kind api, and send it when the gateway can be reached.  CALLBACK gets the
gateway's result plist. LOCAL names the queued compose file kept in the user
directory until it is sent."
  (let* ((id (format "%s-%s" claude-remote-device (neomoon-data-id)))
         (action (list :id id :ts (floor (float-time)) :kind kind
                       :args (or args (make-hash-table)) :argv (vconcat argv) :local local)))
    (when callback (puthash id callback claude-remote--callbacks))
    ;; The user's last action from here: alarms follow the device last active
    (claude-bus--write-atomic (expand-file-name "last" (claude-bus--mkdir (claude-remote--path "sent")))
                              (number-to-string (floor (float-time))))
    (claude-bus--write-atomic (expand-file-name (concat id ".eld") (claude-remote--path "outbox"))
                              (let ((print-circle nil)) (prin1-to-string action)))
    (claude-remote--count)
    (claude-remote-flush)
    id))

;;; The stream

(defconst neomoon-remote-state-keys claude-remote--seen-max "Seen keys kept on disk: all, or a snapshot replays transcript lines.")
(defconst neomoon-remote-state-gap 120 "Seconds between state saves.")
(defvar neomoon-remote--state-saved 0 "When the state was last saved (`float-time').")
(defvar neomoon-remote--state-stamp nil "The cursor, device and newest seen key last written.")

(defun claude-remote--state-save ()
  "Write the state unless cursor, device and newest seen key are as last written.
Keys are only added at the newest end; printing 8000 of them is the cost."
  (let ((stamp (list claude-remote--cursor claude-remote--device (car (nth 2 claude-remote--seen))
                     claude-role-names claude-remote--boxes)))
    (when (and claude-remote-state-file (not (equal stamp neomoon-remote--state-stamp)))
      (setq neomoon-remote--state-stamp stamp)
      (claude-bus--write-atomic claude-remote-state-file (let ((print-circle nil)) (prin1-to-string (list :cursor (car stamp) :device (cadr stamp)
                              :names claude-role-names :boxes claude-remote--boxes
                              :seen (seq-take (claude-remote--seen-list) neomoon-remote-state-keys))))))))

(defun neomoon-remote-state-save-soon ()
  "Save the cursor and seen keys when Emacs has been idle a second, at most every
`neomoon-remote-state-gap' seconds.  The gap is a plain timer: an idle timer
fires at once on a phone that has long been idle."
  (neomoon-sched-after-idle 1 (lambda () (setq neomoon-remote--state-saved (float-time))
                                (claude-remote--state-save))
                            'remote-state-save
                            :wait (max 1 (- (+ neomoon-remote--state-saved neomoon-remote-state-gap) (float-time)))))

(defun claude-remote--state-load ()
  (when-let* ((file claude-remote-state-file)
              ((file-readable-p file))
              (state (neomoon-data-read-eld file)))
    (setq claude-remote--cursor (plist-get state :cursor)
          claude-remote--device (plist-get state :device))
    ;; A start with a cursor streams on without a snapshot: the names come from here
    (claude-remote--names-set (plist-get state :names))
    (setq claude-remote--boxes (plist-get state :boxes) claude-remote--seen nil)
    (dolist (k (reverse (plist-get state :seen))) (claude-remote--seen-p k))))

(defun claude-remote--event (event)
  "Act on one server-sent EVENT (an alist of id, event, data)."
  (let ((id (alist-get 'id event)) (kind (alist-get 'event event)))
    (pcase kind
      ("reset" (claude-remote--snapshot nil))
      ("hello" nil)
      (_ (when-let* ((rec (ignore-errors (claude-remote--json (alist-get 'data event)))))
           (claude-remote--handle rec))))
    (when id (setq claude-remote--cursor id))))

(defun claude-remote--parse-events (text)
  "The complete events in TEXT and the rest: (EVENTS . REST)."
  (let ((events nil) (start 0))
    (while (string-match "\r?\n\r?\n" text start)
      (let ((block (substring text start (match-beginning 0))) (event nil))
        (setq start (match-end 0))
        (dolist (line (split-string block "\r?\n" t))
          (when (string-match "\\`\\([a-z]+\\): ?\\(.*\\)\\'" line)
            (push (cons (intern (match-string 1 line)) (match-string 2 line)) event)))
        (when event (push event events))))
    (cons (nreverse events) (substring text start))))

(defconst neomoon-remote-slice 0.02
  "Seconds of event work one drain slice may take before it yields to the timers.")

(defvar neomoon-remote--backlog nil "Server-sent events heard and not yet acted on, oldest first.")
(defvar neomoon-remote--backlog-tail nil "The last cons of `neomoon-remote--backlog'.")

(defconst neomoon-remote-deadline 1.5
  "Seconds a heard event may wait for a busy user before it is acted on anyway.")

(defun neomoon-remote--arm-deadline (secs)
  "Drain the backlog in SECS even while the user is busy.
A touch tool stuck down would otherwise hold every message back."
  (neomoon-sched-after-idle 0 #'neomoon-remote-drain 'remote-deadline
                            :wait secs :always t))

(defun neomoon-remote-enqueue (events)
  "Queue EVENTS for `neomoon-remote-drain'.
The stream filter does nothing else with them."
  (when events
    (if neomoon-remote--backlog
        (setcdr neomoon-remote--backlog-tail events)
      (setq neomoon-remote--backlog events))
    (setq neomoon-remote--backlog-tail (last events))
    (neomoon-remote--arm-deadline neomoon-remote-deadline)
    (neomoon-sched-defer #'neomoon-remote-drain :class 'frame :name 'remote-drain)))

(defun neomoon-remote-drain ()
  "Act on queued events for about `neomoon-remote-slice' seconds, then yield with a
timer; when the queue is empty, save the cursor."
  ;; the scheduler holds the events while the user is busy (a finger down too)
  (let ((stop (+ (float-time) neomoon-remote-slice)))
    ;; at least one event a slice, so the queue always shrinks
    (while (and neomoon-remote--backlog
                (progn (with-demoted-errors "claude-remote: event %S"
                         (claude-remote--event (pop neomoon-remote--backlog)))
                       (< (float-time) stop)))))
  (if neomoon-remote--backlog
      (progn (neomoon-remote--arm-deadline neomoon-remote-slice)
             (neomoon-sched-defer #'neomoon-remote-drain :class 'frame
                                  :name 'remote-drain))
    (setq neomoon-remote--backlog-tail nil)
    (neomoon-remote-state-save-soon)))

(defun claude-remote--connected-work ()
  "The work a fresh stream sets off, out of the stream filter."
  (claude-remote--back)
  (claude-remote-link-ok)
  (force-mode-line-update t)
  (claude-remote-flush)
  (run-hooks 'claude-remote-connected-hook))

(defun claude-remote--filter (proc chunk)
  (process-put proc 'heard (float-time))
  (let* ((new (decode-coding-string chunk 'utf-8))
         ;; A chunk with no newline cannot end an event: keep it unscanned, so a big
         ;; event in small chunks is joined and parsed once, not once per chunk
         (held (and (process-get proc 'body) (process-get proc 'pending)
                    (not (string-search "\n" new))))
         (text (unless held
                 (prog1 (concat (process-get proc 'pending)
                                (apply #'concat (nreverse (process-get proc 'parts))) new)
                   (process-put proc 'parts nil)))))
    (when held (process-put proc 'parts (cons new (process-get proc 'parts))))
    (unless (or held (process-get proc 'body))
      (if (not (string-match "\r?\n\r?\n" text))
          (setq text (progn (process-put proc 'pending text) nil))
        (let ((head (substring text 0 (match-beginning 0))))
          (setq text (substring text (match-end 0)))
          (if (string-match "\\`HTTP/[0-9.]+ 200" head)
              (progn (process-put proc 'body t)
                     (setq claude-remote-connected t claude-remote--retry 2)
                     ;; the filter only queues: what a connect sets off runs from a timer
                     (run-at-time 0 nil #'claude-remote--connected-work))
            (message "claude-remote: the gateway answered %s" (car (split-string head "\r?\n")))
            (claude-remote-link-failed (concat head "\n\n" text))
            ;; A wrong or deleted key waits long; a gateway that is down (502) is tried again soon
            (process-put proc 'refused (string-match-p "\\`HTTP/[0-9.]+ 40[13]" head))
            (process-put proc 'reason (car (split-string head "\r?\n")))
            (delete-process proc)
            (setq text nil)))))
    (when text
      (let ((parsed (claude-remote--parse-events text)))
        (process-put proc 'pending (cdr parsed))
        (when (car parsed) (neomoon-remote-enqueue (car parsed)))))))

(defcustom claude-remote-stream-idle 70
  "Seconds the open stream may stay silent before it is taken for dead and opened
again.
The gateway sends a beat every 25 s; a connection the phone's sleep cut gets no
FIN and no error, so without this it would stay \"connected\" and hear nothing
until a restart."
  :type 'integer)

(defun claude-remote--drop-pool ()
  "Delete the connections url.el keeps for reuse: it pools every answered one,
keep-alive or not, and one the network cut while the phone slept fails the next
request on it."
  (when (boundp 'url-http-open-connections)
    (maphash (lambda (_k procs)
               (dolist (p procs) (when (processp p) (set-process-sentinel p #'ignore) (delete-process p))))
             url-http-open-connections)
    (clrhash url-http-open-connections)))

(defun claude-remote--down (proc reason)
  "The stream PROC ended for REASON: log it, drop what rode on the old network, try
again."
  (setq claude-remote-connected nil)
  (force-mode-line-update t)
  (neomoon-clock-dirty 'claude-remote-countdown)
  (run-hooks 'claude-remote-disconnected-hook)
  (when (eq proc claude-remote--process)
    (setq claude-remote--process nil)
    (unless claude-remote--lost (setq claude-remote--lost (cons (float-time) 0)))
    (claude-remote--drop-pool)
    (unless (process-get proc 'refused) (claude-remote-link-failed reason))
    (let ((delay (claude-remote--reconnect (process-get proc 'refused))))
      (message "claude-remote: stream lost (%s), reconnecting in %d s" reason delay))))

(defun claude-remote--sentinel (proc what)
  (unless (process-live-p proc)
    (claude-remote--down proc (or (process-get proc 'reason) (string-trim what)))))

(defun claude-remote--watch ()
  "Drop the open stream when it heard nothing for `claude-remote-stream-idle'
seconds."
  (let ((proc claude-remote--process))
    (if (not (process-live-p proc))
        (neomoon-sched-cancel 'remote-watchdog)
      (let ((quiet (- (float-time) (or (process-get proc 'heard) 0))))
        (when (> quiet claude-remote-stream-idle)
          (set-process-sentinel proc #'ignore)
          (delete-process proc)
          (claude-remote--down proc (format "silent for %d s" quiet)))))))

(defun claude-remote--back ()
  "The stream answered 200: log a recovery, and resend at once a send that rode on
the old connection."
  (when-let* ((lost claude-remote--lost))
    (setq claude-remote--lost nil)
    (message "claude-remote: stream back after %d s, %d tries" (- (float-time) (car lost)) (cdr lost))
    (claude-remote--abandon-send "in flight across the reconnect")))

(defun claude-remote--reconnect (&optional slow)
  "Try the stream again after a pause that grows to a minute (five with SLOW, a
refusal).
Return the pause."
  (neomoon-sched-cancel 'remote-reconnect)
  (let ((delay (if slow 300 claude-remote--retry)))
    (neomoon-sched-after-idle 0 #'claude-remote--connect 'remote-reconnect
                              :wait delay :always t)
    (setq claude-remote--retry (min 60 (* 2 claude-remote--retry)))
    delay))

(defvar claude-remote--addr nil
  "The gateway's address from the last open stream: (HOST . ADDRESS), or (nil).
DNS is synchronous on Android, so a known address is dialled instead of the
name; the name is still what the certificate is checked for.")

(defun claude-remote--addr-file () (claude-remote--path "gateway-addr"))

(defun claude-remote--addr-for (host)
  "The remembered address of HOST, or HOST itself."
  (unless claude-remote--addr
    (setq claude-remote--addr
          (or (ignore-errors
                (let ((file (claude-remote--addr-file)))
                  (and (file-readable-p file)
                       (with-temp-buffer (insert-file-contents file) (read (current-buffer))))))
              '(nil))))
  (if (equal (car claude-remote--addr) host) (cdr claude-remote--addr) host))

(defun claude-remote--addr-remember (host proc)
  "Remember the address PROC reached for HOST, unless HOST already is one."
  (let ((remote (process-contact proc :remote)))
    (when (and (vectorp remote) (not (string-match-p "\\`[0-9.:]+\\'" host)))
      (let ((addr (format-network-address remote t)))
        (unless (equal claude-remote--addr (cons host addr))
          (setq claude-remote--addr (cons host addr))
          (ignore-errors
            (make-directory (claude-remote--path) t)
            (with-temp-file (claude-remote--addr-file) (prin1 claude-remote--addr (current-buffer)))))))))

(defun claude-remote--addr-forget ()
  (setq claude-remote--addr '(nil))
  (ignore-errors (delete-file (claude-remote--addr-file))))

(defun claude-remote--connect-sentinel (proc what)
  "The sentinel of a stream still connecting: on open, check the TLS peer and
send the request; on failure, hand over to `claude-remote--down'."
  (cond
   ((process-get proc 'sent) (claude-remote--sentinel proc what))
   ((eq (process-status proc) 'open)
    (let ((host (process-get proc 'host)))
      ;; the handshake already ran against the pinned CA only; NSM checks its result as
      ;; `open-network-stream' does, under the same strict settings
      (if (not (claude-remote--verify proc))
          (let ((reason "TLS handshake failed: the proxy's certificate does not match the pinned CA; pair again"))
            (process-put proc 'sent t)
            (set-process-sentinel proc #'ignore)
            (delete-process proc)
            (claude-remote--down proc reason))
        (process-put proc 'sent t)
        (process-put proc 'heard (float-time))
        (claude-remote--addr-remember host proc)
        (set-process-sentinel proc #'claude-remote--sentinel)
        (process-send-string proc (process-get proc 'request)))))
   ((not (process-live-p proc))
    (claude-remote--addr-forget)
    (process-put proc 'sent t)
    (claude-remote--down
     proc (format "cannot connect (%s; if the gateway's CA changed, pair again)" (string-trim what))))))

(defun claude-remote--connect-poll (proc)
  "Watch the connecting PROC: Emacs does not run the sentinel when a TLS
handshake fails after a non-blocking connect, so look at the status every
second until it is past connecting."
  (cond ((or (not (eq proc claude-remote--process)) (process-get proc 'sent))
         (neomoon-sched-cancel 'remote-connect-poll))
        ((not (eq (process-status proc) 'connect))
         (neomoon-sched-cancel 'remote-connect-poll)
         (claude-remote--connect-sentinel proc (format "%s" (process-status proc))))))

(defun claude-remote--connect ()
  "Open the stream from `claude-remote--cursor' without blocking: the socket
and its TLS handshake finish in `claude-remote--connect-sentinel', which sends
the request.  HTTP/1.0, so the body is not chunked."
  (unless (process-live-p claude-remote--process)
    (when claude-remote--lost (cl-incf (cdr claude-remote--lost)))
    (let* ((u (url-generic-parse-url claude-remote-url))
           (tls (equal (url-type u) "https"))
           (host (url-host u)) (port (url-port u))
           (path (concat (file-name-as-directory (url-filename u)) "stream?since="
                         (url-hexify-string (or claude-remote--cursor "")))))
      (condition-case err
          (let ((proc (claude-remote--open "claude-remote" host port tls
                                           #'claude-remote--filter #'claude-remote--connect-sentinel)))
            (process-put proc 'request
                         (concat "GET " path " HTTP/1.0\r\nHost: " host "\r\nAccept: text/event-stream\r\n"
                                 (mapconcat (lambda (h) (format "%s: %s\r\n" (car h) (cdr h))) (claude-remote--headers) "")
                                 "\r\n"))
            (setq claude-remote--process proc)
            (process-put proc 'heard (float-time))
            ;; both are connection timeouts: they fire on time, busy or not
            (neomoon-sched-every 1 (lambda () (claude-remote--connect-poll proc))
                                 'remote-connect-poll :always t)
            (neomoon-sched-every 10 #'claude-remote--watch 'remote-watchdog :always t))
        (error (message "claude-remote: cannot reach the gateway: %s" (error-message-string err))
               (claude-remote--addr-forget)
               (claude-remote-link-failed (error-message-string err))
               (claude-remote--reconnect))))))

(defun claude-remote--role-names (names)
  "The snapshot's NAMES plist (:role \"Name\") as an alist keyed by role string."
  (cl-loop for (k v) on names by #'cddr
           collect (cons (substring (symbol-name k) 1) v)))

(defun claude-remote--names-set (names)
  "Take NAMES, an alist (ROLE . NAME), as the role names.
The manager's name is the agent's.  Without a roles file on the phone these
are the only source of the names."
  (when names
    (setq claude-role-names names)
    (when-let* ((name (cdr (assoc "manager" names))) ((stringp name)) ((not (string-empty-p name))))
      (setq claude-agent-name name))))

(defun claude-remote--snapshot (first)
  "Draw from /snapshot: hand on the records not seen (FIRST: only remember them),
then stream."
  (claude-remote--try
   (lambda (err) (message "claude-remote: snapshot failed: %s" err) (claude-remote--reconnect))
   "GET" "snapshot" nil
   (lambda (reply)
     (let ((snap (cdr reply)))
       (if (not (eql (car reply) 200))
           (progn (message "claude-remote: snapshot failed (%s)" (car reply)) (claude-remote--reconnect))
         (seq-do (lambda (rec) (claude-remote--handle rec first)) (plist-get snap :records))
         ;; The answers to widgets, history for a phone that joins late, are state, not events
         (seq-do (lambda (rec) (claude-remote--widget (plist-get rec :data))) (plist-get snap :widgets))
         (setq claude-remote--cursor (plist-get snap :cursor)
               claude-remote--device (plist-get snap :device)
               claude-remote--roles (append (plist-get snap :roles) nil)
               claude-remote--boxes (append (plist-get snap :boxes) nil))
         ;; The gateway's names already carry the host's agent name as the manager's
         (claude-remote--names-set (claude-remote--role-names (plist-get snap :names)))
         (claude-remote--state-save)
         ;; not lost but replaced: no reconnect from its sentinel
         (let ((old claude-remote--process))
           (setq claude-remote--process nil)
           (when (process-live-p old) (delete-process old)))
         (claude-remote--connect))))))

;;; Android

;; On Android Emacs (`system-type' android) Neomoon always takes the narrow layout (one
;; main window with a tab line to the board, stage and todos), Neomoon's buffers are drawn at
;; `claude-remote-text-scale', and alarms to the user become Android notifications when this
;; device gets them: it was given the alarms permission, or the user acted from it lately.
;; Touch needs nothing of its own: a tap is mouse-1 on a button, which is a widget click.

(defcustom claude-remote-text-scale 1
  "The `text-scale-mode' step of Neomoon's buffers on a phone."
  :type 'integer)

(defcustom claude-remote-active-window 1800
  "Seconds after this device's last action during which alarms to the user notify
here."
  :type 'integer)

(defvar claude-remote--alarm-tail nil)
(defvar neomoon-layout-narrow-width)
(defvar neomoon-layout-narrow-views)
(defvar neomoon-layout-transcript-function)
(defvar neomoon-layout-compose-function)
(declare-function claude-remote-home-compose-idle "claude-remote-home")
(declare-function claude-remote-home-stage-fill "claude-remote-home")
(declare-function claude-remote-home-soon "claude-remote-home")
(defvar widgetry-svg)
(defvar widgetry-touch-scale)
(defvar neomoon-layout-phone)
(defvar claude-transcript-phone)
(defvar neomoon-layout-compose-lines)
(defvar neomoon-layout-tabs-function)
(defvar neomoon-layout-phone-header)
(declare-function claude-remote-home-tabs "claude-remote-home")
(declare-function claude-remote-home-strip "claude-remote-home")

(defconst claude-remote--mode-hooks
  '(claude-transcript-mode-hook claude-board-mode-hook claude-events-mode-hook
    neomoon-stage-mode-hook claude-todos-view-mode-hook claude-agent-mode-hook))

(defun claude-remote--scale ()
  (text-scale-set claude-remote-text-scale))

(defun claude-remote--active-p ()
  "Non-nil when alarms to the user should notify on this device."
  (or (plist-get claude-remote--device :alarms)
      (when-let* ((attrs (file-attributes (claude-remote--path "sent" "last"))))
        (< (- (float-time) (float-time (file-attribute-modification-time attrs)))
           claude-remote-active-window))))

(defun claude-remote--notify (m)
  (when (and (fboundp 'android-notifications-notify) (claude-remote--active-p))
    (android-notifications-notify
     :title (format "%s: %s" (or (plist-get m :from) "homun") (or (plist-get m :alarm) "alarm"))
     :body (or (plist-get m :msg) "") :group "homun" :replaces-id 0)))

(defconst claude-remote--no-python
  '("sh" "-c" "cat >/dev/null; echo 'Not available on the phone: it has no python3 (use Compose)' >&2; exit 1")
  "Stands in for Neomoon's python3 helpers on a remote Neomoon, which has none.")

(defvar claude-compose-program)
(defvar claude-transcript-widget-sender)
(defvar claude-compose-mechanic-program)
(defvar claude-transcript-reply-program)
(defvar claude-links-command)

(defconst claude-remote-compose-lines 5
  "Text lines of the phone's compose window, below its header line with Send.")

;;; Momentum scrolling
;; touch-screen.el scrolls while the finger moves and stops with it; it has no momentum (Emacs
;; 31.1; pixel-scroll's own momentum only follows touchpad scroll-end events).  The drag goes
;; through `touch-screen-handle-scroll', which calls `pixel-scroll-precision-scroll-down-page'
;; (or -up-page) with the event's pixels; the glide steps through the same call at the display
;; rate on a timer of its own that ends with it.  Its speed comes from the timed finger deltas
;; of the last `claude-remote-glide-window' seconds and decays exponentially like Android's fling.

(defvar claude-remote-glide-friction 1.2
  "Glide decay rate per second: the speed is multiplied by exp(-friction * dt).
Lower glides longer.")
(defvar claude-remote-glide-gain 1.0 "How much of the finger's speed at the lift the glide starts with.")
(defvar claude-remote-glide-window 0.08 "Seconds of finger movement before the lift the speed is taken from.")
(defvar claude-remote-glide-stop 20.0 "Speed in px/s below which the glide stops.")
(defvar claude-remote-glide-step 0.016 "Seconds between glide steps (the display rate).")

(defvar claude-remote--glide-samples nil "Finger deltas as (TIME . DY), newest first.")
(defvar claude-remote--glide-speed 0.0 "Glide speed in px/s (negative: up).")
(defvar claude-remote--glide-carry 0.0
  "Glide speed left when a finger caught it; a flick the same way adds it back.")
(defvar claude-remote--glide-rest 0.0 "Sub-pixel remainder of the glide not scrolled yet.")
(defvar claude-remote--glide-last nil "Time of the last glide step.")
(defvar claude-remote--glide-window nil "Window the glide scrolls.")
(defvar claude-remote--glide-timer nil "The glide's step timer while it runs.")
(defvar touch-screen-current-tool)
(defvar touch-screen-precision-scroll)

(defun claude-remote--glide-velocity (samples)
  "Finger speed in px/s from SAMPLES, (TIME . DY) newest first, over the glide
window.
The oldest delta in the window only marks its start time.  Nil without two timed
samples."
  (let* ((now (caar samples))
         (recent (seq-take-while (lambda (s) (<= (- now (car s)) claude-remote-glide-window)) samples))
         (span (and (cdr recent) (- now (car (car (last recent)))))))
    (when (and span (> span 0.001))
      (/ (apply #'+ (mapcar #'cdr (butlast recent))) span))))

(defun claude-remote--glide-decay (speed dt)
  "SPEED after DT seconds of friction, or 0.0 once below
`claude-remote-glide-stop'."
  (let ((v (* speed (exp (- (* claude-remote-glide-friction dt))))))
    (if (< (abs v) claude-remote-glide-stop) 0.0 v)))

(defun claude-remote--glide-end ()
  "Stop the glide and its timer."
  (neomoon-sched-cancel 'remote-glide)
  (setq claude-remote--glide-timer nil claude-remote--glide-speed 0.0
        claude-remote--glide-carry 0.0 claude-remote--glide-rest 0.0
        claude-remote--glide-samples nil))

(defun claude-remote--glide-lift (now)
  "The finger lifted at NOW: start the glide from its speed, adding a caught one
the same way."
  (let ((v (if (> (- now (caar claude-remote--glide-samples)) claude-remote-glide-window) 0.0 ; held still
             (* claude-remote-glide-gain (or (claude-remote--glide-velocity claude-remote--glide-samples) 0.0)))))
    (when (> (* v claude-remote--glide-carry) 0) (setq v (+ v claude-remote--glide-carry)))
    (setq claude-remote--glide-speed v claude-remote--glide-carry 0.0
          claude-remote--glide-rest 0.0 claude-remote--glide-samples nil
          claude-remote--glide-last now)))

(defun claude-remote--glide-tick (&optional now)
  "One glide step at NOW (default the current time).  Return non-nil while the
glide goes on."
  (let ((now (or now (float-time))))
    (cond
     ((neomoon-touching-p)                ; finger down: the touch scrolls, keep the speed
      (unless (zerop claude-remote--glide-speed)
        (setq claude-remote--glide-carry claude-remote--glide-speed
              claude-remote--glide-speed 0.0))
      t)
     (claude-remote--glide-samples (claude-remote--glide-lift now) t)
     ((or (zerop claude-remote--glide-speed) (not (window-live-p claude-remote--glide-window)))
      (claude-remote--glide-end)
      nil)
     (t (let* ((dt (min 0.05 (- now claude-remote--glide-last)))
               (v (claude-remote--glide-decay claude-remote--glide-speed dt))
               (px (+ claude-remote--glide-rest (* 0.5 (+ v claude-remote--glide-speed) dt)))
               (dy (truncate px)))
          (setq claude-remote--glide-rest (- px dy)
                claude-remote--glide-speed v
                claude-remote--glide-last now)
          (unless (zerop dy)
            (with-selected-window claude-remote--glide-window
              (condition-case nil
                  (if (> dy 0) (pixel-scroll-precision-scroll-down-page dy)
                    (pixel-scroll-precision-scroll-up-page (- dy)))
                ((beginning-of-buffer end-of-buffer) (setq claude-remote--glide-speed 0.0)))))
          t)))))

(defvar claude-remote--glide-cost 0.0 "Seconds the last glide step took.")

(defun claude-remote--glide-run ()
  "Timer function: step the glide, ending the timer with it.
A frame budget: a step comes no sooner than the step period nor than twice the
last step's cost after the previous one, so a slow scroll never queues steps
behind itself (the glide integrates by elapsed time, so fewer steps lose no
distance)."
  (let ((now (float-time)))
    (when (or (null claude-remote--glide-last)
              (>= (- now claude-remote--glide-last)
                  (max (* 0.9 claude-remote-glide-step) (* 2 claude-remote--glide-cost))))
      (unless (claude-remote--glide-tick now) (claude-remote--glide-end))
      (setq claude-remote--glide-cost (- (float-time) now)))))

(defun claude-remote--glide-note (event &optional time)
  "Advice for `touch-screen-scroll': record EVENT's delta at TIME for the glide."
  (setq claude-remote--glide-window (nth 1 event))
  (push (cons (or time (float-time)) (nth 3 event)) claude-remote--glide-samples)
  (when (nthcdr 16 claude-remote--glide-samples) (setcdr (nthcdr 15 claude-remote--glide-samples) nil))
  (unless claude-remote--glide-timer
    ;; the glide itself scrolls, which counts as input: it must run while "busy"
    (setq claude-remote--glide-timer
          (neomoon-sched-every claude-remote-glide-step #'claude-remote--glide-run 'remote-glide
                               :always t))))

(defun claude-remote--countdown-tick (&optional _snap)
  "Redraw the mode lines while disconnected (the retry countdown), not while the
user types (idle under half a second skips the frame).  Only the selected
window's buffer is marked, not every window.  Non-nil only while disconnected,
so the clock stops once connected; `claude-remote--down' wakes it again."
  (unless claude-remote-connected
    (when (and (current-idle-time) (>= (float-time (current-idle-time)) 0.5))
      (with-current-buffer (window-buffer (selected-window))
        (force-mode-line-update))))
  (not claude-remote-connected))

(declare-function claude-errwatch-record "claude-errwatch")

(defun claude-remote--scroll-guard (fn &rest args)
  "Around advice for the pixel scroll page commands on the phone.
In a read-only page point goes to the window's middle row first: pixel-scroll
drags it along the edge the text leaves by, and next to a tall button row there
redisplay took it for out of view and recentered, a jump of half a window (text
being written keeps its point).
A window whose start marker died (\"Marker does not point anywhere\" from
`pos-visible-in-window-p') has its start and point set again, which re-seats the
markers without reading them (`set-window-buffer' reads them and fails the same
way), and the scroll is dropped.  Each one is recorded through errwatch, so the
cause stays visible; the end-of-buffer signals still pass."
  (condition-case err
      (progn (when-let* ((buffer-read-only)
                         (middle (posn-point (posn-at-x-y 0 (/ (window-body-height nil t) 2)))))
               (goto-char middle))
             (apply fn args))
    ((beginning-of-buffer end-of-buffer) (signal (car err) (cdr err)))
    (error (let ((window (selected-window)))
             (set-window-start window (point-min) t)
             (set-window-point window (point))
             (when (fboundp 'claude-errwatch-record)
               (claude-errwatch-record "error" "claude-remote--scroll-guard" err
                                       (list (format "%S" window) (buffer-name)))))
           nil)))

(defvar touch-screen-current-timer)
(defvar touch-screen-aux-tool)

(defun claude-remote--touch-drop-dead (&rest _)
  "Before advice for `touch-screen-handle-touch': forget a touch of a dead window.
touch-screen.el keeps the window a touch began in and reads its edges at every
move of that finger; a layout rebuilt under the finger deletes it, and each move
then failed with \"not a live window\".  The touch ends the way touch-screen.el
ends one whose tool vanished: no click, no long press."
  (let ((window (nth 1 touch-screen-current-tool)))
    (when (and (windowp window) (not (window-live-p window)))
      (when (timerp touch-screen-current-timer) (cancel-timer touch-screen-current-timer))
      (setq touch-screen-current-timer nil touch-screen-current-tool nil
            touch-screen-aux-tool nil))))
;; At load, not in a setup function: a live reload of this file installs it on a running phone.
(advice-add 'touch-screen-handle-touch :before #'claude-remote--touch-drop-dead)

(defun claude-remote--touch-up-guard (fn &rest args)
  "Around advice for `touch-screen-handle-point-up': a lift on a window divider or
a window that changed under the finger hands nil edges or a nil position to
touch-screen.el (\"number-or-marker-p, nil\", `get-text-property' on nil).  The
touch is dropped like a lift on a dead window, and the fault is recorded."
  (condition-case err (apply fn args)
    (wrong-type-argument
     (setq touch-screen-current-tool nil touch-screen-aux-tool nil)
     (when (timerp touch-screen-current-timer) (cancel-timer touch-screen-current-timer))
     (setq touch-screen-current-timer nil)
     (when (fboundp 'claude-errwatch-record)
       (claude-errwatch-record "error" "claude-remote--touch-up-guard" err nil))
     nil)))
(advice-add 'touch-screen-handle-point-up :around #'claude-remote--touch-up-guard)

(defvar claude-remote--scroll-owed 0
  "Finger pixels (DY) of drag events skipped for newer ones, not scrolled yet.")
(defvar claude-remote--scroll-skips 0 "Drag events skipped in a row.")
(defconst claude-remote--scroll-max-skips 3
  "Most drag events skipped in a row, so the view never trails the finger by more.")

(defun claude-remote--scroll-coalesce (fn event)
  "Around advice for `touch-screen-scroll': one scroll per redisplay.
A drag event that arrives while input is already waiting only adds its pixels
to `claude-remote--scroll-owed'; the next event scrolls them all at once, so a
flood of events costs one redisplay rather than one each (~235 ms on the phone).
With no live touch tool (finger lifted, touch ended) the original would `setcar'
nil, so the owed pixels are dropped and the event is ignored."
  (cond
   ((null touch-screen-current-tool) (claude-remote--scroll-reset))
   ((and (input-pending-p)
         (< claude-remote--scroll-skips claude-remote--scroll-max-skips))
    (setq claude-remote--scroll-skips (1+ claude-remote--scroll-skips)
          claude-remote--scroll-owed (+ claude-remote--scroll-owed (nth 3 event))))
   (t (let ((owed claude-remote--scroll-owed))
        (claude-remote--scroll-reset)
        (funcall fn (if (zerop owed) event
                      (append (take 3 event) (list (+ owed (nth 3 event))) (nthcdr 4 event))))))))

(defun claude-remote--scroll-reset (&rest _)
  "Forget skipped drag events; a touch ended."
  (setq claude-remote--scroll-skips 0 claude-remote--scroll-owed 0))
(advice-add 'touch-screen-handle-point-up :before #'claude-remote--scroll-reset)

(defun claude-remote-momentum-setup ()
  "Pixel-wise touch scrolling that keeps gliding after the finger lifts."
  (setq touch-screen-precision-scroll t
        ;; a redisplay that still finds point out of view scrolls just enough, it
        ;; never recenters (a transcript redrawn mid-scroll jumped half a window)
        scroll-conservatively 101)
  (pixel-scroll-precision-mode 1)
  (dolist (f '(pixel-scroll-precision-scroll-down-page pixel-scroll-precision-scroll-up-page))
    (advice-add f :around #'claude-remote--scroll-guard))
  (advice-add 'touch-screen-scroll :around #'claude-remote--scroll-coalesce)
  (advice-add 'touch-screen-scroll :before #'claude-remote--glide-note)
  (require 'claude-remote-swipe)
  (claude-remote-swipe-setup))

(defun claude-remote--no-paren ()
  "Turn `show-paren-mode' off in this buffer."
  (show-paren-local-mode -1))

(defun claude-remote-android-setup ()
  "Narrow layout, text scale, and notifications for alarms to the user."
  (setq widgetry-touch-scale 1 ; every text widget a thumb-sized target
        neomoon-layout-phone t claude-transcript-phone t widgetry-no-keyboard t
        neomoon-layout-compose-lines claude-remote-compose-lines
        neomoon-layout-narrow-width most-positive-fixnum
        ;; Android's SVG renderer draws no text: widgets as text
        widgetry-svg nil)
  ;; no wrap arrows in the fringe: on a phone they only cost width
  (setq-default fringe-indicator-alist
                (append '((continuation nil nil) (truncation nil nil))
                        (assq-delete-all 'truncation
                                         (assq-delete-all 'continuation
                                                          (copy-alist (default-value 'fringe-indicator-alist))))))
  ;; the transcript is the streamed file; one tab strip, no window commands needed
  (require 'claude-transcript)
  (setq neomoon-layout-transcript-function
        (lambda () (claude-transcript-open (or (claude-remote-transcript-file) (user-error "No transcript streamed yet"))))
        neomoon-layout-compose-function #'claude-remote-home-compose-idle
        neomoon-layout-stage-function #'claude-remote-home-stage-fill
        neomoon-layout-narrow-views
        (append (seq-remove (lambda (v) (member (car v) '("Todos" "Stage" "Home" "Close"))) neomoon-layout-narrow-views)
                '(("Home" . claude-remote-home) ("Close" . (lambda () (claude-remote--stage-open nil))))))
  (setq-default mode-line-format nil)
  ;; the strip on top of the main window and the Talk, Board and Status tabs under it
  (setq neomoon-layout-tabs-function #'claude-remote-home-tabs
        neomoon-layout-phone-header '(:eval (claude-remote-home-strip)))
  ;; paren matching scans on every move: too slow on the phone's compose box
  (add-hook 'claude-compose-mode-hook #'claude-remote--no-paren)
  (neomoon-clock-register 'claude-remote-countdown #'claude-remote--countdown-tick 1) ; retry countdown
  (claude-remote-momentum-setup)
  ;; The helpers that shell out to python3 do not exist here: a clear message instead of
  ;; `file-missing: Searching for program: python3'
  (setq claude-transcript-widget-sender #'claude-remote--widget-send
        claude-compose-program claude-remote--no-python
        claude-compose-mechanic-program claude-remote--no-python
        claude-transcript-reply-program claude-remote--no-python
        claude-links-command claude-remote--no-python)
  (with-eval-after-load 'claude-errwatch
    (advice-add 'claude-errwatch--send-mechanic :override
                (lambda (&rest _) (message "Not available on the phone: no mechanic requests from here"))))
  (claude-remote-popups-setup)
  (dolist (hook claude-remote--mode-hooks) (add-hook hook #'claude-remote--scale))
  (unless claude-remote--alarm-tail
    (setq claude-remote--alarm-tail
          (claude-bus-tail (claude-bus-path "user" "inbox.jsonl") #'claude-remote--notify))))

;;; Popup buffers and extra windows

(defconst claude-remote-hidden-buffers
  "\\`\\*\\(?:Messages\\|Warnings\\|Compile-Log\\|Backtrace\\|Async-native-compile-log\\|Native-compile-Log\\)\\*\\'"
  "Buffers that never get a window on the phone: the report sends them to the
gateway.")

(defun claude-remote--close-window (window)
  "Close WINDOW, or bury its buffer when it is alone."
  (when (window-live-p window)
    (with-selected-window window
      (or (ignore-errors (delete-window window))
          (quit-window)))))

(defun claude-remote--close-header ()
  "A Close pill for the header line of the selected window, which is the one being
drawn."
  (let ((window (selected-window)))
    (concat " " (neomoon-button "Close" 'secondary (lambda () (claude-remote--close-window window)) t))))

(defun claude-remote--close-pills (&rest _)
  "Give every window that is no Neomoon region the Close pill, so any extra window
can be closed with a tap."
  (dolist (window (window-list nil 'no-minibuf))
    (unless (window-parameter window 'neomoon-region)
      (unless (window-parameter window 'header-line-format)
        (set-window-parameter window 'header-line-format '(:eval (claude-remote--close-header)))))))

(defun claude-remote-popups-setup ()
  "Keep log and error buffers off the phone's screen; offer Close on other windows."
  (add-to-list 'display-buffer-alist
               `(,claude-remote-hidden-buffers display-buffer-no-window (allow-no-window . t)))
  (add-hook 'window-configuration-change-hook #'claude-remote--close-pills))

;;; The transport

(defun claude-remote--user-write (role text)
  "Queue TEXT for ROLE: a local copy in the user directory shows it queued until it
is sent."
  (let ((id (neomoon-data-id)))
    (claude-bus--write-atomic (expand-file-name id (claude-bus-user-dir role)) text)
    (claude-remote-act "compose" (list :role (format "%s" role) :text text) nil
                       (lambda (res) (when (plist-get res :ok) (message "Delivered to %s" role)))
                       id)
    id))

(defun claude-remote--widget-send (text done failed _attrs)
  "Send a transcript widget's TEXT to the manager through the gateway, as Compose
does.
The text already names the widget and its value; DONE when queued, FAILED when
it cannot be."
  (condition-case err
      (progn (claude-remote--user-write (or (bound-and-true-p claude-remote-home-role) "manager") text)
             (message "Sent")
             (funcall done))
    (error (message "Not sent: %s" (error-message-string err))
           (when failed (funcall failed)))))

(defconst claude-remote-transport
  (list :tail (lambda (file handler)
                (let ((cell (cons file handler))) (push cell claude-remote--tails) cell))
        :untail (lambda (cell) (setq claude-remote--tails (delq cell claude-remote--tails)))
        :send (lambda (to alarm msg) (claude-remote-act "alarm" (list :to to :alarm alarm :msg msg)) "sent")
        :user-write #'claude-remote--user-write
        :reader-ok (lambda (_role) t)
        :roles (lambda () claude-remote--roles))
  "The `claude-bus-transport' of a remote Neomoon.")

;;;###autoload
(defun claude-remote-start ()
  "Run Neomoon in this Emacs through the gateway at `claude-remote-url'."
  (interactive)
  (unless (and claude-remote-url claude-remote-key)
    (user-error "Not paired: Pair phone in the desktop Neomoon, then its init.el line"))
  (setq claude-bus-dir (claude-remote--path "bus")
        claude-bus-device (neomoon-device-id claude-remote-device)
        claude-bus-transport claude-remote-transport
        neomoon-stage-dir (claude-remote--path "stage")
        claude-approve-answer-function #'claude-remote--approve-answer
        claude-remote-state-file (claude-remote--path "state.eld"))
  (claude-bus--mkdir claude-bus-dir)
  (neomoon-stage-load)
  (claude-remote--arm-loaded)
  (claude-remote--state-load)
  (when (eq system-type 'android) (claude-remote-android-setup))
  (if claude-remote--cursor (claude-remote--connect) (claude-remote--snapshot t)))

;;; Fonts

;; Desktop Neomoon's mono face and a symbols fallback, fetched from GET /fonts into the
;; directory Emacs on Android scans for user fonts (~/fonts) when their sha256 differs.

(defconst claude-remote-font-family "JetBrains Mono" "The desktop Neomoon's default face.")
(defconst claude-remote-font-symbols
  '("Neomoon Symbols" "Symbols Nerd Font Mono" "Noto Sans Symbols" "Noto Sans Symbols 2")
  "Fallback families for symbols, most wanted first.
Neomoon Symbols is fonts/NeomoonSymbols.ttf: Noto Sans Symbols 2 (OFL) as
TrueType outlines (Android Emacs cannot draw the CFF .otf), cut to the
glyphs the phone UI uses.")

(defun claude-remote--font-frames (body)
  "The (SHA NAME . BYTES) frames of the unibyte BODY of GET /fonts."
  (let ((pos 0) out)
    (while (string-match "\\([0-9a-f]\\{64\\}\\) \\([^ \n/]+\\) \\([0-9]+\\)\n" body pos)
      (let* ((start (match-end 0)) (len (string-to-number (match-string 3 body))))
        (push (cons (match-string 1 body) (cons (match-string 2 body) (substring body start (+ start len)))) out)
        (setq pos (+ start len 1))))
    (nreverse out)))

(defun claude-remote--font-install (frames dir)
  "Write the FRAMES whose file in DIR is missing or differs; the names written."
  (let (written)
    (dolist (f frames (nreverse written))
      (let ((file (expand-file-name (cadr f) dir)))
        (unless (and (file-exists-p file)
                     (equal (car f) (with-temp-buffer
                                      (set-buffer-multibyte nil)
                                      (insert-file-contents-literally file)
                                      (secure-hash 'sha256 (current-buffer)))))
          (make-directory dir t)
          (let ((coding-system-for-write 'binary)) (write-region (cddr f) nil file nil 'silent))
          (push (cadr f) written))))))

;; The phone's fonts do not all carry every symbol (Android Emacs may not see the fetched ones).
;; A display-table entry per missing glyph shows a covered look-alike, on the phone only.
(defconst claude-remote-glyph-map
  '((?↺ . ?→) (?⏺ . ?●) (?☐ . ?□) (?☑ . ?■) (?☰ . ?≡) (?⚙ . ?*) (?✎ . ?») (?➤ . ?▶)
    (?⏳ . ?⏸) (?⎘ . ?□) (?◉ . ?●) (?🫡 . ?✓)
    (?📄 . ?≡) (?🔍 . ?⊕) (?🌐 . ?◈) (?🧩 . ?⊞) (?✉ . ?»))
  "Glyphs the phone's fonts lack, each with the one drawn instead.")

(defconst claude-remote-glyph-ok
  "·•—–…‹›←→↓↔↗−∴⊕⊖⊞⊟▰▱▸⏸⋯⌘⏻─│┆┊┼┘┐┤└┌├┴┬▁▂▃▄▅▆▇█▉▊▋▌▍▎▏░▒▓■▪▲▶▾◀◆◈◌●○◔◑◕⏹✓✗⚠⠇⠋⠏⠙⠦⠧⠴⠸⠹⠼📱🔒🖥🧮□≡»*"
  "Every other non-ASCII glyph the phone UI uses: drawn by JetBrains Mono, Noto
Symbols or Noto Color Emoji.")

;; Emacs on Android draws only outline (glyf) fonts: sfnt.c reads no CBDT or COLR tables, so Noto
;; Color Emoji cannot be drawn.  The four marker emoji get a coloured text look-alike instead.
(defface claude-remote-marker-red '((t :inherit error)) "Marker 🔺." :group 'claude)
(defface claude-remote-marker-orange '((t :inherit warning)) "Marker 🔸." :group 'claude)
(defface claude-remote-marker-blue '((t :inherit font-lock-function-name-face)) "Marker 🔹." :group 'claude)
(defface claude-remote-marker-green '((t :inherit success)) "Marker 🐢." :group 'claude)

(defconst claude-remote-marker-map
  '((?🔺 ?▲ claude-remote-marker-red) (?🔸 ?◆ claude-remote-marker-orange)
    (?🔹 ?▪ claude-remote-marker-blue) (?🐢 ?✓ claude-remote-marker-green))
  "The marker emoji, each with the glyph and face drawn instead.")

(defconst claude-remote-emoji-fonts '("Neomoon Symbols" "Noto Sans Symbols 2" "Noto Sans Symbols")
  "Monochrome outline families for emoji and symbol ranges, most wanted first.")

(defconst claude-remote-emoji-font "Noto Emoji"
  "Monochrome glyf emoji family, fonts/NotoEmoji.ttf.
Put before Noto Color Emoji, whose bitmaps sfnt cannot draw.")

(defun claude-remote-glyphs-install ()
  "Show the look-alikes of `claude-remote-glyph-map' in place of the glyphs the
phone lacks."
  (unless standard-display-table (setq standard-display-table (make-display-table)))
  (pcase-dolist (`(,from ,to ,face) claude-remote-marker-map)
    (aset standard-display-table from
          (unless (char-displayable-p from) (vector (make-glyph-code to face)))))
  (pcase-dolist (`(,from . ,to) claude-remote-glyph-map)
    (aset standard-display-table from (vector to))))

(defun claude-remote--font-apply ()
  "Use the desktop's family and symbol fallbacks, those Emacs can see; non-nil when
the family is there."
  (let ((families (font-family-list)))
    (dolist (fam (reverse claude-remote-font-symbols))
      (when (member fam families)
        (set-fontset-font t 'symbol (font-spec :family fam) nil 'prepend)
        (set-fontset-font t 'unicode (font-spec :family fam) nil 'append)))
    (dolist (fam (reverse claude-remote-emoji-fonts))
      (when (member fam families)
        (dolist (target '(emoji symbol (#x1F300 . #x1FAFF) (#x2600 . #x27BF)))
          (set-fontset-font t target (font-spec :family fam) nil 'append))))
    ;; Noto Color Emoji is found but undrawable: Noto Emoji goes before it
    (when (member claude-remote-emoji-font families)
      (dolist (target '(emoji (#x1F300 . #x1FAFF)))
        (set-fontset-font t target (font-spec :family claude-remote-emoji-font) nil 'prepend)))
    (claude-remote-glyphs-install)
    (when (member claude-remote-font-family families)
      ;; Small faces name families the phone lacks (Noto Sans): pin the mono font to each glyph.
      (dolist (c (string-to-list claude-remote-glyph-ok))
        (when (> c 127) (set-fontset-font t (cons c c) (font-spec :family claude-remote-font-family) nil 'prepend)))
      (set-face-attribute 'default nil :family claude-remote-font-family)
      t)))

(defun claude-remote-fonts ()
  "Fetch the desktop's fonts into ~/fonts when they changed, then apply them."
  (interactive)
  (claude-remote--font-apply)
  (claude-remote--http
   "GET" "fonts" nil nil
   (lambda (reply)
     (when-let* (((eql (car reply) 200))
                 (written (claude-remote--font-install
                           (claude-remote--font-frames (cdr reply)) (expand-file-name "~/fonts/"))))
       (message (if (claude-remote--font-apply) "fonts installed" "fonts installed: restart Emacs"))))))

;;; Start

;; The bootstrap block in init.el (homun-init.el) fetches this code, sets the `claude-remote-'
;; url, key, device and CA variables and calls this; it also owns the update and repair commands.

;;;###autoload
(defun homun-remote-start ()
  "Start the remote Neomoon with the variables the bootstrap block set."
  (interactive)
  ;; neomoon.el is not sent here: load the saved settings the way it does (file under ~/claude/.services/emacs, which `homun-repair' leaves alone)
  (require 'claude-settings)
  (claude-settings-load)
  (require 'neomoon-apps)               ; the apps sit flat beside the core files in the cache
  (neomoon-apps-load)
  ;; the desktop Neomoon's theme (its init.el is not sent here either)
  (load-theme 'modus-vivendi t)
  (require 'neomoon-facelift)           ; always on, over the theme
  (menu-bar-mode -1)
  (tool-bar-mode -1) ; the phone's screen is for Neomoon
  ;; first, so that errors of the start itself wait in the queue for the stream
  (require 'claude-remote-report)
  (claude-remote-report-start)
  (when (boundp 'claude-errwatch-defer) (setq claude-errwatch-defer t))
  (claude-remote-start)
  ;; every remote client (phone or laptop) opens the home view; only the fonts are Android's
  (when (eq system-type 'android) (ignore-errors (claude-remote-fonts)))
  (claude-remote--home-open))

(defun claude-remote--home-open ()
  "Load the home view, hook its redraw and open it instead of the startup screen."
  (require 'claude-remote-home)
  (claude-remote-home-text-restore)
  (add-hook 'claude-remote-connected-hook #'claude-remote-home-draw)
  ;; from init.el: after the startup screen would have been drawn, instead of it
  (if after-init-time (claude-remote-home)
    (setq inhibit-startup-screen t)
    (add-hook 'emacs-startup-hook #'claude-remote-home 90)))

(defun claude-remote-stop ()
  "Close the stream; the bus goes back to local files."
  (interactive)
  (neomoon-sched-cancel 'remote-reconnect)
  (neomoon-sched-cancel 'remote-watchdog)
  (setq claude-remote--lost nil)
  (let ((proc claude-remote--process))
    (setq claude-remote--process nil)
    (when (process-live-p proc) (delete-process proc)))
  (setq claude-bus-transport nil claude-remote-connected nil
        claude-approve-answer-function nil))

(provide 'claude-remote)
;;; claude-remote.el ends here
