;;; nm-paths.el --- The workspace root and the paths under it -*- lexical-binding: t -*-

;; Every path the editor derives hangs off `nm-root' (P6: nothing personal
;; is spelled out; the root comes from $NEOMOON_ROOT, else ~/claude).

;;; Code:

(defvar nm-root (directory-file-name
                 (expand-file-name (or (getenv "NEOMOON_ROOT") "~/claude")))
  "The workspace root, without a trailing slash.")

(defconst nm-dir(file-name-directory (or load-file-name buffer-file-name
                                          default-directory))
  "The directory this tree is loaded from (the reload and the apps index).")

(defun nm-root-file (rel)
  "REL, a relative name, under `nm-root'."
  (expand-file-name rel nm-root))

(defun nm-service-file (rel)
  "REL under the services' directory, `.services' of `nm-root'."
  (nm-root-file (concat ".services/" rel)))

(defun nm-launcher-file (rel)
  "REL in the tools checkout under `nm-root', else in the launcher's mount.
The mount is $NEOMOON_LAUNCHER (a fresh install), else /opt/homun-launcher."
  (let ((f (nm-root-file (concat "_tools/homun/" rel))))
    (if (file-exists-p f) f
      (expand-file-name rel (or (getenv "NEOMOON_LAUNCHER") "/opt/homun-launcher")))))

(defun nm-shim-socket (role)
  "The shim socket of ROLE's session owner."
  (nm-service-file (format "%s/stream/shim.sock" role)))

(defun nm-sessions-socket (role)
  "The socket on which ROLE's owner serves the list of its past sessions."
  (nm-service-file (format "%s/stream/sessions.sock" role)))

(defun nm-ui-file (name)
  "The file that keeps the UI document NAME (ops, draft) across a restart."
  (nm-service-file (format "emacs/next/%s.eld" name)))

(provide 'nm-paths)
;;; nm-paths.el ends here
