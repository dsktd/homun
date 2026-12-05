;;; claude-agent-view.el --- Read a subagent in the transcript window -*- lexical-binding: t -*-

;; The view is in one of two states, kept as a frame parameter: `main' (the transcript window shows
;; what it showed) or (viewing FILE) (it shows the subagent transcript FILE, and the compose box is
;; hidden unless FILE belongs to a session that takes messages).  `claude-agent-view-open' enters
;; it, `claude-agent-view-leave' restores the buffer that was there and the box.

(require 'claude-transcript-faces)
(require 'cl-lib)
(require 'seq)
(require 'neomoon-apps)
(require 'neomoon-layout)

(declare-function claude-transcript-buffer "claude-transcript")
(declare-function claude-compose--route-for-file "claude-compose")
(declare-function claude-compose-route-buffer "claude-compose")
(declare-function claude-compose--show "claude-compose")
(declare-function claude-compose--pair "claude-compose")
(declare-function claude-compose--visible-routes "claude-compose")
(declare-function neomoon-iface-quote "neomoon-iface")

(defconst claude-agent-view--param 'claude-agent-view
  "Frame parameter holding (WINDOW PREVIOUS-BUFFER FILE) while an agent is viewed.")

;; The one focus switch: panels that follow a session add to this hook (the transcript and
;; compose are moved by `open' and `leave' themselves).
(defvar claude-agent-view-focus-functions nil
  "Called with the focused subagent's FILE, nil back on the main session, or the
symbol `all' for every agent.")

(defvar-local claude-agent-view--parent nil
  "In a subagent transcript: (BUFFER . MARKER), the transcript it was opened from
and the card point was on there.  q goes back to it.")
(put 'claude-agent-view--parent 'permanent-local t)

(defun claude-agent-view--saved (&optional frame)
  (frame-parameter frame claude-agent-view--param))

(defun claude-agent-view-state (&optional frame)
  "`main', or (viewing FILE) while the transcript window of FRAME shows a subagent."
  (if-let* ((saved (claude-agent-view--saved frame))
            ((window-live-p (car saved))))
      (list 'viewing (nth 2 saved))
    'main))

;;; Pins: a pinned window keeps its subject whatever the board selects.

(defconst claude-agent-view--pin-param 'neomoon-pinned
  "Window parameter: non-nil while the window ignores the board's focus changes.")

(defun claude-agent-view-pinned-p (&optional window)
  "Non-nil when WINDOW (default: the selected one) is pinned to its subject."
  (window-parameter (or window (selected-window)) claude-agent-view--pin-param))

(defun claude-agent-view--compose-pinned-p ()
  "A pinned compose window on the selected frame."
  (seq-find (lambda (w) (and (claude-agent-view-pinned-p w)
                             (string-prefix-p "*claude-compose" (buffer-name (window-buffer w)))))
            (window-list nil 'no-minibuf)))

;;;###autoload
(defun claude-agent-view-pin-toggle (&optional window)
  "Pin WINDOW (default: selected) to its current subject, or unpin it.
A pinned window ignores the board's selection; its header line says [pinned]."
  (interactive)
  (let* ((window (or window (selected-window)))
         (on (not (claude-agent-view-pinned-p window))))
    (set-window-parameter window claude-agent-view--pin-param on)
    (set-window-parameter
     window 'header-line-format
     (and on '(:eval (list (propertize " [pinned] " 'face 'warning)
                           (buffer-local-value 'header-line-format (current-buffer))))))
    (force-mode-line-update t)
    (message "Window %s" (if on "pinned to its subject" "follows the board again"))
    on))

(defun claude-agent-view--window ()
  (seq-find (lambda (w)
              (with-current-buffer (window-buffer w)
                (claude-transcript-buffer-p)))
            (window-list nil 'no-minibuf)))

(defun claude-agent-view-open (file)
  "Show the subagent transcript FILE in the transcript window, in place of the
session's; hide the compose box unless FILE's session takes messages."
  (require 'claude-transcript)
  (require 'claude-compose)
  (let ((window (or (car (claude-agent-view--saved)) (claude-agent-view--window))))
    (cond
     ((and (window-live-p window) (claude-agent-view-pinned-p window))
      (run-hook-with-args 'claude-agent-view-focus-functions file))
     ((not (window-live-p window))
      (neomoon-apps-run 'stage-agent-open file))
     (t
      (let* ((saved (claude-agent-view--saved))
             (viewing (and saved (window-live-p (car saved))))
             (parent (window-buffer window))
             (buffer (claude-transcript-buffer file)))
        (unless (eq parent buffer)
          (with-current-buffer buffer
            (setq claude-agent-view--parent
                  (list parent (copy-marker (window-point window)) (and viewing (nth 2 saved))))))
        (claude-agent-view--show window (if viewing (nth 1 saved) parent) file)
        (run-hook-with-args 'claude-agent-view-focus-functions file))))))

(defun claude-agent-view--show (window root file)
  "Show the transcript FILE in WINDOW, ROOT being what WINDOW showed before any
agent, with FILE's compose box or none."
  (set-frame-parameter nil claude-agent-view--param (list window root file))
  (neomoon-layout-show (claude-transcript-buffer file) window)
  (unless (claude-agent-view--compose-pinned-p)
    (if-let* ((route (claude-compose--route-for-file file)))
        (claude-compose--show route)
      (claude-compose--pair)))
  (select-window window))

(defun claude-agent-view-leave (&optional focus)
  "Back to the main transcript: restore the buffer the window showed, and its box.
FOCUS is what the panels that follow the focus get (default nil, the main
session; `all' for every agent)."
  (interactive)
  (when-let* ((saved (claude-agent-view--saved))
              ((window-live-p (car saved)))
              ((not (claude-agent-view-pinned-p (car saved)))))
    (set-frame-parameter nil claude-agent-view--param nil)
    (let ((buffer (nth 1 saved)))
      (when (buffer-live-p buffer)
        (neomoon-layout-show buffer (car saved))
        (claude-compose--pair)
        (when-let* ((file (claude-transcript-file buffer))
                    (route (claude-compose--route-for-file file))
                    ((not (assoc (claude-compose-route-buffer route)
                                 (claude-compose--visible-routes (selected-frame))))))
          (save-selected-window (claude-compose--show route)))))
    (select-window (car saved)))
  (unless (and (claude-agent-view--saved) (claude-agent-view-pinned-p (car (claude-agent-view--saved))))
    (set-frame-parameter nil claude-agent-view--param nil))
  (run-hook-with-args 'claude-agent-view-focus-functions focus))

(defun claude-agent-view-focus-all ()
  "Focus the panels on all agents: the transcript and compose box stay on the
manager, the activity feed merges every agent."
  (interactive)
  (claude-agent-view-leave 'all))

(defun claude-agent-view-quit ()
  "Back one level from a subagent: to the transcript it was opened from, point on
the card it was opened at; the main transcript when that is gone.  Outside a
subagent, bury the buffer."
  (interactive)
  (if (eq (claude-agent-view-state) 'main)
      (bury-buffer)
    (let* ((saved (claude-agent-view--saved))
           (window (car saved)))
      (pcase-let ((`(,parent ,marker ,file)
                   (buffer-local-value 'claude-agent-view--parent (window-buffer window))))
        (if (and file (buffer-live-p parent))
            (claude-agent-view--show window (nth 1 saved) file)
          (claude-agent-view-leave))
        (when (and (buffer-live-p parent) (eq (window-buffer window) parent))
          (with-current-buffer parent (goto-char marker))
          (set-window-point window marker))))))

(defun claude-agent-view-quit-or-quote ()
  "In a subagent, `claude-agent-view-quit'; elsewhere q of the interface state."
  (interactive)
  (if (and (consp (claude-agent-view-state))
           (eq (selected-window) (car (claude-agent-view--saved))))
      (claude-agent-view-quit)
    (call-interactively #'neomoon-iface-quote)))

(provide 'claude-agent-view)
;;; claude-agent-view.el ends here
