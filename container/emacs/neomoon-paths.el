;;; neomoon-paths.el --- The one place the workspace root is set -*- lexical-binding: t -*-

;; Every path Neomoon reads or writes hangs off `neomoon-root' (the workspace root, ~/claude by
;; default, $NEOMOON_ROOT when set).  Modules derive theirs with `neomoon-root-file' instead of
;; spelling the root out, so another root moves them all.

;;; Code:

(require 'homun-obsolete)
(require 'seq)

(defvar neomoon-root (directory-file-name (expand-file-name (or (getenv "HOMUN_ROOT") (getenv "NEOMOON_ROOT") "~/claude")))
  "The workspace root, without a trailing slash: $NEOMOON_ROOT, else ~/claude.")

(defun neomoon-root-file (rel)
  "REL (a relative name; a trailing slash is kept) under `neomoon-root'."
  (expand-file-name rel neomoon-root))

(defun neomoon-launcher-file (rel)
  "REL in the tools checkout under `neomoon-root', else in the launcher's
read-only mount ($NEOMOON_LAUNCHER, a fresh install)."
  (let ((f (neomoon-root-file (concat "_tools/homun/" rel))))
    (if (file-exists-p f) f
      (concat (file-name-as-directory (or (getenv "NEOMOON_LAUNCHER") "/opt/homun-launcher")) rel))))

(defun neomoon-launcher-dir ()
  "The launcher's tree: the tools checkout, else its mount (a fresh install)."
  (neomoon-launcher-file ""))

(defun neomoon-root-dir ()
  "`neomoon-root' as a directory name, with a trailing slash."
  (file-name-as-directory neomoon-root))

(defun neomoon-service-file (rel)
  "REL under the services' directory, `.services' of `neomoon-root'."
  (neomoon-root-file (concat ".services/" rel)))

(defvar touch-screen-current-tool)

(defun neomoon-touching-p ()
  "Non-nil while a finger is down."
  (and (boundp 'touch-screen-current-tool) touch-screen-current-tool t))

(defun neomoon-closure-ours (fn)
  "The first function of ours (claude- or neomoon-) the closure FN calls, or nil."
  (let (found)
    (named-let walk ((x (if (byte-code-function-p fn) (aref fn 2) (ignore-errors (aref fn 1)))) (depth 0))
      (cond (found)
            ((and (symbolp x) (fboundp x) (string-match-p "\\`\\(claude\\|neomoon\\)-" (symbol-name x)))
             (setq found x))
            ((> depth 6))
            ((consp x) (walk (car x) (1+ depth)) (walk (cdr x) depth))
            ((vectorp x) (mapc (lambda (y) (walk y (1+ depth))) x))))
    found))

(defmacro neomoon-memo (var key &rest body)
  "The value of BODY, kept in VAR as (KEY . VALUE) while KEY stays `equal'."
  (let ((k (make-symbol "key")))
    `(let ((,k ,key))
       (if (and ,var (equal ,k (car ,var))) (cdr ,var)
         (cdr (setq ,var (cons ,k (progn ,@body))))))))

(defun neomoon-user-config ()
  "The user's own Emacs configuration directory, or nil.
That is the host config key neomoon.config.  The editor's container
gets it in $NEOMOON_USER_CONFIG; a container created before the rename
has it under the two older names."
  (seq-find (lambda (d) (and d (not (string-empty-p d))))
            (mapcar #'getenv '("NEOMOON_USER_CONFIG" "NEOMOON_COCKPIT_CONFIG" "HOMUN_COCKPIT_CONFIG"))))

(defun neomoon-gateway-service ()
  "The gateway service's directory name under `.services', ending in a slash.
It is neomoon-gateway; a host whose services were not installed since the
rename still has it as cockpit-gateway, and that name stays as a symlink."
  (if (or (file-exists-p (neomoon-service-file "neomoon-gateway"))
          (not (file-exists-p (neomoon-service-file "cockpit-gateway"))))
      "neomoon-gateway/" "cockpit-gateway/"))

(defconst neomoon-legacy-device-ids '(("host" . "neomoon-desktop") ("phone" . "neomoon-phone"))
  "Device ids before the rename, each with the id that replaced it.
Reads accept both; new writes use the second.")

(defun neomoon-device-id (name)
  "NAME as a device id: an old id (host, phone) becomes its neomoon- id."
  (or (cdr (assoc name neomoon-legacy-device-ids)) name))

;; The defcustom lives here because both the API (`load file' allowlist) and live reload read it.
(defcustom neomoon-user-config-dirs nil
  "Directories holding the user's own config Elisp, live like Neomoon's.
Live reload watches them and the API `load file' accepts files in them.  Nil
by default; the user sets it in their own config."
  :type '(repeat directory) :group 'homun)

(provide 'neomoon-paths)
;;; neomoon-paths.el ends here
