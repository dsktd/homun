;;; nm-apps.el --- Apps: views, effects, commands, sources and points in one form -*- lexical-binding: t -*-

;; An app is one file under apps/ that ends in
;;
;;   (nm-app NAME :views V :fx F :commands ((CMD KEY GROUP [REGION])...)
;;                :sources ((NAME PATH READER)...) :points ((HOOK . FN)...))
;;
;; Its commands become rows of the `nm-keys' table, its sources are
;; `nm-source' sources and its points are handlers on the hooks core offers
;; (`nm-apps-points': at most 20, each used by two things or named with a
;; reason, P10).  Apps are listed in apps/apps.el instead of one manifest
;; each; `nm-apps' adds to that list and `nm-apps-disabled' switches one off.
;; Core never requires an app: `nm-apps-load' reads the index and requires
;; the names in it.  Core's tests run with every app absent.

;;; Code:

(require 'cl-lib)
(require 'nm-paths)
(require 'nm-state)
(require 'nm-transport)

(defcustom nm-apps nil "Apps loaded at start besides those of apps/apps.el."
  :type '(repeat symbol) :group 'nm)
(defcustom nm-apps-disabled nil "Apps that are not loaded."
  :type '(repeat symbol) :group 'nm)

(defconst nm-apps-points
  '(nm-start-hook nm-reload-hook nm-heal-signal-hook nm-op-signal-hook
                  nm-inline-signal-hook nm-state-flush-hook
                  nm-tools-input-functions nm-board-row-functions nm-board-rows-functions)
  "The hooks core offers to apps; a handler on any other is refused.
`nm-tools-input-functions' draws the fold of a tool row (diff) and
`nm-board-row-functions' takes a key on a board row (heavy, queue),
`nm-board-rows-functions' adds rows to the board (the local model).")

(defvar nm-apps-index nil "The apps shipped in apps/, set by apps/apps.el.")
(defvar nm-apps--table nil "The loaded apps, each (NAME . PLIST), newest first.")

(declare-function nm-keys-add "nm-keys")
(declare-function nm-source-define "nm-source")

(defun nm-apps-register (name props)
  "Record the app NAME with PROPS and wire its commands, sources and points."
  (require 'nm-keys)
  (require 'nm-source)
  (pcase-dolist (`(,hook . ,fn) (plist-get props :points))
    (unless (memq hook nm-apps-points) (user-error "%s: no point %s" name hook))
    (add-hook hook fn))
  (pcase-dolist (`(,cmd ,key ,group . ,region) (plist-get props :commands))
    (nm-keys-add cmd key group (car region)))
  (pcase-dolist (`(,source ,path ,reader) (plist-get props :sources))
    (nm-source-define source path reader))
  (setf (alist-get name nm-apps--table) props))

(defmacro nm-app (name &rest props)
  "Declare the app NAME; PROPS are :views, :fx, :commands, :sources, :points."
  (declare (indent 1))
  `(nm-apps-register ',name (list ,@(cl-loop for (k v) on props by #'cddr
                                             append (list k (list 'quote v))))))

(defconst nm-apps-needs
  '((nm-notes files "writes context/notes.org")
    (nm-heavy files "writes the heavy service's stop request")
    (nm-diff files "reads the edited file")
    (nm-term files "reads the host terminal's mirror")
    (nm-update files "reads the host's update records")
    (nm-wisp-persona files "talks to the wisp-chat service's socket")
    (nm-pair files "writes the pairing and starts the gateway")
    (nm-livefix files "reads the fixer's ledger and undoes its patches")
    (nm-signin files "talks to the signin service's socket")
    (nm-mermaid files "runs the renderer and keeps its diagrams on the host")
    (nm-toolbox files "opens the newest digest and report")
    (nm-questions cli "answers through the owner's claude-question")
    (nm-queue cli "moves entries with the tracker CLI")
    (nm-local-model files "reads the local model's status and writes its off file")
    (nm-next cli "moves entries with the tracker CLI"))
  "What an app needs of the transport, in one place: (APP CAPABILITY WHY).
CAPABILITY is `files' or `cli' (`nm-transport-needs').  An app that is not
listed needs nothing but the documents.  Where the transport cannot give it
the app is not started and `nm-apps-unavailable' says why.")

(defvar nm-apps-unavailable nil
  "The apps `nm-apps-load' did not start for want of a capability: (APP . REASON).")

(defun nm-apps-why-not (app)
  "Why the transport in use cannot run APP, as the user reads it, else nil.
For example \"not available remotely: needs host files (reads the edited file)\"."
  (when-let* ((need (assq app nm-apps-needs))
              (lack (nm-transport-lacks (list (nth 1 need)))))
    (format "not available %s: %s (%s)" (nm-transport-where) lack (nth 2 need))))

(defun nm-apps-load ()
  "Require every app of the index and of `nm-apps' that is not disabled.
An app whose need the transport cannot meet is left out and listed in
`nm-apps-unavailable' and the document ui/apps, which Settings shows."
  (load (expand-file-name "apps/apps" nm-dir) t t)
  (setq nm-apps-unavailable nil)
  (dolist (app (delete-dups (append nm-apps-index nm-apps)))
    (unless (memq app nm-apps-disabled)
      (if-let* ((why (nm-apps-why-not app)))
          (push (cons app why) nm-apps-unavailable)
        (condition-case err (require app)
          (error (display-warning 'nm-apps (format "%s: %s" app (error-message-string err))
                                  :error))))))
  (setq nm-apps-unavailable (nreverse nm-apps-unavailable))
  (nm-ui-set "apps" (mapcar (lambda (c) (cons (car c) (cdr c))) nm-apps-unavailable)))

(provide 'nm-apps)
;;; nm-apps.el ends here
