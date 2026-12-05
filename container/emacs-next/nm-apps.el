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

(defcustom nm-apps nil "Apps loaded at start besides those of apps/apps.el."
  :type '(repeat symbol) :group 'nm)
(defcustom nm-apps-disabled nil "Apps that are not loaded."
  :type '(repeat symbol) :group 'nm)

(defconst nm-apps-points
  '(nm-start-hook nm-reload-hook nm-heal-signal-hook nm-op-signal-hook
                  nm-inline-signal-hook nm-state-flush-hook
                  nm-tools-input-functions nm-board-row-functions)
  "The hooks core offers to apps; a handler on any other is refused.
`nm-tools-input-functions' draws the fold of a tool row (diff) and
`nm-board-row-functions' takes a key on a board row (heavy, queue).")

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

(defun nm-apps-load ()
  "Require every app of the index and of `nm-apps' that is not disabled."
  (load (expand-file-name "apps/apps" nm-dir) t t)
  (dolist (app (delete-dups (append nm-apps-index nm-apps)))
    (unless (memq app nm-apps-disabled)
      (condition-case err (require app)
        (error (display-warning 'nm-apps (format "%s: %s" app (error-message-string err))
                                :error))))))

(provide 'nm-apps)
;;; nm-apps.el ends here
