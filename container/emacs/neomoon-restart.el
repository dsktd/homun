;;; neomoon-restart.el --- Tell the manager when the editor restarted  -*- lexical-binding: t; -*-

;; On exit (`kill-emacs-hook') the daemon writes last-exit.json in its service directory:
;; {at, reason, rev, neomacs}.  At start the file is read and replaced by a "running" marker, so
;; a start that finds the marker means the last run ended without the hook (crash or SIGKILL).
;; Once a frame is up (or after `neomoon-restart-wait' seconds) the active slot sends the manager
;; ONE `editor' alarm saying how it went down, for how long and what it runs, so the manager
;; can run its post-restart checks.

;;; Code:

(require 'json)
(require 'subr-x)
(require 'neomoon-slot)
(require 'neomoon-sched)

(defvar neomoon-restart-dir (or (bound-and-true-p claude-service-dir) user-emacs-directory)
  "Directory of last-exit.json.")
(defvar neomoon-restart-wait 60 "Seconds after which the alarm is sent even with no frame yet.")
(defvar neomoon-restart-send-function #'neomoon-restart--send
  "Called with the alarm text.")
(declare-function claude-errwatch-count-1h "claude-errwatch")
(declare-function claude-errwatch--rev "claude-errwatch")
(defvar claude-errwatch--rev)

(defun neomoon-restart--file () (expand-file-name "last-exit.json" neomoon-restart-dir))

(defun neomoon-restart--write (reason)
  "Replace last-exit.json with a record of REASON (temp file + rename)."
  (let ((file (neomoon-restart--file)) (tmp (make-temp-name (neomoon-restart--file))))
    (with-temp-file tmp
      (insert (json-encode `((at . ,(float-time)) (reason . ,reason)
                             (rev . ,(or (bound-and-true-p claude-errwatch--rev) ""))
                             (neomacs . ,emacs-version)))))
    (rename-file tmp file t)))

(defun neomoon-restart-save ()
  "On `kill-emacs-hook': record a graceful exit."
  (neomoon-sched-guard "restart-save" (neomoon-restart--write "graceful")))

(defun neomoon-restart--read ()
  (ignore-errors
    (with-temp-buffer
      (insert-file-contents (neomoon-restart--file))
      (json-parse-buffer :object-type 'alist))))

(defun neomoon-restart-text (last now rev errors facelift)
  "The alarm text for LAST (the old record, or nil), at NOW."
  (let* ((reason (alist-get 'reason last))
         (how (pcase reason ("graceful" "graceful") ("running" "crash") (_ "killed")))
         (down (and (numberp (alist-get 'at last)) (max 0 (round (- now (alist-get 'at last)))))))
    (format "editor restarted: %s%s, rev %s, Neomacs %s; facelift %s; %d error%s since start"
            how (if (and down (equal how "graceful")) (format " (down %d s)" down)
                  (if down (format " (last seen %d s ago)" down) ""))
            rev emacs-version (if facelift "ok" "MISSING") errors (if (= errors 1) "" "s"))))

(declare-function claude-errwatch--alarm-manager "claude-errwatch")
(defun neomoon-restart--send (text)
  (require 'claude-errwatch)
  (claude-errwatch--alarm-manager text "editor"))

(defun neomoon-restart--alarm (last)
  (when (neomoon-slot-active-p)
    (funcall neomoon-restart-send-function
             (neomoon-restart-text
              last (float-time)
              (or (and (fboundp 'claude-errwatch--rev) (ignore-errors (claude-errwatch--rev))) "unknown")
              (if (fboundp 'claude-errwatch-count-1h) (claude-errwatch-count-1h) 0)
              (eq (car (remq 'user custom-enabled-themes)) 'neomoon-facelift)))))

(defun neomoon-restart--when-ready (last &optional waited)
  "Send the alarm once a frame is up, or after `neomoon-restart-wait' seconds."
  (if (or (cdr (frame-list)) (>= (or waited 0) neomoon-restart-wait))
      (neomoon-restart--alarm last)
    (neomoon-sched-after-idle 0 (lambda () (neomoon-restart--when-ready last (+ (or waited 0) 5)))
                              'neomoon-restart :wait 5 :always t)))

(defun neomoon-restart-enable ()
  "Record exits, and alarm the manager about the restart that led to this start."
  (let ((last (neomoon-restart--read)))
    (add-hook 'kill-emacs-hook #'neomoon-restart-save)
    (neomoon-sched-guard "restart-write" (neomoon-restart--write "running"))
    (when last (neomoon-restart--when-ready last))))

(provide 'neomoon-restart)
;;; neomoon-restart.el ends here
