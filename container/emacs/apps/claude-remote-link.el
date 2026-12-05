;;; claude-remote-link.el --- what is wrong with the phone's link to the gateway -*- lexical-binding: t -*-

;; The phone's failures to reach the gateway are sorted into a few classes, each with one line
;; that says what is wrong and what to try.  The line is drawn in the phone's bottom line with a
;; "retry now" pill; when the link comes back, the outage is queued as an error record, which
;; the report flush sends to the gateway (a device-error alarm to the manager).

(require 'subr-x)
(require 'cl-lib)
(require 'neomoon-button)
(require 'neomoon-sched)
(declare-function claude-remote-report--push "claude-remote-report")
(declare-function claude-remote--connect "claude-remote")
(defvar claude-remote--retry)

(defvar claude-remote-link--fault nil
  "The fault now: (CLASS LINE SINCE TRIES RAW), or nil while the link is fine.")

(defconst claude-remote-link--classes
  '((proxy "\\bproxy password\\b" "Proxy has no password: set it on the host")
    (key "\\b40[13]\\b" "Key refused: pair this phone again")
    (gateway "\\b50[0-9]\\b" "Gateway error: it may be restarting, wait")
    (refused "refused" "Relay refuses: is the host relay up?")
    (tls "TLS handshake\\|certificate\\|\\bpin\\b" "Certificate changed: pair this phone again")
    (timeout "timed out\\|silent for\\|non-properly terminated\\|connection broken\\|-110"
             "No answer: is the VPN up?")
    (network "unreachable\\|not known\\|resolution\\|No address\\|abort\\|no route\\|network"
             "No network: check Wi-Fi or the VPN"))
  "Alist (CLASS REGEXP LINE), tried in order; the first regexp that matches wins.")

(defun claude-remote-link-classify (text)
  "The class of the failure TEXT as (CLASS . LINE)."
  (let ((case-fold-search t))
    (or (cl-loop for (class re line) in claude-remote-link--classes
                 when (string-match-p re text) return (cons class line))
        (cons 'other "Cannot reach the gateway: see the log"))))

(defun claude-remote-link-failed (text)
  "Record a failure with the raw TEXT; the time it began and the tries are kept."
  (let ((class (claude-remote-link-classify text)))
    (setq claude-remote-link--fault
          (list (car class) (cdr class)
                (or (nth 2 claude-remote-link--fault) (float-time))
                (1+ (or (nth 3 claude-remote-link--fault) 0))
                text))
    (force-mode-line-update t)))

(defun claude-remote-link-ok ()
  "The link works: when it was down, queue one error record about the outage."
  (when-let* ((fault claude-remote-link--fault))
    (setq claude-remote-link--fault nil)
    (force-mode-line-update t)
    (when (fboundp 'claude-remote-report--push)
      (let ((sig (format "link:%s:%s" (car fault) (format-time-string "%F"))))
        (claude-remote-report--push
         "error"
         (format "link down: %s (%s) for %d s, %d tries\n%s" (car fault) (nth 1 fault)
                 (round (- (float-time) (nth 2 fault))) (nth 3 fault) (nth 4 fault))
         :sig (secure-hash 'sha1 sig))))))

(defun claude-remote-link-retry ()
  "Try the gateway now, with the backoff back at its start."
  (interactive)
  (neomoon-sched-cancel 'remote-reconnect)
  (setq claude-remote--retry 2)
  (claude-remote--connect))

(defun claude-remote-link-line ()
  "The fault as one line with a retry now pill, or the empty string."
  (if-let* ((fault claude-remote-link--fault))
      (concat " " (propertize (nth 1 fault) 'face 'error) " "
              (neomoon-button "retry now" 'secondary#'claude-remote-link-retry t) " ")
    ""))

(provide 'claude-remote-link)
;;; claude-remote-link.el ends here
