;;; nm-remote-update.el --- A remote client's update, over the boot's state -*- lexical-binding: t -*-

;; An app of the remote client (`nm-remote' names it in `nm-apps').  The
;; versions, the load and the roll back are `nm-boot'; this is the part that
;; runs once the client does: it asks the gateway for its manifest through
;; the link's own request function (no blocking, a time limit, the pinned
;; CA), fetches the files the current version lacks, and has `nm-boot' stage
;; the version and load the whole set in manifest order.  A load that fails
;; leaves the good version loaded whole again; either way the views are
;; drawn from the definitions that are loaded now.
;;
;; The state is the document ui/update (state, gateway, files, text, failed),
;; drawn at the top of the settings page with its buttons: Update, and Use
;; the old client where the old client's block is in init.el (pressed
;; twice).  At start the gateway is asked once and, with
;; `nm-remote-update-auto', a newer version is installed, unless it is the
;; one that failed last: that one waits for the button (P3, P4).

;;; Code:

(require 'nm)
(require 'nm-remote-link)
(require 'nm-boot)

(defcustom nm-remote-update-auto t
  "Non-nil installs a newer version found at start; nil only says so."
  :type 'boolean :group 'nm)

(declare-function nm-reload--redraw "nm-reload")

(defun nm-remote-update--set (state &rest more)
  "Make STATE and the pairs MORE the document ui/update; the failure stays."
  (nm-ui-set "update" `((state . ,state) ,@more
                        ,@(and (not (assq 'failed more))
                               `((failed . ,(nm-get "ui/update" 'failed)))))))

(defun nm-remote-update--get (path then &optional fail)
  "Call THEN with the bytes of PATH at the gateway; a failure is the state.
With FAIL, a failure calls it with the message instead."
  (funcall nm-remote-link-request-function "GET" path nil (nm-boot-wait path)
           (lambda (reply)
             (let ((code (car reply))
                   (text (if (consp (cdr reply)) (cadr reply) (cdr reply))))
               (condition-case err
                   (if (eql code 200) (funcall then (encode-coding-string text 'utf-8 t))
                     (error "%s" (if code (format "the gateway answered %s %s" code
                                                  (string-trim (truncate-string-to-width text 80)))
                                   text)))
                 (error (if fail (funcall fail (error-message-string err))
                          (nm-remote-update--set "failed" (cons 'text (error-message-string err))))))))))

(defun nm-remote-update--apply (text bytes)
  "Stage the version of the manifest TEXT with the fetched BYTES and run it."
  (let* ((version (nm-boot-stage text bytes)) (runs (nm-boot-switch version)))
    (nm-reload--redraw)
    (nm-reload-snapshot)
    (if (not (equal runs version))
        (nm-remote-update--set "failed" (cons 'failed (cdr (nm-boot-failed))))
      (nm-boot-promote)
      (nm-remote-update--set "updated" '(failed)))))

;;; Runtime update
;;
;; The phone app (the Neomoon APK) ships `nm-apk', whose version code its
;; build wrote.  The gateway serves the newest APK the host built with a
;; manifest (`client/apk/manifest': version_code, sha256, size, url); a
;; higher code is a runtime update, drawn beside the bundle's version.  Its
;; button fetches the APK, checks the hash and opens it through an intent,
;; so the system's installer asks to install it.  The state is ui/apk.

(require 'nm-apk nil t)
(defvar nm-apk-version-code nil
  "The running APK's version code; nil when Emacs is not the Neomoon APK.")
(declare-function android-browse-url "androidfns.c" (url &optional send))

(defun nm-remote-update--apk-set (state &rest more)
  "Make STATE and the pairs MORE the document ui/apk."
  (nm-ui-set "apk" `((state . ,state) ,@more)))

(defun nm-remote-update--apk-manifest (bytes)
  "The APK manifest in BYTES as an alist, or an error."
  (let ((m (json-parse-string (decode-coding-string bytes 'utf-8) :object-type 'alist)))
    (unless (and (natnump (alist-get 'version_code m)) (stringp (alist-get 'sha256 m))
                 (stringp (alist-get 'url m)))
      (error "the gateway's APK manifest is incomplete"))
    m))

(defun nm-remote-update-apk-check ()
  "Ask the gateway for its APK's version code when this Emacs is the APK."
  (when nm-apk-version-code
    (funcall nm-remote-link-request-function "GET" "client/apk/manifest" nil 30
             (lambda (reply)
               (condition-case nil
                   (let ((m (and (eql (car reply) 200)
                                 (nm-remote-update--apk-manifest
                                  (encode-coding-string
                                   (if (consp (cdr reply)) (cadr reply) (cdr reply)) 'utf-8 t)))))
                     (if (and m (> (alist-get 'version_code m) nm-apk-version-code))
                         (nm-remote-update--apk-set "available" (cons 'manifest m))
                       (nm-remote-update--apk-set "current")))
                 ;; no APK served, or an unreadable manifest: nothing to offer
                 (error (nm-remote-update--apk-set "current")))))))

(defun nm-remote-update--apk-open (m bytes)
  "Check BYTES against the manifest M, save them and open the installer."
  (unless (equal (secure-hash 'sha256 bytes) (alist-get 'sha256 m))
    (error "the APK does not match the gateway's manifest"))
  (let ((file (locate-user-emacs-file "nm-remote/neomoon.apk"))
        (coding-system-for-write 'no-conversion))
    (make-directory (file-name-directory file) t)
    (write-region bytes nil file nil 'silent)
    (android-browse-url (concat "file://" (expand-file-name file)))
    (nm-remote-update--apk-set "installing" (cons 'manifest m))))

(defun nm-remote-update--apk-fail (m text)
  "Make the runtime update of manifest M failed with TEXT."
  (nm-remote-update--apk-set "failed" (cons 'manifest m) (cons 'text text)))

(defun nm-remote-update-apk-install ()
  "Fetch the gateway's newer APK and hand it to the system's installer."
  (interactive)
  (let ((m (alist-get 'manifest (nm-get "ui/apk"))))
    (when m
      (nm-remote-update--apk-set "fetching" (cons 'manifest m))
      (let ((nm-boot--limit 600))     ; tens of MB, maybe over a relay
        (nm-remote-update--get
         (alist-get 'url m)
         (lambda (bytes)
           (condition-case err (nm-remote-update--apk-open m bytes)
             (error (nm-remote-update--apk-fail m (error-message-string err)))))
         (lambda (text) (nm-remote-update--apk-fail m text)))))))

(defun nm-remote-update--apk-head ()
  "The runtime update's words and button for the settings head, or nil."
  (let* ((doc (nm-get "ui/apk")) (state (alist-get 'state doc)))
    (pcase state
      ("available" (concat "  " (propertize "runtime update available" 'face 'nm-pending)
                           "  " (nm-widget-button "Install runtime" 'secondary
                                                  #'nm-remote-update-apk-install)))
      ("fetching" "  fetching the runtime")
      ("installing" "  the installer has the runtime")
      ("failed" (concat "  " (alist-get 'text doc) "  "
                        (nm-widget-button "Install runtime" 'secondary
                                          #'nm-remote-update-apk-install))))))

(defun nm-remote-update-check (&optional install)
  "Ask the gateway for its version and say what it is in ui/update.
With INSTALL a newer one is fetched and loaded; when INSTALL is `auto',
not the version that failed last.  The APK's version is asked too."
  (nm-remote-update-apk-check)
  (nm-remote-update--set "checking")
  (nm-remote-update--get
   "client/bundle/manifest"
   (lambda (bytes)
     (let* ((manifest (nm-boot-manifest bytes)) (version (car manifest))
            (missing (nm-boot-missing manifest)))
       (cond ((equal version nm-boot-version) (nm-remote-update--set "current"))
             ((or (not install)
                  (and (eq install 'auto) (equal version (car (nm-boot-failed)))))
              (nm-remote-update--set "available" (cons 'gateway version)
                                    (cons 'files (length missing))))
             (t (nm-remote-update--set "updating" (cons 'gateway version))
                (if (null missing) (nm-remote-update--apply bytes nil)
                  (nm-remote-update--get
                   (concat "client/bundle?files=" (string-join missing ","))
                   (lambda (files) (nm-remote-update--apply bytes files))))))))))

(defun nm-remote-update ()
  "Fetch the gateway's version when it is not the one running, and run it."
  (interactive)
  (nm-remote-update-check t))

(defun nm-remote-update-head ()
  "The top of the settings page: the version, the update's state, the buttons."
  (let* ((doc (nm-get "ui/update")) (state (alist-get 'state doc))
         (failed (alist-get 'failed doc)))
    (concat
     (propertize (format "Neomoon %s" (or nm-boot-version "(not started by nm-boot)"))
                 'face 'nm-title)
     (nm-remote-update--apk-head)
     "  "
     (pcase state
       ("checking" "asking the gateway")
       ("current" "up to date")
       ("available" (format "version %s is there (%d files differ)"
                            (alist-get 'gateway doc) (alist-get 'files doc)))
       ("updating" (format "loading version %s" (alist-get 'gateway doc)))
       ("updated" "updated")
       ("failed" (or (alist-get 'text doc) "the update failed"))
       (_ "not checked"))
     "\n"
     (and failed (propertize (concat failed "\n") 'face 'nm-pending))
     (nm-widget-button "Update" 'primary #'nm-remote-update)
     (and (nm-boot-old-client-p)
          (concat "  " (nm-widget-button "Use the old client" 'secondary #'nm-boot-leave
                                         :confirm t)))
     "\n")))

(setf (alist-get "update" nm-settings-heads nil nil #'equal) #'nm-remote-update-head)

(defun nm-remote-update-start ()
  "Show a failure kept from an earlier run and ask the gateway once."
  (nm-remote-update--set "start" (cons 'failed (cdr (nm-boot-failed))))
  (nm-remote-update-check (and nm-remote-update-auto 'auto))
  (nm-remote-update-live-start))

;;; Live update
;;
;; While the client runs it asks the gateway for its version (a few bytes,
;; `GET client/bundle/version', which holds the answer up to
;; `nm-remote-update-live-wait' seconds while nothing differs) and, when it
;; is not the running one or a remote_upgrade waits, fetches the new bundle
;; in the background and has `nm-boot-live' load the changed files.

(defcustom nm-remote-update-live (not (eq system-type 'android))
  "Non-nil loads a newer version into the running client by itself.
On by default for a laptop; off on Android, where a held request costs power."
  :type 'boolean :group 'nm)

(defcustom nm-remote-update-live-wait 25
  "Seconds the gateway may hold a version check that finds nothing new."
  :type 'number :group 'nm)

(defcustom nm-remote-update-live-every 60
  "Seconds before the next version check after one failed."
  :type 'number :group 'nm)

(defun nm-remote-update--live-answer (lines)
  "Act on the gateway's LINES: its version, then `upgrade' when one is asked for."
  (when (or (not (equal (car lines) nm-boot-version)) (member "upgrade" lines))
    (nm-remote-update--get
     "client/bundle/manifest"
     (lambda (bytes)
       (let* ((manifest (nm-boot-manifest bytes)) (missing (nm-boot-missing manifest)))
         (unless (equal (car manifest) nm-boot-version)
           (if (null missing) (nm-boot-live bytes nil)
             (nm-remote-update--get
              (concat "client/bundle?files=" (string-join missing ","))
              (lambda (files) (nm-boot-live bytes files))))))))))

(defun nm-remote-update--pushed (type version)
  "Act on what the link's one channel pushes: a bundle VERSION, or an upgrade."
  (when (and nm-remote-update-live nm-boot-version (member type '("bundle" "upgrade")))
    (nm-remote-update--live-answer
     (if (equal type "upgrade") (list nm-boot-version "upgrade") (list version)))))

(defun nm-remote-update-live-poll ()
  "Ask the gateway for its version once and ask again later while live is on.
While the link's channel is up the gateway pushes versions, so nothing is asked."
  (when (and nm-remote-update-live nm-boot-version)
    (if (nm-remote-link-mux-p)
        (nm-defer #'nm-remote-update-live-poll nm-remote-update-live-every 'nm-remote-update-live)
      (funcall nm-remote-link-request-function
               "GET" (format "client/bundle/version?wait=%d&have=%s"
                             nm-remote-update-live-wait nm-boot-version)
               nil (+ 15 nm-remote-update-live-wait)
               (lambda (reply)
                 (let ((ok (eql (car reply) 200)))
                   (when ok
                     (condition-case err
                         (nm-remote-update--live-answer
                          (split-string (if (consp (cdr reply)) (cadr reply) (cdr reply)) "\n" t))
                       (error (message "nm-remote-update: %s" (error-message-string err)))))
                   (nm-defer #'nm-remote-update-live-poll
                             (if ok 1 nm-remote-update-live-every) 'nm-remote-update-live)))))))

(defun nm-remote-update-live-stop (&rest _)
  "Stop checking; runs after `nm-stop'."
  (nm-sched-cancel 'nm-remote-update-live)
  (remove-hook 'nm-remote-link-push-functions #'nm-remote-update--pushed)
  (advice-remove 'nm-stop #'nm-remote-update-live-stop))

(defun nm-remote-update-live-start ()
  "Begin the live checks when `nm-remote-update-live' is on."
  (when nm-remote-update-live
    (add-hook 'nm-remote-link-push-functions #'nm-remote-update--pushed)
    (advice-add 'nm-stop :after #'nm-remote-update-live-stop)
    (nm-defer #'nm-remote-update-live-poll nm-remote-update-live-every 'nm-remote-update-live)))

(nm-app remote-update :points ((nm-start-hook . nm-remote-update-start)))

(provide 'nm-remote-update)
;;; nm-remote-update.el ends here
