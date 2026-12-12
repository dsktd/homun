;;; nm-remote-telemetry.el --- The device's own signals, sent to the gateway -*- lexical-binding: t -*-

;; An app of the remote client (`nm-remote' names it in `nm-apps').
;; A device has nobody watching its *Messages*.  `nm-heal' already turns every
;; error, :error warning, slow flush, late op and resync into one record per
;; signature (P4: a failure is said once, where it is read); here each new
;; record goes to the gateway as a telemetry entry of the device (its log is
;; the gateway's), and so does one
;; line at start, with a status snapshot (`remote_status') that a
;; remote_check asks for again.  An entry goes on the link's one channel when it is up
;; (`nm-remote-link-act'), else by POST.  Nothing is sent while the link has
;; no key, and a send that fails is dropped: the record stays in the device's own error file.

;;; Code:

(require 'json)
(require 'nm-heal)
(require 'nm-apps)
(require 'nm-remote-link)

(defvar nm-remote-telemetry--n 0 "Entries sent in this run, for their ids.")

(defun nm-remote-telemetry--type (kind)
  "The gateway's entry type for the signal KIND."
  (pcase kind ('error "error") ('slow-flush "hitch") (_ "warning")))

(defun nm-remote-telemetry-send (type text &optional sig)
  "Send one telemetry entry of TYPE with TEXT, and SIG for a signature."
  (when (and nm-remote-link-url nm-remote-link-key)
    (nm-remote-link-act
     `((id . ,(format "nmr-%x-%d" (floor (float-time)) (cl-incf nm-remote-telemetry--n)))
       (ts . ,(floor (float-time))) (kind . "telemetry")
       (args . ((type . ,type) (text . ,text) ,@(and sig `((sig . ,sig)))))))))

(defun nm-remote-telemetry--signal (rec)
  "Send the new signature REC, a record of `nm-heal'."
  (unless (let ((m (or (plist-get rec :message) "")))
            (or (string-suffix-p ": Quit" m) (string-suffix-p "Beginning of buffer" m)
                (string-suffix-p "End of buffer" m) (string-suffix-p "Beginning of line" m)
                (string-suffix-p "End of line" m) (string-match-p "Non-character input-event" m)))
    (nm-remote-telemetry-send (nm-remote-telemetry--type (plist-get rec :kind))
                          (format "nm-remote %s at %s: %s" (plist-get rec :kind)
                                  (plist-get rec :source) (plist-get rec :message))
                          (plist-get rec :id))))

(defvar nm-boot-version)
(defvar nm-apk-version-code)

(defun nm-remote-telemetry-status ()
  "Send this device's status snapshot: what runs and which version."
  (nm-remote-telemetry-send
   "status" (json-encode
             `((time . ,(format-time-string "%FT%TZ" nil t)) (emacs . ,emacs-version)
               (system . ,system-configuration)
               (android . ,(bound-and-true-p nm-apk-version-code))
               (live . ,(bound-and-true-p nm-boot-version)) (connected . t)
               (uptime . ,(emacs-uptime)) (frame . ,(format "%sx%s" (frame-width) (frame-height)))))))

(defun nm-remote-telemetry-started ()
  "Say that the client started, and how it is."
  (nm-remote-telemetry-send "startup" (format "nm-remote %s started on Emacs %s (%s)"
                                          (bound-and-true-p nm-boot-version)
                                          emacs-version system-type))
  (nm-remote-telemetry-status)
  ;; the link's push hook is not a core point: added here, once
  (add-hook 'nm-remote-link-push-functions #'nm-remote-telemetry--pushed))

(defun nm-remote-telemetry--pushed (type _value)
  "Answer the gateway's remote_check (a push of TYPE \"check\") with a status."
  (when (equal type "check") (nm-remote-telemetry-status)))

(nm-app remote-telemetry
  :points ((nm-heal-signal-hook . nm-remote-telemetry--signal)
           (nm-start-hook . nm-remote-telemetry-started)))

(provide 'nm-remote-telemetry)
;;; nm-remote-telemetry.el ends here
