;;; neomoon-leader.el --- SPC, the leader menu of the plain flavour, as transients -*- lexical-binding: t -*-

;; Doom's SPC leader for a daemon without Doom (the plain flavour, so Neomacs): SPC in evil's
;; normal, motion and visual states opens `neomoon-leader', a transient whose keys are Doom's
;; default ones (SPC f f, SPC b k, SPC w d ...), each group a transient of its own.  It is an
;; intercept map, so it wins over every mode's own SPC; insert state keeps SPC for typing.
;; SPC m opens the current mode's own menu: the transient `neomoon-bind-leader' built from its
;; bindings, else the mode's ? menu.  SPC H is `neomoon-tools' (C-c c).  gt and gT switch
;; role in every Neomoon buffer, through the same map.  Under Doom, which has
;; its own leader, `neomoon-leader-mode' is never turned on.

;;; Code:

(require 'transient)
(require 'seq)
(require 'subr-x)
(require 'winner)
(require 'neomoon-apps)

;; SPC w u / C-r need winner's history; without the mode the window menu fails to open
(winner-mode 1)

(dolist (f '(neomoon-layout-peek claude-board neomoon-activity claude-doctor neomoon-updates))
  (autoload f (symbol-name f) nil t))
(autoload 'claude-agent-view-pin-toggle "claude-agent-view" nil t)
(load "helpful-autoloads" t t)  ; SPC h: the daemon never loads package autoloads itself
(declare-function evil-define-key* "evil-core")
(declare-function evil-make-intercept-map "evil-core")
(declare-function consult-ripgrep "consult")
(declare-function neomoon-layout-zoom-toggle "neomoon-layout")
(declare-function project-root "project")
(defvar neomoon-layout-lock)

(defun neomoon-leader-project-search ()
  "Search the project (ripgrep when there is one, `project-find-regexp' otherwise)."
  (interactive)
  (if (executable-find "rg") (consult-ripgrep) (call-interactively #'project-find-regexp)))

(defun neomoon-leader-directory-search ()
  "Search the files under this directory."
  (interactive)
  (if (executable-find "rg") (consult-ripgrep default-directory) (call-interactively #'rgrep)))

(defun neomoon-leader-find-file-in-project ()
  "Find a file in this project, anywhere when there is none (Doom's SPC SPC)."
  (interactive)
  (call-interactively (if (project-current) #'project-find-file #'find-file)))

(defun neomoon-leader-copy-file-path ()
  "Copy the file (or directory) of this buffer."
  (interactive)
  (let ((path (or buffer-file-name default-directory)))
    (kill-new path)
    (message "Copied %s" path)))

(defun neomoon-leader-kill-other-buffers ()
  "Kill every file and plain buffer but this one; Neomoon views stay."
  (interactive)
  (dolist (buffer (buffer-list))
    (unless (or (eq buffer (current-buffer)) (get-buffer-window buffer t)
                (string-prefix-p " " (buffer-name buffer)))
      (when (buffer-file-name buffer) (kill-buffer buffer))))
  (message "Killed the other file buffers"))

(defun neomoon-leader--locked-p ()
  "Non-nil when this frame shows a locked layout."
  (and (bound-and-true-p neomoon-layout-lock)
       (seq-some (lambda (w) (window-parameter w 'neomoon-region)) (window-list nil 'nomini))))

(defun neomoon-leader-maximize ()
  "Make this window the only one, unless the layout is locked."
  (interactive)
  (if (neomoon-leader--locked-p)
      (message "The layout is locked: its windows stay (the Layout setting unlocks it)")
    (delete-other-windows)))

(defun neomoon-leader-delete-window ()
  "Delete this window; a locked layout region refuses as the layout says."
  (interactive)
  ;; `delete-window' honours a region's `delete-window' parameter (`neomoon-layout--keep')
  (delete-window))

(defun neomoon-leader-scratch ()
  "Show the *scratch* buffer."
  (interactive)
  (pop-to-buffer (get-scratch-buffer-create)))

;;;; The local leader: SPC m

(defvar neomoon-leader-local-menus nil
  "(MODE . PREFIX) per mode with a local leader, from `neomoon-leader-local-define'.")

(defun neomoon-leader--describe (command)
  "A short label for COMMAND: its name without the package prefix."
  (let ((name (symbol-name command)))
    (replace-regexp-in-string "\\`\\(claude\\|homun\\|neomoon\\)-\\([a-z]+-\\)?" "" name)))

(defun neomoon-leader-local-define (mode bindings)
  "Define the SPC m transient of MODE from BINDINGS, an alist of (KEY . COMMAND)."
  (let ((prefix (intern (format "neomoon-leader-local/%s" mode))))
    (eval `(transient-define-prefix ,prefix ()
             ,(format "The local leader of `%s'." mode)
             [,(format "%s" (string-remove-suffix "-mode" (symbol-name mode)))
              ,@(mapcar (lambda (b) (list (car b) (neomoon-leader--describe (cdr b)) (cdr b)))
                        bindings)])
          t)
    ;; the old name of the prefix still reaches it (a host adds suffixes to it by name)
    (let ((old (intern (format "homun-leader-local/%s" mode))))
      (defalias old prefix)
      (setplist old (symbol-plist prefix)))
    (setf (alist-get mode neomoon-leader-local-menus) prefix)
    prefix))

(defun neomoon-leader-local-menu ()
  "This buffer's menu: its SPC m transient, else its ? transient, or nil."
  (or (seq-some (lambda (entry)
                  (let ((mode (car entry)))
                    (and (or (derived-mode-p mode)
                             (and (boundp mode) (symbol-value mode)))
                         (cdr entry))))
                neomoon-leader-local-menus)
      (let ((command (key-binding "?")))
        (and (symbolp command) (get command 'transient--prefix) command))))

(defun neomoon-leader-local ()
  "Open the current mode's own menu (Doom's local leader, SPC m)."
  (interactive)
  (let ((menu (or (neomoon-leader-local-menu) (user-error "No local menu in %s" major-mode))))
    (call-interactively menu)))

;;;; The menus, Doom's default keys

(transient-define-prefix neomoon-leader-file ()
  "Files (SPC f)."
  ["File"
   [("f" "Find file" find-file)
    ("r" "Recent file" consult-recent-file)
    ("d" "Directory" dired)
    ("F" "Find file from here" find-file-other-window)]
   [("s" "Save" save-buffer)
    ("S" "Save as" write-file)
    ("R" "Rename" rename-visited-file)
    ("y" "Copy path" neomoon-leader-copy-file-path)]])

(transient-define-prefix neomoon-leader-buffer-menu ()
  "Buffers (SPC b)."
  ["Buffer"
   [("b" "Switch" consult-buffer)
    ("B" "Switch (all)" switch-to-buffer)
    ("i" "List" ibuffer)
    ("l" "Last" mode-line-other-buffer)]
   [("n" "Next" next-buffer)
    ("]" "Next" next-buffer)
    ("p" "Previous" previous-buffer)
    ("[" "Previous" previous-buffer)]
   [("k" "Kill" kill-current-buffer)
    ("d" "Kill" kill-current-buffer)
    ("K" "Kill other file buffers" neomoon-leader-kill-other-buffers)
    ("z" "Bury" bury-buffer)]
   [("s" "Save" save-buffer)
    ("S" "Save all" save-some-buffers)
    ("r" "Revert" revert-buffer)
    ("x" "Scratch" neomoon-leader-scratch)]])

(transient-define-prefix neomoon-leader-window ()
  "Windows (SPC w)."
  ["Window"
   [("h" "Left" windmove-left)
    ("j" "Down" windmove-down)
    ("k" "Up" windmove-up)
    ("l" "Right" windmove-right)
    ("w" "Next" other-window)]
   [("v" "Split right" split-window-right)
    ("s" "Split below" split-window-below)
    ("d" "Delete" neomoon-leader-delete-window)
    ("c" "Delete" neomoon-leader-delete-window)
    ("q" "Quit" quit-window)]
   [("=" "Balance" balance-windows)
    ("m" "Zoom toggle" neomoon-layout-zoom-toggle)
    ("o" "Only this, peek or pin" neomoon-layout-peek)
    ("e" "View of this window" neomoon-picker)
    ("p" "Pin to its subject" claude-agent-view-pin-toggle)
    ("u" "Undo" winner-undo)
    ("C-r" "Redo" winner-redo)]
   [("H" "Swap left" windmove-swap-states-left)
    ("J" "Swap down" windmove-swap-states-down)
    ("K" "Swap up" windmove-swap-states-up)
    ("L" "Swap right" windmove-swap-states-right)]])

(transient-define-prefix neomoon-leader-search ()
  "Search (SPC s)."
  ["Search"
   [("s" "Buffer" consult-line)
    ("b" "Buffer" consult-line)
    ("i" "Symbol" consult-imenu)]
   [("p" "Project" neomoon-leader-project-search)
    ("d" "Directory" neomoon-leader-directory-search)
    ("r" "Replace" query-replace-regexp)]])

(transient-define-prefix neomoon-leader-project ()
  "Project (SPC p)."
  ["Project"
   [("p" "Switch" project-switch-project)
    ("f" "Find file" project-find-file)
    ("b" "Buffer" consult-project-buffer)
    ("k" "Kill buffers" project-kill-buffers)]
   [("s" "Search" neomoon-leader-project-search)
    ("D" "Dired" project-dired)
    ("c" "Compile" project-compile)
    ("!" "Shell command" project-shell-command)
    ("&" "Async command" project-async-shell-command)]])

(transient-define-prefix neomoon-leader-help ()
  "Help (SPC h)."
  ["Describe"
   [("f" "Function" helpful-callable)
    ("v" "Variable" helpful-variable)
    ("k" "Key" helpful-key)
    ("x" "Command" helpful-command)
    ("o" "Symbol" helpful-symbol)]
   [("F" "Function (no macros)" helpful-function)
    ("m" "Macro" helpful-macro)
    ("." "At point" helpful-at-point)
    ("M" "Mode" describe-mode)
    ("b" "Bindings" describe-bindings)]
   [("E" "Face" describe-face)
    ("'" "Char" describe-char)
    ("p" "Package" describe-package)
    ("i" "Info" info)
    ("a" "Apropos" apropos)]
   [("w" "Where is" where-is)
    ("e" "Messages" view-echo-area-messages)
    ("l" "Lossage" view-lossage)
    ("t" "Theme" load-theme)]])

(declare-function neomoon-work-page "neomoon-work")

(defun neomoon-leader-work ()
  "Show the Work page on the stage and select it."
  (interactive)
  (require 'neomoon-work)
  (pop-to-buffer (neomoon-work-page)))

(transient-define-prefix neomoon-leader-open ()
  "Open (SPC o)."
  ["Open"
   [("b" "Bench" claude-board)
    ("i" "Activity" neomoon-activity)
    ("d" "Doctor" claude-doctor)
    ("u" "Updates" neomoon-updates)
    ("w" "Work" neomoon-leader-work)]
   [("c" "Neomoon" neomoon-cockpit)
    ("h" "Neomoon tools" neomoon-tools)
    ("-" "Dired here" dired-jump)
    ("e" "Eshell" eshell)]])

(defun neomoon-leader--plug-apps ()
  "Add the entries apps declare for SPC o (point `leader-open')."
  (neomoon-apps-transient 'neomoon-leader-open 'leader-open '(0 0 -1)))
(neomoon-leader--plug-apps)

(transient-define-prefix neomoon-leader-toggle ()
  "Toggle (SPC t)."
  ["Toggle"
   [("l" "Line numbers" display-line-numbers-mode)
    ("w" "Visual lines" visual-line-mode)
    ("r" "Read only" read-only-mode)]])

(defun neomoon-leader--plug-toggles ()
  "Add the entries apps declare for SPC t (point `leader-toggle')."
  (neomoon-apps-transient 'neomoon-leader-toggle 'leader-toggle '(0 0 -1)))
(neomoon-leader--plug-toggles)

(transient-define-prefix neomoon-leader-quit ()
  "Quit (SPC q)."
  ["Quit"
   [("q" "Close this client" save-buffers-kill-terminal)
    ("f" "Close this frame" delete-frame)]])

(declare-function claude-attn-alert-dismiss "claude-attn")
(declare-function claude-attn-alerts-list "claude-attn")

(transient-define-prefix neomoon-leader-notify ()
  "Notifications (SPC n)."
  ["Notify" [("l" "List alerts" claude-attn-alerts-list)
             ("d" "Dismiss newest alert" claude-attn-alert-dismiss)]])
(neomoon-apps-transient 'neomoon-leader-notify 'leader-notify '(0 0 -1)) ; apps' SPC n keys

(transient-define-prefix neomoon-leader ()
  "The leader menu (SPC), Doom's default keys."
  [["Go"
    ("SPC" "Find file in project" neomoon-leader-find-file-in-project)
    ("." "Find file" find-file)
    ("," "Switch buffer" consult-buffer)
    ("`" "Last buffer" mode-line-other-buffer)
    (":" "M-x" execute-extended-command)
    (";" "Eval" eval-expression)
    ("x" "Scratch" neomoon-leader-scratch)]
   ["Menus"
    ("f" "+file" neomoon-leader-file)
    ("b" "+buffer" neomoon-leader-buffer-menu)
    ("w" "+window" neomoon-leader-window)
    ("s" "+search" neomoon-leader-search)
    ("p" "+project" neomoon-leader-project)
    ("h" "+help" neomoon-leader-help)]
   [""
    ("o" "+open" neomoon-leader-open)
    ("n" "+notify" neomoon-leader-notify)
    ("t" "+toggle" neomoon-leader-toggle)
    ("q" "+quit" neomoon-leader-quit)
    ("m" "+local" neomoon-leader-local)
    ("H" "+neomoon" neomoon-tools)]])

;;;; SPC in evil's normal, motion and visual states, over every mode's own

(defvar-keymap neomoon-leader-mode-map :doc "Holds SPC for evil, as an intercept map.")

(define-minor-mode neomoon-leader-mode
  "SPC opens `neomoon-leader' in evil's normal, motion and visual states."
  :global t :group 'convenience :keymap neomoon-leader-mode-map)

(declare-function neomoon-switch-role "neomoon-role")
(declare-function neomoon-switch-role-previous "neomoon-role")

(defun neomoon-leader-neomoon-p ()
  "Non-nil in a Neomoon buffer: a claude- or homun- mode, or the compose box."
  (or (bound-and-true-p claude-compose-mode)
      (seq-some (lambda (mode) (string-match-p "\\`\\(claude\\|homun\\|neomoon\\)-" (symbol-name mode)))
                (cons major-mode (and (fboundp 'derived-mode-all-parents)
                                      (derived-mode-all-parents major-mode))))))

(defun neomoon-leader--in-neomoon (command)
  "A key binding that runs COMMAND in a Neomoon buffer and falls through elsewhere.
It falls through in evil's visual state too, which reads the normal state's
keys: a selection is never thrown away by COMMAND."
  `(menu-item "" ,command
              :filter ,(lambda (cmd)
                         (and (neomoon-leader-neomoon-p) (not (eq (bound-and-true-p evil-state) 'visual))
                              cmd))))

(declare-function neomoon-stage-tab-next "neomoon-stage-store")

(defun neomoon-leader-next (&optional previous)
  "The next stage tab in the stage's window, else the next role (PREVIOUS: back).
From a mouse button, the window under the pointer counts."
  (interactive)
  (let ((w (and (consp last-input-event) (posn-window (event-start last-input-event)))))
    (when (windowp w) (select-window w)))
  (cond ((not (eq (window-parameter nil 'neomoon-region) 'stage))
         (if previous (neomoon-switch-role-previous) (neomoon-switch-role)))
        (t (require 'neomoon-stage-store) (neomoon-stage-tab-next previous))))

(defun neomoon-leader-previous ()
  "The previous stage tab in the stage's window, else the previous role."
  (interactive)
  (neomoon-leader-next t))

(defvar neomoon-leader-states '(normal motion visual neomoon-interface)
  "The evil states where SPC is the leader; one not defined (yet) is skipped.")

(declare-function evil-state-p "evil-common")
(declare-function evil-normalize-keymaps "evil-core")

(defun neomoon-leader-install ()
  "Bind SPC in `neomoon-leader-mode-map' as an intercept map and turn the mode on.
Again after neomoon-iface defines its state; every buffer picks the map up now."
  (dolist (state neomoon-leader-states)
    (when (evil-state-p state)
      (evil-define-key* state neomoon-leader-mode-map (kbd "SPC") #'neomoon-leader)
      ;; gt / gT switch the stage's tabs in its window, else the role in every
      ;; Neomoon buffer (evil's tab keys elsewhere, and in visual state)
      (evil-define-key* state neomoon-leader-mode-map
        (kbd "gt") (neomoon-leader--in-neomoon #'neomoon-leader-next)
        (kbd "gT") (neomoon-leader--in-neomoon #'neomoon-leader-previous))
      (evil-make-intercept-map neomoon-leader-mode-map state t)))
  ;; The mouse's back and forward buttons do gT / gt: mouse-4/5 on Neomacs (its
  ;; wheel is wheel-up/down), mouse-8/9 on GNU X (where mouse-4/5 may be the wheel)
  (pcase-dolist (`(,keys ,cmd) `((("<mouse-8>" "<mouse-4>") ,#'neomoon-leader-previous)
                                 (("<mouse-9>" "<mouse-5>") ,#'neomoon-leader-next)))
    (dolist (key (if (fboundp 'neomacs-surface-create) keys (list (car keys))))
      (keymap-set neomoon-leader-mode-map key (neomoon-leader--in-neomoon cmd))))
  (neomoon-leader-mode 1)
  (dolist (buffer (buffer-list))
    (with-current-buffer buffer (evil-normalize-keymaps))))

(with-eval-after-load 'neomoon-iface
  (when (featurep 'evil) (neomoon-leader-install)))

(provide 'neomoon-leader)

;;; neomoon-leader.el ends here
