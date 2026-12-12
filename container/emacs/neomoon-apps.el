;;; neomoon-apps.el --- Optional apps plug into core's hook points -*- lexical-binding: t -*-

;; Core is what Neomoon cannot do without; an app is a feature a user may switch off.  Apps live
;; in container/emacs/apps/ (flat, beside the manifest files below), the one directory the mount,
;; the phone's client manifest (GET /client lists apps/*.el flat), the elc compile, bin/neom-ert and
;; the gate already reach beside container/emacs and widgetry/; the size gate leaves it out.
;;
;; An app has a manifest, apps/neomoon-app-<name>.el, one `neomoon-app-define' form:
;;
;;   (neomoon-app-define 'wisp :feature 'neomoon-wisp :eager t)
;;   (neomoon-app-define 'trains :feature 'neomoon-trains
;;     :hooks '((work-nodes . neomoon-trains-work-node))     ; a function core calls at POINT
;;     :data '((menu . (("t" "trains" neomoon-trains-open)))) ; a list core appends at POINT
;;     :commands '(neomoon-trains-open))                      ; interactive autoloads
;;
;; :feature is the library with the app's code; every function named in :hooks or :commands
;; becomes an autoload of it, so the library loads on first use (`:eager t' loads it in `neomoon-apps-start', after core's start).
;; `:order N' (default 0) puts an app before one with a larger N where results are collected.
;; Core never requires an app: it asks `neomoon-apps-run', `-collect' or `-data' for a point, and
;; with an app absent or off the answer is nil.  An app is on unless its name is in
;; `neomoon-apps-disabled' (Settings; read when the manifest loads, so a restart or live reload
;; applies it).

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)

(defcustom neomoon-apps-disabled nil
  "Names (symbols) of the apps that are switched off."
  :type '(repeat symbol) :group 'neomoon)

(defvar neomoon-apps--table nil "Alist of (NAME . PLIST) of every app whose manifest loaded.")

(defvar neomoon-apps--started nil "Non-nil once `neomoon-apps-start' has run.")

(defun neomoon-app-enabled-p (name)
  "Non-nil when app NAME is registered and not in `neomoon-apps-disabled'."
  (and (assq name neomoon-apps--table) (not (memq name neomoon-apps-disabled))))

(defun neomoon-apps-names ()
  "Every registered app, on or off, in load order."
  (reverse (mapcar #'car neomoon-apps--table)))

(defun neomoon-app-define (name &rest plist)
  "Register app NAME with PLIST (see the file header).
Registering again replaces the earlier entry, so reloading a manifest is safe."
  (setf (alist-get name neomoon-apps--table) plist)
  (when (neomoon-app-enabled-p name)
    (let ((feature (plist-get plist :feature)))
      (dolist (fn (append (mapcar #'cdr (plist-get plist :hooks)) (plist-get plist :commands)))
        (unless (fboundp fn)
          (autoload fn (symbol-name feature) nil (and (memq fn (plist-get plist :commands)) t))))
      ;; A manifest loaded after start (a live reload of a new app) starts its :eager app now,
      ;; or it would wait for a restart.
      (when (and neomoon-apps--started (plist-get plist :eager))
        (neomoon-apps--start-one name feature)))))

(defun neomoon-apps--start-one (name feature)
  "Require FEATURE of app NAME; a failure is reported, not raised."
  (condition-case err (require feature)
    (error (display-warning 'neomoon-apps (format "app %s did not start: %s" name (error-message-string err))))))

(defun neomoon-apps-start ()
  "Load the library of every enabled app marked :eager (one that runs at start).
A failure is reported and the rest still start."
  (setq neomoon-apps--started t)
  (pcase-dolist (`(,name . ,plist) (neomoon-apps--on))
    (when (plist-get plist :eager)
      (neomoon-apps--start-one name (plist-get plist :feature)))))

(defun neomoon-apps--on ()
  "The enabled apps in load order, a lower :order first (stable)."
  (sort (seq-filter (lambda (app) (not (memq (car app) neomoon-apps-disabled))) (reverse neomoon-apps--table))
        (lambda (a b) (< (or (plist-get (cdr a) :order) 0) (or (plist-get (cdr b) :order) 0)))))

(defun neomoon-apps-fns (point)
  "The functions the enabled apps hook at POINT."
  (cl-loop for (_ . plist) in (neomoon-apps--on)
           append (cl-loop for (p . fn) in (plist-get plist :hooks) when (eq p point) collect fn)))

(defun neomoon-apps-run (point &rest args)
  "Call every function hooked at POINT with ARGS; nothing when no app hooks it."
  (dolist (fn (neomoon-apps-fns point)) (apply fn args)) nil)

(defun neomoon-apps-collect (point &rest args)
  "The non-nil results of every function hooked at POINT called with ARGS."
  (delq nil (mapcar (lambda (fn) (apply fn args)) (neomoon-apps-fns point))))

(defun neomoon-apps-first (point &rest args)
  "The first non-nil result of the functions hooked at POINT called with ARGS."
  (cl-some (lambda (fn) (apply fn args)) (neomoon-apps-fns point)))

(defun neomoon-apps-data (point)
  "The lists the enabled apps declare at POINT, appended in load order."
  (cl-loop for (_ . plist) in (neomoon-apps--on)
           append (cl-loop for (p . value) in (plist-get plist :data) when (eq p point) append value)))

(declare-function transient-get-suffix "transient")
(declare-function transient-append-suffix "transient")

(defun neomoon-apps-transient (prefix point loc)
  "Append to transient PREFIX at LOC the suffix specs apps declare at POINT.
A key PREFIX already has is left alone, so calling this again is safe."
  (dolist (spec (neomoon-apps-data point))
    (unless (ignore-errors (transient-get-suffix prefix (car spec)))
      (transient-append-suffix prefix loc spec))))

(defun neomoon-apps-load ()
  "Load every manifest apps/neomoon-app-*.el (flat beside this file on the phone).
A manifest that fails is reported and the rest still load."
  (let ((lib (file-name-directory (or (locate-library "neomoon-apps") "")))
        (dirs nil) (seen nil))
    (dolist (d (list (and lib (expand-file-name "apps" lib)) lib))
      (when (and d (file-directory-p d))
        (cl-pushnew d dirs :test #'equal)
        (add-to-list 'load-path (directory-file-name d) t)))
    (dolist (d (nreverse dirs))
      (dolist (f (directory-files d nil "\\`neomoon-app-.*\\.el\\'"))
        (let ((feature (intern (file-name-sans-extension f))))
          (unless (memq feature seen)
            (push feature seen)
            (condition-case err (require feature)
              (error (display-warning 'neomoon-apps (format "%s did not load: %s" f (error-message-string err)))))))))))

(provide 'neomoon-apps)
;;; neomoon-apps.el ends here
