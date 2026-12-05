;;; cockpit.el --- Old name of neomoon.el  -*- lexical-binding: t -*-

;; A Doom directory or a host init.el written before the rename still loads "cockpit".
;; Removed in step 13 of the rename.

;;; Code:

(load (expand-file-name "neomoon" (file-name-directory (or load-file-name buffer-file-name))) nil t)
(provide 'cockpit)
;;; cockpit.el ends here
