;;; nm-remote.el --- The remote client: the same editor over the gateway -*- lexical-binding: t -*-

;; A remote client IS the desktop's editor (design/neomoon-next/PLAN.md, "The
;; remote client"): `nm-remote' sets what differs and calls `nm-start'.
;;
;;   the transport   `nm-start' takes the `remote' `nm-transport' (the
;;                   gateway's channel, nm-remote-link.el) instead of the
;;                   shim's sockets; it gives no files and no CLI, so
;;                   nothing runs an owner's CLI or serves the bus
;;   the documents   the task store and the inbox are relayed documents
;;                   (`nm-source-docs', the one table), not files
;;   the files       `nm-root' is `nm-remote-dir': pending messages, drafts,
;;                   settings and the read marker live on the device
;;   the apps        the desktop's own; on top only the device's telemetry and
;;                   update, and on Android catch-up and the compose sheet
;;
;; Every view, the regions, the tabs of the narrow shape and the strip are
;; core's: a phone gets the narrow shape and a laptop the wide one from the
;; frame's size.  The gateway serves the directory flat as one versioned
;; bundle (GET /client/bundle); `nm-boot' fetches, loads and starts it, and
;; INSTALL.md says how it gets onto a device.

;;; Code:

(require 'nm)
(require 'nm-remote-link)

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

;;; The roles that run
;;
;; The desktop is told its roles (`NM_ROLES').  A remote client asks the
;; gateway (`GET /roles': the roles whose session owner answers) at start and
;; every `nm-remote-roles-every' seconds, and follows session/<role> for those
;; only, the manager always: no polling of dead roles.

(defcustom nm-remote-roles-every 60
  "Seconds between two asks of the gateway for the roles that run."
  :type 'number :group 'nm)

;;; Starting offline
;;
;; The last state of every followed document is kept in `nm-remote-dir'
;; (cache/), written when the editor is idle.  It is loaded before the
;; first answer can come, with :stale in its meta: a gateway that does not
;; answer leaves the views drawn from it, the strip says so beside the
;; link's own "link down", and the pending messages wait in ui/ops (nm-op)
;; until the link is live.  The first snapshot replaces the document and
;; its meta, which ends the stale mark.

(defvar nm-remote--cached nil "The keys whose last state is kept on the device.")

(defun nm-remote--cache-file (key)
  "The file that keeps the last state of the document KEY."
  (expand-file-name (format "cache/%s.eld" (string-replace "/" "-" key))
                    nm-remote-dir))

(defun nm-remote--cache (keys)
  "Load the kept state of KEYS, marked stale, and keep it from now on."
  (dolist (key keys)
    (unless (member key nm-remote--cached)
      (push key nm-remote--cached)
      (nm-state-persist key (nm-remote--cache-file key) t '(:stale t))))
  (nm-state-flush))

(defun nm-remote-stale-p (key)
  "Non-nil while the document KEY is the kept state, not the owner's."
  (plist-get (nm-state-meta key) :stale))

(defun nm-remote--stale-strip ()
  "The strip's piece for the documents drawn from the kept state."
  (when-let* ((keys (seq-filter #'nm-remote-stale-p (reverse nm-remote--cached))))
    (propertize (format " stale, from the last start: %s " (string-join keys ", "))
                'face 'nm-pending)))

(defvar nm-board-roles)

(defun nm-remote--roles-sync (found)
  "Follow exactly the manager and FOUND, a list of role names."
  (let ((want (seq-uniq (cons "manager" (seq-filter #'stringp found)))))
    (dolist (role (seq-difference nm-roles want #'equal))
      (nm-shim-disconnect role))
    (dolist (role (seq-difference want nm-roles #'equal))
      (nm-remote--cache (list (concat "session/" role)))
      (nm-shim-connect role))
    (setq nm-roles (append (seq-intersection nm-roles want #'equal)
                           (seq-difference want nm-roles #'equal))
          nm-board-roles nm-roles)))

(defun nm-remote--roles-ask ()
  "Ask the gateway for the roles that run, follow them and ask again later."
  (nm-remote-link--request
   "GET" "roles" nil 15
   (lambda (reply)
     (when-let* (((eq (car reply) 200))
                 (text (if (consp (cdr reply)) (cadr reply) (cdr reply)))
                 (doc (ignore-errors (json-parse-string text :object-type 'alist))))
       (nm-remote--roles-sync (append (alist-get 'roles doc) nil)))
     (nm-defer #'nm-remote--roles-ask nm-remote-roles-every 'nm-remote-roles))))

(defun nm-remote--roles-stop (&rest _)
  "Stop asking for roles; runs after `nm-stop'."
  (nm-sched-cancel 'nm-remote-roles)
  (advice-remove 'nm-stop #'nm-remote--roles-stop))

;;;###autoload
;; The desktop gets Evil from its init (`neomoon-evil'); a laptop client has no
;; such init, so the gateway serves evil and goto-chg (`clientDeps') and the
;; client turns Evil on itself, then rebinds the SPC leader for Evil's states.
(defvar evil-want-keybinding)
(defvar evil-want-integration)
(defvar evil-undo-system)
(defvar evil-want-C-u-scroll)
(declare-function evil-mode "evil-core")

(defun nm-remote--evil ()
  "Turn Evil on as the desktop has it when the bundle brought it; else nil."
  (when (locate-library "evil")
    (setq evil-want-keybinding nil
          evil-want-integration t
          evil-undo-system 'undo-redo
          evil-want-C-u-scroll t)
    (require 'evil)
    (evil-mode 1)
    (nm-keys-bind)
    t))

;;; The host's buttons
;;
;; The old phone's Recreate and Live on Status, as a head of the settings
;; page: gateway actions the host takes from a device allowed to approve.
;; The answer does not come back on this path; the update records and the
;; doctor show the effect.

(defun nm-remote-host-act (kind &optional args)
  "Ask the host for the gateway action KIND with ARGS, an alist of strings."
  (nm-remote-link-act `((id . ,(format "nmr-%s-%x" kind (floor (* 1000 (float-time)))))
                        (ts . ,(floor (float-time))) (kind . ,kind) (args . ,args)))
  (message "%s requested" (string-join (cons kind (mapcar #'cdr args)) " ")))

(defun nm-remote--host-head ()
  "The settings head of the host's actions."
  (concat (propertize "Host" 'face 'nm-title) "\n  "
          (nm-widget-button "Recreate" 'danger (lambda () (nm-remote-host-act "recreate"))
                            :confirm 'hold :help "Recreate the containers on the staged image")
          " " (nm-widget-button "Live on" 'secondary (lambda () (nm-remote-host-act "live" '((action . "on")))))
          " " (nm-widget-button "Live off" 'secondary (lambda () (nm-remote-host-act "live" '((action . "off")))))
          "\n"))

(defun nm-remote--apps ()
  "The apps a remote client adds to the desktop's (`nm-apps-index').
The update and the device's telemetry belong to the transport, so every
remote has them.  Catch-up and touch are the phone's shape: Android only."
  (seq-uniq (append '(nm-remote-telemetry nm-remote-update)
                    (and (eq system-type 'android) '(nm-catchup nm-phone-touch nm-phone-intent nm-phone-push))
                    nm-apps)))

(defconst nm-remote-font "JetBrains Mono-11" "The desktop's font.")

(defun nm-remote--chrome ()
  "Give this Emacs the desktop's chrome: its font when installed, no bars."
  (when (and (display-graphic-p) (not (eq system-type 'android))
             (member (car (split-string nm-remote-font "-")) (font-family-list)))
    (setf (alist-get 'font default-frame-alist) nm-remote-font)
    (set-frame-font nm-remote-font nil t))
  (menu-bar-mode -1)
  (when (fboundp 'tool-bar-mode) (tool-bar-mode -1))
  (when (fboundp 'scroll-bar-mode) (scroll-bar-mode -1)))

(defun nm-remote ()
  "Start Neomoon here as a remote client of the gateway.
It follows `nm-roles' (the manager when none is named) through
`nm-remote-link-url' with `nm-remote-link-key'; `nm-stop' ends it.
Beside the old client it takes the frame over first and `nm-stop'
gives it back.  Safe to run again."
  (interactive)
  (unless (and nm-remote-link-url nm-remote-link-key)
    (user-error "Set `nm-remote-link-url' and `nm-remote-link-key' first"))
  (nm-remote--suspend)
  (nm-remote--chrome)
  ;; The fallback until the desktop's look (document "look", `nm-look') arrives,
  ;; and for good when it never does: the facelift's base faces (`nm-desk') over
  ;; modus-vivendi (loaded when no theme is), as on the desktop.  Cosmetic: a
  ;; theme that will not load must not stop the client.
  (condition-case err
      (progn (unless (or custom-enabled-themes (eq system-type 'android))
               (load-theme 'modus-vivendi t))
             (enable-theme 'nm-desk) (nm-theme-ground))
    (error (message "nm-remote: no theme: %s" (error-message-string err))))
  (setq nm-root (directory-file-name (expand-file-name nm-remote-dir))
        nm-roles (or nm-roles '("manager"))
        nm-inbox-manager (car nm-roles)
        nm-heal-emit-function #'ignore
        nm-apps (nm-remote--apps))
  (unless (eq system-type 'android) (nm-remote--evil))
  (nm-start 'remote)
  ;; before any answer can come: the links answer later, from their callbacks
  (nm-remote--cache (append (mapcar (lambda (r) (concat "session/" r)) nm-roles)
                            (nm-source-relayed-docs)))
  (nm-region-strip-add #'nm-remote--stale-strip)
  (setf (alist-get "host" nm-settings-heads nil nil #'equal) #'nm-remote--host-head)
  (advice-add 'nm-stop :after #'nm-remote--roles-stop)
  (nm-remote--roles-ask))

(provide 'nm-remote)
;;; nm-remote.el ends here
