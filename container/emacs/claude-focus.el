;;; claude-focus.el --- What Emacs shows next, set by the Manager -*- lexical-binding: t -*-

;; The Manager picks what Emacs should show for the work at hand with
;; `claude-focus-set' (bin/claude-emacs show). It lives in the daemon for two
;; hours. A new frame starts on it (`claude-frame-start'); a frame that is
;; already open gets it in another window, without being raised, focused or
;; having its selected window or point touched.

(require 'neomoon-layout)
(require 'subr-x)
(require 'claude-identity)
(require 'neomoon-apps)

(defvar claude-focus-ttl 7200
  "Seconds a focus stays valid after `claude-focus-set'.")

(defvar claude-focus--state nil
  "The focus as (KIND ARG TITLE TIME), or nil.")

(declare-function neomoon-layout-apply "neomoon-layout")

(defun claude-focus--dashboard ()
  "The dashboard app's buffer, the scratch buffer without the app."
  (or (neomoon-apps-first 'dashboard-buffer) (get-scratch-buffer-create)))
(declare-function claude--report-buffer "claude" (file &optional title))
(declare-function claude-open-dir "claude" (dir))

(defun claude-focus--current ()
  "The focus as (KIND ARG TITLE), or nil when none is set or it expired."
  (pcase claude-focus--state
    (`(,kind ,arg ,title ,time)
     (when (< (- (float-time) time) claude-focus-ttl)
       (list kind arg title)))))

(defun claude-focus--buffer (kind arg)
  "A buffer showing ARG of the focus KIND, without displaying it."
  (pcase kind
    ('file (let* ((path (if (consp arg) (car arg) arg))
                  (buffer (let ((revert-without-query '(".*"))) (find-file-noselect path))))
             ;; Only place point in a buffer nobody is looking at
             (when (and (consp arg) (not (get-buffer-window buffer t)))
               (with-current-buffer buffer
                 (goto-char (point-min))
                 (forward-line (1- (cdr arg)))))
             buffer))
    ('dir (dired-noselect arg))
    ('diff (diff-no-select (car arg) (cdr arg) nil t))
    ('report (claude--report-buffer arg (nth 2 claude-focus--state)))
    ('dashboard (claude-focus--dashboard))
    (_ (user-error "Unknown focus %s" kind))))

(defun claude-focus--show-live (frame buffer title)
  "Show BUFFER beside the work in FRAME and say so, leaving the user's focus alone."
  (neomoon-layout-beside buffer frame)
  (message "%s: showing %s" claude-agent-name title))

(defun claude-focus-set (kind arg &optional title)
  "Make KIND the focus with target ARG; show it in a GUI frame if one exists.
KIND is `file' (ARG a path or (PATH . LINE)), `dir' (a path), `diff' (the
cons (A . B) of two paths), `report' (a path) or `dashboard' (ARG ignored).
TITLE names it in the echo area, and is the buffer name of a report."
  (let ((title (or title (pcase arg
                           ((pred stringp) (file-name-nondirectory (directory-file-name arg)))
                           (`(,(and (pred stringp) path) . ,_) (file-name-nondirectory path))
                           (_ (symbol-name kind))))))
    (setq claude-focus--state (list kind arg title (float-time)))
    (when-let* ((frame (and (not noninteractive)
                            (seq-find (lambda (f) (frame-parameter f 'window-system))
                                      (frame-list)))))
      (claude-focus--show-live frame (claude-focus--buffer kind arg) title))
    title))

(defun claude-focus-clear ()
  "Drop the focus."
  (setq claude-focus--state nil)
  t)

(defun claude-focus-show-here ()
  "Show the focus, or the dashboard when there is none, in the selected window."
  (interactive)
  (if-let* ((focus (claude-focus--current)))
      (pcase-let ((`(,kind ,arg ,_title) focus))
        (if (eq kind 'dir)
            (claude-open-dir arg)
          (switch-to-buffer (claude-focus--buffer kind arg))))
    (switch-to-buffer (claude-focus--dashboard))))

(defun claude-dashboard-initial-buffer ()
  "For `initial-buffer-choice': the focus, or the dashboard when there is none."
  (claude-focus-show-here)
  (current-buffer))

;;;###autoload
(defun claude-frame-start ()
  "What `homun emacs' without a file shows in the frame it just made.
The focus when one is set, else the default preset (`neomoon-layout-apply')."
  (if (or noninteractive (claude-focus--current))
      (claude-focus-show-here)
    (neomoon-layout-apply)))

(provide 'claude-focus)

;;; claude-focus.el ends here
