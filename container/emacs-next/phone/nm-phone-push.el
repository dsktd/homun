;;; nm-phone-push.el --- Tell the gateway where the phone takes notifications -*- lexical-binding: t -*-

;; An app of the remote client on Android.  The APK's push receiver writes
;; the UnifiedPush endpoint its distributor gives to nm-remote/push-endpoint
;; under `user-emacs-directory' (an empty or missing file: none).  This app
;; sends it to the gateway as the /act kind push, which keeps it for this
;; device and posts phone-worthy events to it: at start, when the device
;; gets its key (a pairing), and when the file changes.  No timer (P9): the
;; file is watched by `file-notify'.  A send that fails is dropped; the
;; next start or change sends again.

;;; Code:

(require 'filenotify)
(require 'nm-apps)
(require 'nm-source)
(require 'nm-remote-link)

(defun nm-phone-push-file ()
  "The file the APK writes the endpoint to."
  (expand-file-name "nm-remote/push-endpoint" user-emacs-directory))

(defvar nm-phone-push--sent nil "The endpoint last sent, so a repeat is not sent again.")
(defvar nm-phone-push--watch nil "The `file-notify' descriptor of the endpoint's directory.")

(defun nm-phone-push-endpoint ()
  "The endpoint in the file, or \"\" when there is none."
  (let ((file (nm-phone-push-file)))
    (if (file-readable-p file) (string-trim (nm-source-text file)) "")))

(defun nm-phone-push-send (&optional key)
  "Send the endpoint to the gateway, if it changed since the last send.
KEY is the device key, `nm-remote-link-key' when nil."
  (let ((endpoint (nm-phone-push-endpoint)))
    (when (and nm-remote-link-url (or key nm-remote-link-key)
               (not (equal endpoint nm-phone-push--sent)))
      (setq nm-phone-push--sent endpoint)
      (nm-remote-link-act
       `((id . ,(format "push-%x" (floor (float-time)))) (ts . ,(floor (float-time)))
         (kind . "push") (args . ((endpoint . ,endpoint))))))))

(defun nm-phone-push--key-set (_sym key op _where)
  "Send the endpoint when the device gets KEY (OP set): a new pairing."
  (when (and (eq op 'set) key)
    (setq nm-phone-push--sent nil)
    (nm-phone-push-send key)))

(defun nm-phone-push-start ()
  "Send the endpoint now, and again whenever it or the device key changes."
  (let ((dir (file-name-directory (nm-phone-push-file))))
    (make-directory dir t)
    (unless nm-phone-push--watch
      (setq nm-phone-push--watch
            (file-notify-add-watch dir '(change)
                                   (lambda (ev)
                                     (when (equal (file-name-nondirectory (nth 2 ev)) "push-endpoint")
                                       (nm-phone-push-send)))))))
  (add-variable-watcher 'nm-remote-link-key #'nm-phone-push--key-set)
  (nm-phone-push-send))

(nm-app phone-push :points ((nm-start-hook . nm-phone-push-start)))

(provide 'nm-phone-push)
;;; nm-phone-push.el ends here
