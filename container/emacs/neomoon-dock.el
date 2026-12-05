;;; neomoon-dock.el --- The dock: a row of buttons above the stage -*- lexical-binding: t -*-

;; The views of the stage region (the tools, the scenes, the pages and any other buffer
;; shown there, files first of all) are buttons in `*neomoon: dock*', a one-line window
;; right above the stage window (region `dock' of neomoon-layout.el; the wide layout's
;; stage is a side window, which cannot be split, so its dock is its tab line).  Buttons are widgetry
;; buttons (`neomoon-button'), GPU-drawn under gpu-fx; the shown view is the active one; an
;; open file or page has a close ×; what does not fit goes behind a "+N ▾" pill.  gt and
;; gT (`neomoon-stage-tab-next', `-prev') walk the same list.  A layout without room for
;; the dock window (the narrow marquee, the phone) has no row: the stage's mode line names
;; the view and `neomoon-dock-pick' (g s) asks for another.

;;; Code:

(require 'homun-obsolete)
(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'neomoon-button)
(require 'neomoon-layout)
(require 'neomoon-stage-store)

(defconst neomoon-dock-buffer-name "*neomoon: dock*" "The dock's buffer.")

(defvar neomoon-dock--extras nil
  "Buffers besides the tools, scenes and pages that the stage showed.
Oldest first.")

(define-derived-mode neomoon-dock-mode special-mode "Dock"
  "The row of the stage's views."
  (setq-local cursor-type nil truncate-lines t mode-line-format nil header-line-format nil
              tab-line-format nil window-size-fixed 'height))

(defun neomoon-dock--buffer ()
  "The dock's buffer, made when absent."
  ;; A dock drawn before the rename keeps working: its buffer takes the new name
  (when-let* ((old (get-buffer "*homun: dock*")))
    (with-current-buffer old (rename-buffer neomoon-dock-buffer-name t)))
  (or (get-buffer neomoon-dock-buffer-name)
      (with-current-buffer (get-buffer-create neomoon-dock-buffer-name)
        (neomoon-dock-mode)
        (current-buffer))))

(defun neomoon-dock--extra-p (buffer)
  "Non-nil when BUFFER may be a pill of its own (not internal, not a stage page)."
  (and (buffer-live-p buffer)
       (not (string-prefix-p " " (buffer-name buffer)))
       (not (member (buffer-name buffer) (list neomoon-dock-buffer-name "*claude-layout*")))
       (not (memq buffer (neomoon-stage-pinned-buffers)))
       (not (memq buffer (neomoon-stage-tab-buffers)))))

(defun neomoon-dock--extras (&optional shown)
  "The open extra buffers; SHOWN, the stage's buffer, joins them when it is one."
  (setq neomoon-dock--extras (seq-filter #'neomoon-dock--extra-p neomoon-dock--extras))
  (when (and shown (neomoon-dock--extra-p shown))
    (cl-pushnew shown neomoon-dock--extras)
    (setq neomoon-dock--extras (append (delq shown neomoon-dock--extras) (list shown))))
  neomoon-dock--extras)

(defun neomoon-dock--close-buffer (buffer)
  "Close BUFFER, a view of the stage; its windows show another view first."
  (when (buffer-live-p buffer)
    (if-let* ((id (buffer-local-value 'neomoon-stage--id buffer)))
        (neomoon-stage-close "cal" id)
      (neomoon-stage--forget buffer))
    (neomoon-dock-refresh)))

(defun neomoon-dock--entries (&optional current)
  "The views as alists (name rare selected select close), CURRENT (default: the
stage window's buffer) the selected one."
  (let* ((current (or current (when-let* ((w (neomoon-layout-window 'stage))) (window-buffer w))
                      (window-buffer)))
         (tools (seq-filter (lambda (n) (assq n (neomoon-stage-tool-specs))) neomoon-stage-tools))
         (late (member 'todos tools))
         (tool (lambda (n)
                 (pcase-let ((`(,_ ,label ,peek ,open) (assq n (neomoon-stage-tool-specs))))
                   `((name . ,label) (rare . ,(eq n 'todos))
                     (selected . ,(and current (eq (funcall peek) current)))
                     (select . ,(lambda () (when-let* ((b (funcall open))) (neomoon-stage--tab-show b))))))))
         (view (lambda (b label)
                 `((name . ,label) (selected . ,(eq b current))
                   (select . ,(lambda () (when (buffer-live-p b) (neomoon-stage--tab-show b))))
                   (close . ,(lambda () (neomoon-dock--close-buffer b)))))))
    (append (mapcar tool (seq-take tools (- (length tools) (length late))))
            (mapcar (lambda (b) (funcall view b (neomoon-stage-label-of b))) (neomoon-stage-tab-buffers))
            (mapcar (lambda (b) (funcall view b (buffer-name b))) (neomoon-dock--extras current))
            (mapcar tool late))))

(defun neomoon-dock--cost (entry)
  "The columns ENTRY takes in the row: its pill, its close pill, a space."
  (let-alist entry (+ (min 22 (string-width .name)) 2 (if .close 3 0) 1)))

(defun neomoon-dock--split (entries width)
  "Split ENTRIES into (SHOWN . HIDDEN) for WIDTH columns.
The selected one always shows; the others join it in order, the rare ones last,
while they fit beside the overflow pill."
  (let* ((active (seq-find (lambda (e) (alist-get 'selected e)) entries))
         (rest (delq active (copy-sequence entries)))
         (ranked (append (seq-remove (lambda (e) (alist-get 'rare e)) rest)
                         (seq-filter (lambda (e) (alist-get 'rare e)) rest)))
         (shown (and active (list active)))
         (used (if active (neomoon-dock--cost active) 0)))
    (catch 'full
      (dolist (e ranked)
        (let ((cost (neomoon-dock--cost e)))
          (unless (<= (+ used cost (if (eq e (car (last ranked))) 0 6)) width)
            (throw 'full nil))
          (push e shown) (cl-incf used cost))))
    (cons (seq-filter (lambda (e) (memq e shown)) entries)
          (seq-remove (lambda (e) (memq e shown)) entries))))

(defun neomoon-dock--pick (entries)
  "Ask for one of ENTRIES and show it."
  (let* ((names (mapcar (lambda (e) (cons (alist-get 'name e) e)) entries))
         (pick (completing-read "View: " (mapcar #'car names) nil t)))
    (when-let* ((e (cdr (assoc pick names)))) (funcall (alist-get 'select e)))))

(defun neomoon-dock--row (entries width)
  "ENTRIES as buttons that fit WIDTH columns, in the current buffer's frame; a
\"+N ▾\" pill opens the rest."
  (let* ((split (neomoon-dock--split entries width)) (hidden (cdr split)))
    (concat (mapconcat
             (lambda (e)
               (let-alist e
                 (concat (neomoon-button (truncate-string-to-width .name 22 nil nil "…")
                                       (if .selected 'tab-active 'tab) .select)
                         (and .close (neomoon-button "×" 'tab .close)))))
             (car split) " ")
            (and hidden (concat " " (neomoon-button (format "+%d ▾" (length hidden)) 'tab
                                                  (lambda () (neomoon-dock--pick entries))))))))

(defvar neomoon-dock--drawing nil)
(defvar-local neomoon-dock--key nil "(ENTRIES . WIDTH) of the row drawn in this buffer.")

(defun neomoon-dock--window ()
  "The window the dock row is drawn for: the dock window, else the stage window
when it is a side window (the row is its tab line, see `neomoon-dock-line')."
  (or (neomoon-layout-window 'dock)
      (when-let* ((stage (neomoon-layout-window 'stage))
                  ((window-live-p stage))
                  ((window-parameter stage 'window-side)))
        stage)))

(defun neomoon-dock-line ()
  "The dock row as a tab line (`tab-line-format' of a side stage window)."
  (when-let* ((buffer (get-buffer neomoon-dock-buffer-name)))
    (with-current-buffer buffer (buffer-string))))

(defun neomoon-dock-refresh ()
  "Draw the dock again, when the layout has a dock window or a side stage."
  (interactive)
  (when-let* ((window (neomoon-dock--window))
              ((not neomoon-dock--drawing)))
    (let ((neomoon-dock--drawing t)
          (buffer (neomoon-dock--buffer)))
      (when (and (eq window (neomoon-layout-window 'dock)) (not (eq (window-buffer window) buffer)))
        (neomoon-layout-show buffer window))
      (with-current-buffer buffer
        (let* ((entries (neomoon-dock--entries))
               (key (cons entries (max 8 (window-body-width window)))))
          ;; The row is a function of the entries and the width: unchanged, it stays as drawn
          (unless (and (equal key neomoon-dock--key) (> (buffer-size) 0))
            (setq neomoon-dock--key key)
            (let ((inhibit-read-only t)
                  (row (neomoon-dock--row entries (cdr key))))
              (erase-buffer)
              (insert row)
              (set-buffer-modified-p nil)
              (force-mode-line-update t))))))))

(defun neomoon-dock-show ()
  "Show the dock buffer in the dock window (a side stage shows it in its tab line)
and draw it."
  (when-let* ((window (neomoon-dock--window)))
    (when (eq window (neomoon-layout-window 'dock))
      (neomoon-layout-show (neomoon-dock--buffer) window))
    (neomoon-dock-refresh)))

(defun neomoon-dock-next (&optional prev)
  "Show the next view of the dock (PREV: the previous one), wrapping."
  (interactive)
  (let* ((entries (neomoon-dock--entries))
         (n (length entries))
         (at (or (seq-position entries t (lambda (e _) (alist-get 'selected e))) (if prev 0 -1))))
    (when (> n 0)
      (funcall (alist-get 'select (nth (mod (+ at (if prev -1 1)) n) entries)))
      (neomoon-dock-refresh))))

(defun neomoon-dock-pick ()
  "Ask for a view of the stage and show it: the way in a layout without a dock."
  (interactive)
  (neomoon-dock--pick (neomoon-dock--entries)))

(defun neomoon-dock--update (&rest _)
  "Draw the dock again after the stage's buffer or the window sizes changed."
  (when (and (get-buffer neomoon-dock-buffer-name) (neomoon-dock--window))
    (neomoon-dock-refresh)))

(defun neomoon-dock--later ()
  "Draw the dock once Emacs is idle (a buffer died or came)."
  (when (get-buffer neomoon-dock-buffer-name)
    (run-at-time 0 nil #'neomoon-dock--update)))

(add-hook 'window-buffer-change-functions #'neomoon-dock--update)
(add-hook 'window-size-change-functions #'neomoon-dock--update)
(add-hook 'kill-buffer-hook #'neomoon-dock--later)

(defun neomoon-dock-adopt ()
  "Give every Neomoon frame that has no dock window one, and draw it.
Loading this file into a running session does it, so a layout built before the
dock existed gets its dock without a restart."
  (dolist (frame (frame-list))
    (when (and (frame-live-p frame) (neomoon-layout--shape frame))
      (with-selected-frame frame
        (when (neomoon-layout--ensure-dock)
          (neomoon-dock-show)
          (neomoon-layout--save))))))

(declare-function evil-global-set-key "evil-core")
(with-eval-after-load 'evil
  (evil-global-set-key 'normal (kbd "g s") #'neomoon-dock-pick))

(neomoon-dock-adopt)

(provide 'neomoon-dock)
;;; neomoon-dock.el ends here
