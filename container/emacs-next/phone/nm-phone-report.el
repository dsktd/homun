;;; nm-phone-report.el --- The device's own signals, sent to the gateway -*- lexical-binding: t -*-

;; An app of the remote client (`nm-remote' names it in `nm-apps').
;; A device has nobody watching its *Messages*.  `nm-heal' already turns every
;; error, :error warning, slow flush, late op and resync into one record per
;; signature (P4: a failure is said once, where it is read); here each new
;; record goes to the gateway as a telemetry entry of the device (its log and
;; the manager's `device-error' alarm are the gateway's), and so does one
;; line at start.  Nothing is sent while the link has no key, and a send
;; that fails is dropped: the record stays in the device's own error file.

;;; Code:

(require 'nm-heal)
(require 'nm-apps)
(require 'nm-phone-link)

(defvar nm-phone-report--n 0 "Entries sent in this run, for their ids.")

(defun nm-phone-report--type (kind)
  "The gateway's entry type for the signal KIND."
  (pcase kind ('error "error") ('slow-flush "hitch") (_ "warning")))

(defun nm-phone-report-send (type text &optional sig)
  "Send one telemetry entry of TYPE with TEXT, and SIG for a signature."
  (when (and nm-phone-link-url nm-phone-link-key)
    (funcall nm-phone-link-request-function "POST" "act"
             (json-serialize
              `((id . ,(format "nmr-%x-%d" (floor (float-time)) (cl-incf nm-phone-report--n)))
                (ts . ,(floor (float-time))) (kind . "telemetry")
                (args . ((type . ,type) (text . ,text) ,@(and sig `((sig . ,sig)))))))
             20 #'ignore)))

(defun nm-phone-report--signal (rec)
  "Send the new signature REC, a record of `nm-heal'."
  (nm-phone-report-send (nm-phone-report--type (plist-get rec :kind))
                        (format "nm-remote %s at %s: %s" (plist-get rec :kind)
                                (plist-get rec :source) (plist-get rec :message))
                        (plist-get rec :id)))

(defun nm-phone-report-started ()
  "Say that the client started."
  (nm-phone-report-send "startup" (format "nm-remote started on Emacs %s (%s)"
                                          emacs-version system-type)))

(nm-app phone-report
  :points ((nm-heal-signal-hook . nm-phone-report--signal)
           (nm-start-hook . nm-phone-report-started)))

(provide 'nm-phone-report)
;;; nm-phone-report.el ends here
