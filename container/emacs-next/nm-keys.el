;;; nm-keys.el --- One table of commands: key, group, region -*- lexical-binding: t -*-

;; Every command a user can reach is a row (COMMAND KEY GROUP REGION) of
;; `nm-keys--rows'.  The leader map, the `?' menu and the tools menu are
;; generated from it (P11), so a command added by an app (`nm-app' :commands)
;; shows up in all three without another edit.  KEY is a key sequence under
;; the leader; GROUP is a word such as talk, view, tools or dev; REGION names
;; the region the command works in, or nil.  Evil users get the leader on SPC
;; in the view maps when evil is loaded; the transcript's personal keys
;; belong in the user's own configuration, not here.

;;; Code:

(require 'seq)
(require 'nm-apps)

(defcustom nm-keys-leader "C-c n" "The key under which the commands live."
  :type 'string :group 'nm)

(defvar nm-keys--rows nil "The table: each (COMMAND KEY GROUP REGION), in order added.")
(defvar nm-keys-map (make-sparse-keymap) "The leader map, built from the table.")

(defun nm-keys-add (command key group &optional region)
  "Put COMMAND in the table under KEY in GROUP, replacing an earlier row of it."
  (setq nm-keys--rows (append (assq-delete-all command nm-keys--rows)
                              (list (list command key group region))))
  (nm-keys-bind))

(defun nm-keys-rows (&optional group)
  "The rows of the table, only those of GROUP when given."
  (seq-filter (lambda (r) (or (null group) (equal (nth 2 r) group))) nm-keys--rows))

(defun nm-keys-bind ()
  "Build the leader map from the table and bind the leader."
  (setq nm-keys-map (make-sparse-keymap))
  (pcase-dolist (`(,cmd ,key . ,_) nm-keys--rows)
    (keymap-set nm-keys-map key cmd))
  (keymap-global-set nm-keys-leader nm-keys-map)
  (when (featurep 'evil)
    (let ((leader (lookup-key global-map (kbd nm-keys-leader))))
      (ignore leader)
      (with-no-warnings
        (evil-define-key* '(normal motion) nm-view-mode-map (kbd "SPC") nm-keys-map)))))

(defun nm-keys--candidates (rows)
  "ROWS as (LABEL . COMMAND) for a menu."
  (mapcar (lambda (r) (cons (format "%-8s %-6s %s  %s" (nth 2 r) (nth 1 r) (nth 0 r)
                                    (or (car (split-string (or (documentation (nth 0 r)) "") "\n")) ""))
                            (nth 0 r)))
          rows))

(defun nm-keys--pick (prompt rows)
  "Ask for one of ROWS with PROMPT and run it."
  (let* ((cands (nm-keys--candidates rows))
         (pick (completing-read prompt cands nil t)))
    (call-interactively (cdr (assoc pick cands)))))

(defun nm-keys-menu ()
  "Choose any command of the table."
  (interactive)
  (nm-keys--pick "Neomoon: " nm-keys--rows))

(defun nm-keys-tools ()
  "Choose a command of the tools and dev groups."
  (interactive)
  (nm-keys--pick "Tool: " (append (nm-keys-rows "tools") (nm-keys-rows "dev"))))

(defun nm-keys-init ()
  "Fill the table with the commands of core."
  (dolist (row '((nm-talk "t" "talk" foot) (nm-approvals "a" "talk" main)
                 (nm-state-inspect "i" "view" stage) (nm-live-reload "r" "dev")
                 (nm-settings "s" "view" main) (nm-region-next "o" "view")
                 (nm-keys-menu "?" "view")
                 (nm-keys-tools "T" "tools")))
    (apply #'nm-keys-add row)))

(provide 'nm-keys)
;;; nm-keys.el ends here
