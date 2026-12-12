;;; neomoon-flanks-fold.el --- Lab: tool runs fold to one line in the transcript -*- lexical-binding: t -*-

;; With `neomoon-layout-flanks-fold-tools' on and `neomoon-layout-flanks-mode' on, each consecutive
;; run of tool rows in a transcript shows as one line, `⚙ N tools ▸' (a spinner while one runs).
;; A click or TAB on it unfolds that run (its rows then open one by one as usual); RET jumps to
;; that run in the activity panel.  A display overlay over the
;; existing nodes: how nodes are built is not touched.  The overlays are made again, on an idle
;; timer, after the buffer changes.

;;; Code:

(require 'cl-lib)
(require 'subr-x)

(defvar neomoon-layout-flanks-mode)
(defvar claude-transcript-view--model)
(defvar claude-transcript-mode-hook)
(defvar widgetry-spinner-interval)
(declare-function claude-transcript-model-node "claude-transcript-model")
(declare-function claude-transcript-node-data "claude-transcript-model")
(declare-function neomoon-view-region "neomoon-view")
(declare-function widgetry-spinner-frame "widgetry-core")
(declare-function neomoon-activity-buffer-get "neomoon-activity")
(declare-function neomoon-activity--main-target "neomoon-activity")
(declare-function neomoon-layout-pop "neomoon-layout")

(defun neomoon-flanks-fold--sync (symbol value)
  "Set SYMBOL to VALUE, then fold or unfold the open transcripts."
  (set-default symbol value)
  (when (fboundp 'neomoon-flanks-fold-sync) (neomoon-flanks-fold-sync)))

(defcustom neomoon-layout-flanks-fold-tools nil
  "Non-nil: fold each run of tool rows in the transcript to one line.
Only takes effect while `neomoon-layout-flanks-mode' is on."
  :type 'boolean :group 'neomoon-flanks :set #'neomoon-flanks-fold--sync)

(defvar-local neomoon-flanks-fold--timer nil)
(defvar neomoon-flanks-fold--spinner nil "The repeating timer that turns the spinners.")

(defun neomoon-flanks-fold-active-p ()
  "Non-nil when tool runs are to be folded."
  (and neomoon-layout-flanks-fold-tools (bound-and-true-p neomoon-layout-flanks-mode)))

(defun neomoon-flanks-fold--running-p (key)
  "Non-nil when the tool node KEY has no result yet."
  (when-let* (((boundp 'claude-transcript-view--model))
              (model claude-transcript-view--model)
              (node (ignore-errors (claude-transcript-model-node model key))))
    (null (plist-get (claude-transcript-node-data node) :result))))

(defun neomoon-flanks-fold--runs ()
  "The finished tool runs of the buffer: a list of (START END KEYS).
A run counts only once a message (reply text or a prompt) follows it, so the
tools of the turn in progress stay open until something is said after them."
  (let ((pos (point-min)) runs run)
    (while (< pos (point-max))
      (let* ((key (get-text-property pos 'neomoon-view-key))
             (next (next-single-property-change pos 'neomoon-view-key nil (point-max))))
        (cond ((eq (car-safe key) 'tool)
               (if run
                   (setf (nth 1 run) next (nth 2 run) (cons key (nth 2 run)))
                 (setq run (list pos next (list key)))))
              ((and run (memq (car-safe key) '(text prompt)))
               (push run runs) (setq run nil)))
        (setq pos next)))
    (nreverse runs)))

(defun neomoon-flanks-fold--text (overlay)
  "The one line OVERLAY shows."
  (let ((n (overlay-get overlay 'neomoon-flanks-count)))
    (propertize
     (format "%s %d tool%s ▸\n"
             (if (overlay-get overlay 'neomoon-flanks-running)
                 (if (fboundp 'widgetry-spinner-frame) (widgetry-spinner-frame) "…")
               "⚙")
             n (if (= n 1) "" "s"))
     ;; `default' last: the string is drawn over the run's first character, a gap line or
     ;; a boxed command among them, and must not take its height or box
     'face '(claude-transcript-tool default))))

(defvar-local neomoon-flanks-fold--opened nil
  "The first node keys of the runs the user opened; those runs are not folded again.")

(defvar neomoon-flanks-fold-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "RET") #'neomoon-flanks-fold-jump)
    (define-key map (kbd "TAB") #'neomoon-flanks-fold-open)
    (define-key map [mouse-1] #'neomoon-flanks-fold-open)
    map))

(defun neomoon-flanks-fold-open ()
  "Unfold the run of tool rows at point, so each row can be opened on its own."
  (interactive)
  (let* ((o (seq-find (lambda (o) (eq (overlay-get o 'category) 'neomoon-flanks-fold))
                      (overlays-at (point))))
         (first (car (and o (overlay-get o 'neomoon-flanks-keys)))))
    (unless o (user-error "No folded tool run here"))
    (push first neomoon-flanks-fold--opened)
    (neomoon-flanks-fold--draw (current-buffer))))

(defun neomoon-flanks-fold--clear ()
  "Remove the fold overlays of this buffer."
  (remove-overlays (point-min) (point-max) 'category 'neomoon-flanks-fold))

(defun neomoon-flanks-fold--draw (buffer)
  "Make the fold overlays of BUFFER again."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (setq neomoon-flanks-fold--timer nil)
      (neomoon-flanks-fold--clear)
      (when (neomoon-flanks-fold-active-p)
        (let (running)
          (pcase-dolist (`(,start ,end ,keys) (neomoon-flanks-fold--runs))
            (unless (member (car (last keys)) neomoon-flanks-fold--opened)
             (let ((o(make-overlay start end nil t nil)))
              ;; A leading blank line (a padded node's gap) stays outside the fold
              (when (eq (char-after start) ?\n) (move-overlay o (1+ start) end))
              (overlay-put o 'category 'neomoon-flanks-fold)
              (overlay-put o 'neomoon-flanks-count (length keys))
              (overlay-put o 'neomoon-flanks-keys (reverse keys))
              (overlay-put o 'neomoon-flanks-running
                           (and (seq-some #'neomoon-flanks-fold--running-p keys) t))
              (when (overlay-get o 'neomoon-flanks-running) (setq running t))
              (overlay-put o 'display (neomoon-flanks-fold--text o))
              (overlay-put o 'keymap neomoon-flanks-fold-map)
              (overlay-put o 'mouse-face 'highlight)
              (overlay-put o 'help-echo "Click or TAB to unfold; RET shows it in the activity panel"))))
          (when running (neomoon-flanks-fold--spin-start)))))))

(defun neomoon-flanks-fold--spin ()
  "Turn the spinners of the folded runs, in every buffer that has one running."
  (let (any)
    (dolist (buffer (buffer-list))
      (with-current-buffer buffer
        (dolist (o (overlays-in (point-min) (point-max)))
          (when (and (eq (overlay-get o 'category) 'neomoon-flanks-fold)
                     (overlay-get o 'neomoon-flanks-running))
            (setq any t)
            (overlay-put o 'display (neomoon-flanks-fold--text o))))))
    (unless any (neomoon-flanks-fold--spin-stop))))

(defun neomoon-flanks-fold--spin-start ()
  "Start the spinner timer when it is not running."
  (unless neomoon-flanks-fold--spinner
    (setq neomoon-flanks-fold--spinner
          (run-with-timer 0.1 (if (boundp 'widgetry-spinner-interval) widgetry-spinner-interval 0.1)
                          #'neomoon-flanks-fold--spin))))

(defun neomoon-flanks-fold--spin-stop ()
  "Stop the spinner timer."
  (when (timerp neomoon-flanks-fold--spinner) (cancel-timer neomoon-flanks-fold--spinner))
  (setq neomoon-flanks-fold--spinner nil))

(defun neomoon-flanks-fold--changed (&rest _)
  "`after-change-functions': draw the folds again when the buffer holds still."
  (unless neomoon-flanks-fold--timer
    (setq neomoon-flanks-fold--timer
          (run-with-idle-timer 0.15 nil #'neomoon-flanks-fold--draw (current-buffer)))))

(defun neomoon-flanks-fold--attach ()
  "Fold the tool runs of the current transcript buffer, or unfold them."
  (if (neomoon-flanks-fold-active-p)
      (progn (add-hook 'after-change-functions #'neomoon-flanks-fold--changed nil t)
             (neomoon-flanks-fold--draw (current-buffer)))
    (remove-hook 'after-change-functions #'neomoon-flanks-fold--changed t)
    (when (timerp neomoon-flanks-fold--timer) (cancel-timer neomoon-flanks-fold--timer))
    (setq neomoon-flanks-fold--timer nil)
    (neomoon-flanks-fold--clear)))

(defun neomoon-flanks-fold-sync ()
  "Fold or unfold every open transcript as the two switches now say."
  (dolist (buffer (buffer-list))
    (with-current-buffer buffer
      (when (derived-mode-p 'claude-transcript-mode) (neomoon-flanks-fold--attach))))
  (unless (neomoon-flanks-fold-active-p) (neomoon-flanks-fold--spin-stop)))

(add-hook 'claude-transcript-mode-hook #'neomoon-flanks-fold--attach)
(add-hook 'neomoon-layout-flanks-mode-hook #'neomoon-flanks-fold-sync)

(defun neomoon-flanks-fold-jump ()
  "Jump from the folded run at point to that run in the activity panel."
  (interactive)
  (let* ((o (seq-find (lambda (o) (eq (overlay-get o 'category) 'neomoon-flanks-fold))
                      (overlays-at (point))))
         (keys (and o (overlay-get o 'neomoon-flanks-keys))))
    (unless o (user-error "No folded tool run here"))
    (require 'neomoon-activity)
    (let ((buffer (neomoon-activity-buffer-get (neomoon-activity--main-target))))
      (unless (neomoon-layout-pop buffer) (pop-to-buffer buffer))
      (with-current-buffer buffer
        (when-let* ((region (seq-some (lambda (key) (neomoon-view-region (cadr key))) keys)))
          (dolist (w (get-buffer-window-list buffer nil t))
            (set-window-point w (car region)))
          (goto-char (car region)))))))

(provide 'neomoon-flanks-fold)
;;; neomoon-flanks-fold.el ends here
