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

(require 'cl-lib)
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
    (nm-keys-evil-install)))

;;; The SPC leader: Doom's menus for the keys Cal uses (b, w, t), as transients

(require 'transient)
(require 'winner)
(require 'windmove)
(require 'ibuffer)
(require 'recentf)
(require 'dired)
(require 'nm-region)

(transient-define-prefix nm-keys-buffer-menu ()
  "Buffers (SPC b)."
  ["Buffer"
   [("b" "Switch" switch-to-buffer) ("l" "Last" mode-line-other-buffer)
    ("n" "Next" next-buffer) ("p" "Previous" previous-buffer)]
   [("k" "Kill" kill-current-buffer) ("s" "Save" save-buffer)
    ("r" "Revert" revert-buffer) ("i" "List" ibuffer)]])

(transient-define-prefix nm-keys-window-menu ()
  "Windows (SPC w): every region splits both ways."
  ["Window"
   [("h" "Left" windmove-left) ("j" "Down" windmove-down)
    ("k" "Up" windmove-up) ("l" "Right" windmove-right) ("w" "Next" other-window)]
   [("v" "Split right" nm-region-split-right) ("s" "Split below" nm-region-split-below)
    ("d" "Close area" nm-region-close-area) ("=" "Balance" balance-windows)]
   [("e" "View of this window" nm-region-pick) ("m" "Focus toggle" nm-region-focus-toggle)
    ("o" "Next tab" nm-region-next) ("u" "Undo" winner-undo)]])

(transient-define-prefix nm-keys-toggle-menu ()
  "Toggle (SPC t)."
  ["Toggle"
   [("l" "Line numbers" display-line-numbers-mode) ("w" "Visual lines" visual-line-mode)
    ("r" "Read only" read-only-mode) ("f" "Focus" nm-region-focus-toggle)]])

(transient-define-prefix nm-keys-file-menu ()
  "Files (SPC f)."
  ["File"
   [("f" "Find file" find-file) ("r" "Recent" recentf-open) ("d" "Directory" dired)]
   [("s" "Save" save-buffer) ("S" "Save as" write-file)]])

(transient-define-prefix nm-keys-leader-menu ()
  "The leader menu (SPC)."
  [["Go" ("." "Find file" find-file) ("," "Switch buffer" switch-to-buffer)
    (":" "M-x" execute-extended-command) (";" "Eval" eval-expression)]
   ["Menus" ("b" "+buffer" nm-keys-buffer-menu) ("w" "+window" nm-keys-window-menu)
    ("f" "+file" nm-keys-file-menu) ("t" "+toggle" nm-keys-toggle-menu)]
   ["Neomoon" ("n" "Commands" nm-keys-menu) ("T" "Tools" nm-keys-tools)
    ("W" "Work" nm-region-work) ("z" "Focus" nm-region-focus-toggle) ("o" "Next tab" nm-region-next)]])

(defvar nm-keys-step-function #'nm-keys--region-step
  "Called with 1 (gt) or -1 (gT) by the tab keys; an app may replace it.")

(defun nm-keys--region-step (n)
  "Step the region tab forward on gt; there is no way back."
  (when (> n 0) (nm-region-next)))

(defun nm-keys-tab-next () "Step to the next tab." (interactive) (funcall nm-keys-step-function 1))
(defun nm-keys-tab-prev () "Step to the previous tab." (interactive) (funcall nm-keys-step-function -1))

(defvar-keymap nm-keys-evil-map :doc "SPC and gt/gT for evil, as an intercept map.")
(define-minor-mode nm-keys-evil-mode
  "Holds `nm-keys-evil-map' active everywhere."
  :global t :group 'nm :keymap nm-keys-evil-map)

(defun nm-keys-evil-install ()
  "Make SPC the leader and gt the tab key in evil's normal, motion, visual states."
  (when (featurep 'evil)
    (with-no-warnings
      (dolist (state '(normal motion visual))
        (when (evil-state-p state)
          (evil-define-key* state nm-keys-evil-map
            (kbd "SPC") #'nm-keys-leader-menu (kbd "gt") #'nm-keys-tab-next
            (kbd "gT") #'nm-keys-tab-prev)
          (evil-make-intercept-map nm-keys-evil-map state t))))
    (nm-keys-evil-mode 1)))

(defun nm-keys--digraph-quiet (fn &rest args)
  "Call FN with ARGS; a mouse event in the digraph prompt is a quiet quit."
  (condition-case err
      (apply fn args)
    (wrong-type-argument
     (if (and (eq (nth 1 err) 'characterp) (consp (nth 2 err)))
         (signal 'quit nil)
       (signal (car err) (cdr err))))))

(with-eval-after-load 'evil
  (advice-add 'evil-read-digraph-char-with-overlay :around #'nm-keys--digraph-quiet))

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

(defun nm-keys--tool-suffixes (_)
  "The tools menu: a suffix per row of the tools and dev groups."
  (transient-parse-suffixes
   'nm-keys-tools
   (cl-loop for (cmd key) in (append (nm-keys-rows "tools") (nm-keys-rows "dev"))
            unless (eq cmd 'nm-keys-tools)
            collect (list key (car (split-string (or (documentation cmd) (symbol-name cmd)) "\n"))
                          cmd))))

(transient-define-prefix nm-keys-tools ()
  "The tools menu (SPC T): the tools and dev rows of the table, by their keys."
  [:class transient-column :description "Tools" :setup-children nm-keys--tool-suffixes])

(defun nm-keys-init ()
  "Fill the table with the commands of core."
  (winner-mode 1)
  (dolist (row '((nm-talk "t" "talk" foot) (nm-approvals "a" "talk" main)
                 (nm-state-inspect "i" "view" stage) (nm-live-reload "r" "dev")
                 (nm-settings "s" "view" main) (nm-region-next "o" "view")
                 (nm-region-focus-toggle "z" "view") (nm-region-work "w" "view") (nm-region-reset "L" "view")
                 (nm-keys-menu "?" "view")
                 (nm-keys-tools "T" "tools")))
    (apply #'nm-keys-add row)))

(provide 'nm-keys)
;;; nm-keys.el ends here
