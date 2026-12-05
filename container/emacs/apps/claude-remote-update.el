;;; claude-remote-update.el --- the phone's Update button and dialog -*- lexical-binding: t -*-

;; The dialog is a child frame over the phone (like the recipient dropdown) with big touch buttons: no
;; minibuffer.  What it shows is `claude-remote-update-model', a function of the check's state
;; (`neomoon-update-state', set by the background check in the init.el block), so it is testable.

(require 'cl-lib)
(require 'subr-x)
(require 'neomoon-button)
(require 'neomoon-popup)
(require 'neomoon-compat)
(require 'neomoon-clock)
(require 'neomoon-sync-spinner)

(defvar neomoon-version)
(defvar neomoon-update-state)
(defvar neomoon-update-state-hook)
(declare-function neomoon--check "init")
(declare-function neomoon--delta "init")
(declare-function neomoon--promote "init")
(declare-function neomoon--restore "init")
(declare-function neomoon--good-differs-p "init")
(declare-function neomoon-sync "init")
(declare-function neomoon-update "init")
(declare-function neomoon-repair "init")
(declare-function claude-remote-stop "claude-remote")
(declare-function claude-remote-start "claude-remote")
(declare-function claude-remote-home-draw "claude-remote-home")

(defvar claude-remote-update--frame nil "The open dialog frame, or nil.")
(defvar claude-remote-update--line nil "Progress or the result of the last action, one line.")
(defvar claude-remote-update--busy nil "Non-nil while an action runs.")
(defvar claude-remote-update--restart nil "Non-nil when a start file changed: Emacs must restart.")

(defun claude-remote-update-dot-p (&optional state)
  "Non-nil when STATE (default `neomoon-update-state') shows a change or failure."
  (let ((state (or state (bound-and-true-p neomoon-update-state))))
    (and state (or (plist-get state :error) (> (or (plist-get state :changed) 0) 0)) t)))

(defun claude-remote-update-model (state current good-differs)
  "What the dialog shows, a plist, for STATE, CURRENT version and GOOD-DIFFERS.
:current, :gateway, :summary (one line) and :actions, the buttons in order of
`update', `full', `rollback', `retry' and `close'."
  (let ((err (plist-get state :error)) (n (or (plist-get state :changed) 0)))
    (list :current current :gateway (plist-get state :gateway)
          :summary (cond (err (format "Check failed: %s" err))
                         ((null state) "Not checked yet")
                         ((zerop n) "Up to date")
                         (t (format "%d file%s changed" n (if (= n 1) "" "s"))))
          :actions (append (if err '(retry) '(update)) '(full)
                           (and good-differs '(rollback)) '(close)))))

(defun claude-remote-update-info (state current &optional now max)
  "The lines the Settings tab and the dialog show for STATE and CURRENT version.
First when it was checked and when this phone last updated, then, when an
update is available, the two versions and what changed: the commit subjects
(newest first, MAX of them, default 8, then \"+N more\"), else the file names.
Plain strings; NOW defaults to the current time."
  (let* ((now (or now (float-time))) (max (or max 8))
         (checked (plist-get state :checked)) (updated (plist-get state :updated))
         (n (or (plist-get state :changed) 0))
         (what (or (plist-get state :subjects) (plist-get state :files))))
    (append
     (list (concat (if checked (format "checked %s" (neomoon-clock-ago (- now checked))) "not checked yet")
                   (and updated (format ", updated %s" (neomoon-clock-ago (- now updated))))))
     (when (and (not (plist-get state :error)) (> n 0))
       (cons (format "update available: %s -> %s" (or current "?") (or (plist-get state :gateway) "?"))
             (claude-remote-update--lines what max))))))

(defun claude-remote-update-restart-p ()
  "Non-nil when `kill-emacs' can start Emacs again (Emacs 29 and later, Android's
GUI included, where the system restarts it).  Older Emacs only exits."
  (>= emacs-major-version 29))

(defun claude-remote-update-restart-label ()
  "The restart button's label: says so when Emacs can only quit."
  (if (claude-remote-update-restart-p) "Restart Emacs" "Quit Emacs (open it again by hand)"))

(defun claude-remote-update-restart ()
  "Restart Emacs without asking about buffers, or just quit when it cannot restart."
  (interactive)
  (if (claude-remote-update-restart-p) (kill-emacs nil t) (kill-emacs)))

(defun claude-remote-update--lines (items max)
  "ITEMS as \"- item\" lines, at most MAX of them, then \"+N more\"."
  (append (mapcar (lambda (l) (concat "- " l)) (seq-take items max))
          (when (> (length items) max) (list (format "+%d more" (- (length items) max))))))

(defvar claude-remote-update--brought nil
  "What the last Update now brought: commit subjects, else file names.")

(defun claude-remote-update--set-line (text)
  (setq claude-remote-update--line text)
  (claude-remote-update--redraw))

(defun claude-remote-update--done (n msg)
  "Show the result of `neomoon--delta': N files, or MSG."
  (setq claude-remote-update--busy nil)
  (cond (msg (claude-remote-update--set-line (format "Failed: %s" msg)))
        ((eq n 'incompatible)
         (condition-case err
             (progn (neomoon-sync) (setq claude-remote-update--restart t)
                    (claude-remote-update--set-line "Updated; restart Emacs to load the start files"))
           (error (claude-remote-update--set-line (format "Failed: %s" (error-message-string err))))))
        ((eq n 'old-gateway) (neomoon-update) (claude-remote-update--set-line "Updated"))
        (t (when (> n 0) (neomoon--promote))
           (neomoon--check nil)
           (claude-remote-update--set-line (if (zerop n) "Already up to date"
                                             (format "Updated %d file%s" n (if (= n 1) "" "s")))))))

(defun claude-remote-update-now ()
  "Fetch what changed and load it."
  (interactive)
  (unless claude-remote-update--busy
    (setq claude-remote-update--busy t
          claude-remote-update--brought (let ((s (bound-and-true-p neomoon-update-state)))
                                          (or (plist-get s :subjects) (plist-get s :files))))
    (claude-remote-update--set-line "Updating…")
    (neomoon--delta #'claude-remote-update--done)))

(defun claude-remote-update--legacy-p ()
  "Non-nil when the init.el block predates the updater (no `neomoon--check')."
  (not (fboundp 'neomoon--check)))

(defun claude-remote-update-legacy ()
  "Fetch and load what changed with the old block's own updater."
  (interactive)
  (claude-remote-update--set-line "Fetching…")
  (run-at-time 0.05 nil
               (lambda ()
                 (condition-case err
                     (progn (funcall (neomoon-compat-update-function))
                            (claude-remote-update--set-line "Updated; pair again for the new updater"))
                   (error (claude-remote-update--set-line (format "Failed: %s" (error-message-string err))))))))

(defun claude-remote-update-full ()
  "Throw the cache away and fetch everything again."
  (interactive)
  (unless claude-remote-update--busy
    (setq claude-remote-update--busy t)
    (claude-remote-update--set-line "Fetching everything…")
    (run-at-time 0.05 nil
                 (lambda ()
                   (let ((ok (neomoon-repair)))
                     (setq claude-remote-update--busy nil)
                     (neomoon--check nil)
                     (claude-remote-update--set-line (if ok "Fetched everything again" "Failed: the last good copy is back")))))))

(defun claude-remote-update-rollback ()
  "Put the last copy that started cleanly (good/) back and reconnect."
  (interactive)
  (unless claude-remote-update--busy
    (condition-case err
        (progn (neomoon--restore)
               (claude-remote-stop) (claude-remote-start)
               (neomoon--check nil)
               (claude-remote-update--set-line "Rolled back"))
      (error (claude-remote-update--set-line (format "Failed: %s" (error-message-string err)))))))

(defun claude-remote-update-retry ()
  "Ask the gateway again."
  (interactive)
  (claude-remote-update--set-line "Checking…")
  (neomoon--check (lambda (_) (claude-remote-update--set-line nil))))

(defun claude-remote-update--buffer ()
  "The dialog's buffer, drawn from the model."
  (let ((buffer (get-buffer-create " *neomoon update*")))
    (with-current-buffer buffer
      (let* ((inhibit-read-only t)
             (m (if (claude-remote-update--legacy-p)
                    (list :current (bound-and-true-p neomoon-version)
                          :summary "Old init block: pair again once to get the updater"
                          :actions '(legacy close))
                  (claude-remote-update-model (bound-and-true-p neomoon-update-state)
                                              (bound-and-true-p neomoon-version)
                                              (ignore-errors (neomoon--good-differs-p))))))
        (special-mode)
        (erase-buffer)
        ;; quit-window hides a frame with `iconify-frame', which Android refuses
        (setq-local touch-screen-display-keyboard nil cursor-type nil mode-line-format nil
                    header-line-format nil tab-line-format nil
                    frame-auto-hide-function #'delete-frame)
        (insert (format " This phone  %s\n Gateway     %s\n\n %s\n"
                        (or (plist-get m :current) "?") (or (plist-get m :gateway) "?")
                        (plist-get m :summary)))
        (dolist (l (claude-remote-update-info (bound-and-true-p neomoon-update-state)
                                              (plist-get m :current)))
          (insert (propertize (format " %s\n" l) 'face 'shadow)))
        (when claude-remote-update--line (insert (format " %s\n" claude-remote-update--line)))
        (when (and claude-remote-update--brought (not claude-remote-update--busy))
          (dolist (l (claude-remote-update--lines claude-remote-update--brought 8))
            (insert (propertize (format " %s\n" l) 'face 'shadow))))
        (insert "\n")
        (dolist (a (plist-get m :actions))
          (pcase-let ((`(,label ,role ,fn)
                       (pcase a
                         ('legacy '("Update (full)" primary claude-remote-update-legacy))
                         ('update '("Update now" primary claude-remote-update-now))
                         ('retry '("Retry" primary claude-remote-update-retry))
                         ('full '("Full refetch" secondary claude-remote-update-full))
                         ('rollback '("Roll back" danger claude-remote-update-rollback))
                         ('close '("Close" secondary claude-remote-update-close)))))
            (insert (neomoon-button label (if claude-remote-update--busy 'disabled role) fn t) "\n\n")))
        (when claude-remote-update--restart
          (insert (neomoon-button (claude-remote-update-restart-label) 'primary
                                  #'claude-remote-update-restart t)
                  "\n"))
        (goto-char (point-min))))
    buffer))

(defun claude-remote-update--redraw ()
  "Draw the dialog again when it is open, and the home's button."
  (when (frame-live-p claude-remote-update--frame)
    (let ((buffer (claude-remote-update--buffer)))
      (set-window-buffer (frame-root-window claude-remote-update--frame) buffer)
      (fit-frame-to-buffer claude-remote-update--frame)))
  (when (fboundp 'claude-remote-home-draw) (claude-remote-home-draw)))

(defun claude-remote-update-close ()
  "Close the dialog."
  (interactive)
  (when (frame-live-p claude-remote-update--frame) (delete-frame claude-remote-update--frame))
  (setq claude-remote-update--frame nil))

(defun claude-remote-update-open ()
  "Open the update dialog over the phone and ask the gateway for its state."
  (interactive)
  (claude-remote-update-close)
  (setq claude-remote-update--line nil claude-remote-update--brought nil)
  (let* ((parent (selected-frame))
         (frame (make-frame `((parent-frame . ,parent) (minibuffer . nil) (undecorated . t)
                              (no-accept-focus . t) (no-other-frame . t) (skip-taskbar . t)
                              (child-frame-border-width . 2) (menu-bar-lines . 0)
                              (tool-bar-lines . 0) (tab-bar-lines . 0) (visibility . nil)
                              ,@(neomoon-popup-parameters)))))
    (setq claude-remote-update--frame frame)
    (set-window-buffer (frame-root-window frame) (claude-remote-update--buffer))
    (set-window-dedicated-p (frame-root-window frame) t)
    (fit-frame-to-buffer frame)
    (set-frame-position frame (max 0 (/ (- (frame-pixel-width parent) (frame-pixel-width frame)) 2))
                        (max 0 (/ (- (frame-pixel-height parent) (frame-pixel-height frame)) 3)))
    (make-frame-visible frame)
    (unless (claude-remote-update--legacy-p) (claude-remote-update-retry))))

(add-hook 'neomoon-update-state-hook #'claude-remote-update--redraw)

(neomoon-sync-install)
(neomoon-compat-boot)                 ; an old init.el block gets the updater from neomoon-boot.el

(provide 'claude-remote-update)
;;; claude-remote-update.el ends here
