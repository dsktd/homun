;;; init.el --- The daemon's init for the new tree (slot b, file next) -*- lexical-binding: t -*-

;; Loaded by the slot's run instead of services/claude-neomacs/init.el when
;; the file `next' is in the slot's service directory.  It puts this
;; directory and the plain configuration's packages on load-path and starts.

;;; Code:

(let ((site (getenv "NEOMOON_SITE_LISP")))
  (when (and site (file-directory-p site))
    (let ((default-directory site))
      (add-to-list 'load-path site)
      (normal-top-level-add-subdirs-to-load-path))))
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(require 'nm)
(nm-start)
;;; init.el ends here
