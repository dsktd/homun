;;; nm-remote.el --- The remote client: the same editor over the gateway -*- lexical-binding: t -*-

;; A remote client IS the desktop's editor (design/neomoon-next/PLAN.md, "The
;; remote client"): `nm-remote' sets what differs and calls `nm-start'.
;;
;;   the transport   `nm-shim-transport' is `nm-phone-link-transport', so every
;;                   link is a long poll of the gateway instead of a socket
;;   the documents   the task store and the inbox are relayed documents
;;                   (`nm-source-relayed'), not files; `nm-local' is nil, so
;;                   nothing runs an owner's CLI or serves the bus
;;   the files       `nm-root' is `nm-remote-dir': pending messages, drafts,
;;                   settings and the read marker live on the device
;;   the apps        catch-up, the device's telemetry, the update and, on a
;;                   touch device, the compose sheet
;;
;; Every view, the regions, the tabs of the narrow shape and the strip are
;; core's: a phone gets the narrow shape and a laptop the wide one from the
;; frame's size.  The gateway serves the directory flat as one versioned
;; bundle (GET /client/bundle); `nm-boot' fetches, loads and starts it, and
;; INSTALL.md says how it gets onto a device.

;;; Code:

(require 'nm)
(require 'nm-phone-link)

(defcustom nm-remote-dir (locate-user-emacs-file "nm-remote/")
  "Where a remote client keeps its files; never the old client's directory."
  :type 'directory :group 'nm)

;;; Taking the frame over from the old client
;;
;; Android's Emacs has one frame, so beside the old client (`claude-remote*',
;; `claude-phone*') the new one shares its windows.  The old client re-lays
;; the frame on every resize and window change, and two layouts make
;; duplicate windows.  `nm-remote' therefore saves the window configuration,
;; takes the old re-layout functions off their hooks and cancels the old
;; home's jobs; `nm-stop' puts all of it back and calls `claude-remote-home'.
;; Only what is present is touched, so a device without the old client does
;; nothing here.  A second `nm-remote' keeps the first save.

(defconst nm-remote--old-hooks
  '((window-size-change-functions
     claude-transcript--resized neomoon-layout--size-change neomoon-dock--update)
    (window-configuration-change-hook
     neomoon-layout--changed claude-remote--close-pills)
    (window-buffer-change-functions neomoon-dock--update)
    (neomoon-stage-shown-hook claude-remote-home-soon)
    (claude-remote-connected-hook claude-remote-home-draw))
  "The old client's hooks that lay the frame out: (HOOK FUNCTION...).")

(defconst nm-remote--old-jobs '(remote-home-agent remote-glide)
  "The old client's scheduled jobs; its home arms them again when drawn.")

(defvar nm-remote--saved nil
  "The old client's state while nm-remote has the frame: nil or a plist.
:config is the window configuration, :hooks the (HOOK . FUNCTION) removed.")

(defun nm-remote--suspend ()
  "Save the frame's windows and silence the old client's layout."
  (unless nm-remote--saved
    (let (removed)
      (pcase-dolist (`(,hook . ,functions) nm-remote--old-hooks)
        (dolist (function functions)
          (when (and (boundp hook) (memq function (symbol-value hook)))
            (remove-hook hook function)
            (push (cons hook function) removed))))
      (when (fboundp 'neomoon-sched-cancel)
        (dolist (job nm-remote--old-jobs) (neomoon-sched-cancel job)))
      (setq nm-remote--saved
            (list :config (current-window-configuration) :hooks removed))
      (delete-other-windows)
      (advice-add 'nm-stop :after #'nm-remote--resume))))

(defun nm-remote--resume (&rest _)
  "Give the frame back to the old client; runs after `nm-stop'."
  (when-let* ((saved nm-remote--saved))
    (setq nm-remote--saved nil)
    (advice-remove 'nm-stop #'nm-remote--resume)
    (pcase-dolist (`(,hook . ,function) (plist-get saved :hooks))
      (add-hook hook function))
    (set-window-configuration (plist-get saved :config))
    (when (fboundp 'claude-remote-home) (claude-remote-home))))

;;;###autoload
(defun nm-remote ()
  "Start Neomoon here as a remote client of the gateway.
It follows `nm-roles' (the manager when none is named) through
`nm-phone-link-url' with `nm-phone-link-key'; `nm-stop' ends it.
Beside the old client it takes the frame over first and `nm-stop'
gives it back.  Safe to run again."
  (interactive)
  (unless (and nm-phone-link-url nm-phone-link-key)
    (user-error "Set `nm-phone-link-url' and `nm-phone-link-key' first"))
  (nm-remote--suspend)
  (setq nm-root (directory-file-name (expand-file-name nm-remote-dir))
        nm-local nil
        nm-roles (or nm-roles '("manager"))
        nm-shim-transport nm-phone-link-transport
        nm-source-relayed '("tasks" "inbox")
        nm-inbox-manager (car nm-roles)
        nm-heal-emit-function #'ignore
        nm-apps (seq-uniq (append '(nm-catchup nm-phone-report nm-phone-update)
                                  (and (eq system-type 'android) '(nm-phone-touch))
                                  nm-apps)))
  (nm-start))

(provide 'nm-remote)
;;; nm-remote.el ends here
