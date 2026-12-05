;;; claude-portal.el --- the host's OpenURI portal, kept reachable -*- lexical-binding: t -*-
;; Links open on the host through the OpenURI portal behind the homun-bus proxy
;; (/run/homun-bus/bus).  Emacs' own D-Bus cannot use it: libdbus claims uid 0 in AUTH
;; EXTERNAL, and the host bus, which sees the proxy's real uid, rejects it ("Did not receive a
;; reply").  gdbus (GLib) sends no uid and is let in, so every call is a gdbus subprocess:
;; asynchronous, and a fresh connection each time, so a restarted proxy heals by itself.
;;
;; Nothing polls: the portal is probed when a link is opened and after a failed call, and the
;; retry loop runs only while an outage lasts, then stops.  While it is down the mode line (and the phone's bottom line, through the glance) says
;; "links: reconnecting…", it retries every `claude-portal-retry' s (fetching gdbus when it is
;; missing), and a click waits in a queue that opens when the portal is back.  A link that
;; waited `claude-portal-patience' s is given up: said, copied to the kill ring.  An outage
;; longer than that is a failed self-repair and goes to the error watch, once.
;;; Code:

(require 'subr-x)
(declare-function claude-errwatch-record "claude-errwatch")

(defgroup claude-portal nil "The host's OpenURI portal." :group 'claude)
(defcustom claude-portal-retry 5 "Seconds between two repairs while down." :type 'integer)
(defcustom claude-portal-patience 30 "Seconds a click waits for the portal." :type 'integer)
(defcustom claude-portal-timeout 5 "Seconds one gdbus call may take." :type 'integer)

(defvar claude-portal-state 'unknown "ok, reconnecting or down; unknown before the first ping.")
(defvar claude-portal-since nil "When the outage began (`float-time'), or nil.")
(defvar claude-portal-error nil "The last failure's text, or nil.")
(defvar claude-portal--queue nil "Links waiting for the portal, (URL . TIME), oldest first.")
(defvar claude-portal--gdbus nil "The gdbus program, once found.")
(defvar claude-portal--fetch nil "The nix build fetching gdbus, while it runs.")
(defvar claude-portal--retry nil "The repair timer while down.")
(defvar claude-portal--pinging nil "Non-nil while a ping runs.")
(defvar claude-portal--reported nil "Non-nil once this outage went to the error watch.")

(defconst claude-portal-mode-string '(:eval (claude-portal-indicator))
  "The `global-mode-string' element.")

(defun claude-portal-indicator ()
  "\"links: reconnecting…\" while the portal is down, else empty."
  (pcase claude-portal-state
    ('reconnecting (propertize " links: reconnecting… " 'face 'warning))
    ('down (propertize " links: down " 'face 'error))
    (_ "")))

;;; gdbus

(defun claude-portal--fetch-gdbus ()
  "Fetch gdbus from nixpkgs once, in the background."
  (when (and (not claude-portal--fetch) (executable-find "nix"))
    (let ((out (generate-new-buffer " *claude-portal-fetch*"))
          (err (generate-new-buffer " *claude-portal-fetch-err*")))
      (setq claude-portal--fetch
            (make-process
             :name "claude-portal-fetch" :buffer out :stderr err :noquery t :connection-type 'pipe
             :command '("nix" "build" "--no-link" "--print-out-paths" "nixpkgs#glib.bin")
             :sentinel
             (lambda (p _)
               (unless (process-live-p p)
                 (let* ((dir (car (last (split-string (with-current-buffer out (buffer-string)) "\n" t))))
                        (bin (and dir (expand-file-name "bin/gdbus" dir))))
                   (when (and bin (file-executable-p bin)) (setq claude-portal--gdbus bin)))
                 (setq claude-portal--fetch nil)
                 (kill-buffer out)
                 (when (buffer-live-p err) (kill-buffer err))
                 (when claude-portal--gdbus (claude-portal-ping)))))))))

(defun claude-portal--program ()
  "The gdbus program, or nil after starting a fetch."
  (or (and claude-portal--gdbus (file-executable-p claude-portal--gdbus) claude-portal--gdbus)
      (setq claude-portal--gdbus (executable-find "gdbus"))
      (progn (claude-portal--fetch-gdbus) nil)))

(defun claude-portal--call (args done)
  "Run `gdbus call --session' with ARGS; DONE gets (ERROR OUTPUT), ERROR nil on
success."
  (if-let* ((gdbus (claude-portal--program)))
      (let ((out (generate-new-buffer " *claude-portal*")))
        (condition-case e
            (make-process
             :name "claude-portal" :buffer out :noquery t :connection-type 'pipe
             :command (append (list gdbus "call" "--session" "--timeout"
                                    (number-to-string claude-portal-timeout))
                              args)
             :sentinel (lambda (p _)
                         (unless (process-live-p p)
                           (let ((text (with-current-buffer out (string-trim (buffer-string)))))
                             (kill-buffer out)
                             (if (zerop (process-exit-status p))
                                 (funcall done nil text)
                               (funcall done (if (string-empty-p text) "gdbus failed" text) text))))))
          (error (kill-buffer out) (funcall done (error-message-string e) ""))))
    (funcall done "gdbus is being fetched" "")))

(defun claude-portal--string (s)
  "S as a GVariant string literal."
  (format "%S" (substring-no-properties s)))

;;; State

(defun claude-portal--redraw ()
  (force-mode-line-update t))

(defun claude-portal--up ()
  "The portal answers: clear the outage and open the queue."
  (let ((was claude-portal-state))
    (setq claude-portal-state 'ok claude-portal-since nil claude-portal-error nil
          claude-portal--reported nil)
    (when claude-portal--retry (cancel-timer claude-portal--retry) (setq claude-portal--retry nil))
    (unless (eq was 'ok) (claude-portal--redraw))
    (let ((queue claude-portal--queue))
      (setq claude-portal--queue nil)
      (dolist (item queue) (claude-portal--open (car item))))))

(defun claude-portal--down (why)
  "The portal failed for WHY: show it, retry soon, give up on links waited too
long."
  (let ((now (float-time)) (was claude-portal-state))
    (setq claude-portal-since (or claude-portal-since now) claude-portal-error why)
    (setq claude-portal-state (if (> (- now claude-portal-since) claude-portal-patience)
                                  'down 'reconnecting))
    (unless (eq was claude-portal-state) (claude-portal--redraw))
    (claude-portal--expire now)
    (when (and (eq claude-portal-state 'down) (not claude-portal--reported)
               (fboundp 'claude-errwatch-record))
      (setq claude-portal--reported t)
      (claude-errwatch-record "error" "claude-portal" (list 'portal-down why)))
    (unless claude-portal--retry
      (setq claude-portal--retry
            (run-at-time claude-portal-retry claude-portal-retry #'claude-portal-ping)))))

(defun claude-portal--give-up (url why)
  "Say URL could not be opened for WHY; copy it."
  (kill-new url)
  (message "Could not open %s on the host (%s); URL copied to the kill ring" url why))

(defun claude-portal--expire (now)
  "Give up the queued links older than `claude-portal-patience' at NOW."
  (let (keep)
    (dolist (item claude-portal--queue)
      (if (> (- now (cdr item)) claude-portal-patience)
          (claude-portal--give-up (car item) (or claude-portal-error "the portal is down"))
        (push item keep)))
    (setq claude-portal--queue (nreverse keep))))

(defun claude-portal--enqueue (url)
  (setq claude-portal--queue (append claude-portal--queue (list (cons url (float-time)))))
  (message "Links: reconnecting to the host, %s opens when it is back" url))

;;; Calls

(defun claude-portal-ping ()
  "Ask the bus whether the portal runs; heal or mark the outage."
  (interactive)
  (unless claude-portal--pinging
    (setq claude-portal--pinging t)
    (claude-portal--call
     '("--dest" "org.freedesktop.DBus" "--object-path" "/org/freedesktop/DBus"
       "--method" "org.freedesktop.DBus.NameHasOwner" "'org.freedesktop.portal.Desktop'")
     (lambda (err out)
       (setq claude-portal--pinging nil)
       (cond (err (claude-portal--down err))
             ((string-match-p "true" out) (claude-portal--up))
             (t (claude-portal--down "the host's portal is not running")))))))

(defun claude-portal--open (url)
  "Send OpenURI for URL; a failure queues it and starts the repair."
  (claude-portal--call
   (list "--dest" "org.freedesktop.portal.Desktop" "--object-path" "/org/freedesktop/portal/desktop"
         "--method" "org.freedesktop.portal.OpenURI.OpenURI"
         "''" (claude-portal--string url) "@a{sv} {}")
   (lambda (err _)
     (when err
       (claude-portal--enqueue url)
       (claude-portal--down err)))))

(defun claude-portal-open (url)
  "Open URL on the host now, or queue it while the portal is being repaired."
  (if (memq claude-portal-state '(reconnecting down))
      (progn (claude-portal--enqueue url) (claude-portal-ping))
    (claude-portal--open url)))

;;;###autoload
(defun claude-portal-start ()
  "Show the mode-line marker; idempotent."
  (add-to-list 'global-mode-string claude-portal-mode-string t))

(provide 'claude-portal)
;;; claude-portal.el ends here
