;;; nm-phone-update.el --- A remote client's update, over the boot's state -*- lexical-binding: t -*-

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
;; `nm-phone-update-auto', a newer version is installed, unless it is the
;; one that failed last: that one waits for the button (P3, P4).

;;; Code:

(require 'nm)
(require 'nm-phone-link)
(require 'nm-boot)

(defcustom nm-phone-update-auto t
  "Non-nil installs a newer version found at start; nil only says so."
  :type 'boolean :group 'nm)

(declare-function nm-reload--redraw "nm-reload")

(defun nm-phone-update--set (state &rest more)
  "Make STATE and the pairs MORE the document ui/update; the failure stays."
  (nm-ui-set "update" `((state . ,state) ,@more
                        ,@(and (not (assq 'failed more))
                               `((failed . ,(nm-get "ui/update" 'failed)))))))

(defun nm-phone-update--get (path then)
  "Call THEN with the bytes of PATH at the gateway; a failure is the state."
  (funcall nm-phone-link-request-function "GET" path nil (nm-boot-wait path)
           (lambda (reply)
             (let ((code (car reply))
                   (text (if (consp (cdr reply)) (cadr reply) (cdr reply))))
               (condition-case err
                   (if (eql code 200) (funcall then (encode-coding-string text 'utf-8 t))
                     (error "%s" (if code (format "the gateway answered %s %s" code
                                                  (string-trim (truncate-string-to-width text 80)))
                                   text)))
                 (error (nm-phone-update--set "failed" (cons 'text (error-message-string err)))))))))

(defun nm-phone-update--apply (text bytes)
  "Stage the version of the manifest TEXT with the fetched BYTES and run it."
  (let* ((version (nm-boot-stage text bytes)) (runs (nm-boot-switch version)))
    (nm-reload--redraw)
    (nm-reload-snapshot)
    (if (not (equal runs version))
        (nm-phone-update--set "failed" (cons 'failed (cdr (nm-boot-failed))))
      (nm-boot-promote)
      (nm-phone-update--set "updated" '(failed)))))

(defun nm-phone-update-check (&optional install)
  "Ask the gateway for its version and say what it is in ui/update.
With INSTALL a newer one is fetched and loaded; when INSTALL is `auto',
not the version that failed last."
  (nm-phone-update--set "checking")
  (nm-phone-update--get
   "client/bundle/manifest"
   (lambda (bytes)
     (let* ((manifest (nm-boot-manifest bytes)) (version (car manifest))
            (missing (nm-boot-missing manifest)))
       (cond ((equal version nm-boot-version) (nm-phone-update--set "current"))
             ((or (not install)
                  (and (eq install 'auto) (equal version (car (nm-boot-failed)))))
              (nm-phone-update--set "available" (cons 'gateway version)
                                    (cons 'files (length missing))))
             (t (nm-phone-update--set "updating" (cons 'gateway version))
                (if (null missing) (nm-phone-update--apply bytes nil)
                  (nm-phone-update--get
                   (concat "client/bundle?files=" (string-join missing ","))
                   (lambda (files) (nm-phone-update--apply bytes files))))))))))

(defun nm-phone-update ()
  "Fetch the gateway's version when it is not the one running, and run it."
  (interactive)
  (nm-phone-update-check t))

(defun nm-phone-update-head ()
  "The top of the settings page: the version, the update's state, the buttons."
  (let* ((doc (nm-get "ui/update")) (state (alist-get 'state doc))
         (failed (alist-get 'failed doc)))
    (concat
     (propertize (format "Neomoon %s" (or nm-boot-version "(not started by nm-boot)"))
                 'face 'nm-title)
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
     (nm-widget-button "Update" 'primary #'nm-phone-update)
     (and (nm-boot-old-client-p)
          (concat "  " (nm-widget-button "Use the old client" 'secondary #'nm-boot-leave
                                         :confirm t)))
     "\n")))

(setf (alist-get "update" nm-settings-heads nil nil #'equal) #'nm-phone-update-head)

(defun nm-phone-update-start ()
  "Show a failure kept from an earlier run and ask the gateway once."
  (nm-phone-update--set "start" (cons 'failed (cdr (nm-boot-failed))))
  (nm-phone-update-check (and nm-phone-update-auto 'auto)))

(nm-app phone-update :points ((nm-start-hook . nm-phone-update-start)))

(provide 'nm-phone-update)
;;; nm-phone-update.el ends here
