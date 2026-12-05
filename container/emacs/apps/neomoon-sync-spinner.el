;;; neomoon-sync-spinner.el --- the phone's "checking / synced" cue in the strip -*- lexical-binding: t -*-

;; While the update check or an update runs, the strip shows a spinner and "Checking…" or "Updating…".
;; When it ends: "✓ Synced" for a moment that fades out, "Update ●" when something changed, or a
;; "✗ Check failed" that stays until tapped or the next check succeeds.
;;
;; The model is pure: `neomoon-sync-begin', `neomoon-sync-finish' and `neomoon-sync-tick' map a state
;; to the next one, `neomoon-sync-render' maps a state to a string.  The drawing part owns one timer,
;; alive only while the state is animated, and redraws only the selected window's header line.
;;
;; State: nil, (checking . FRAME), (updating . FRAME), (synced . TICKS), (dot) or (failed).

(require 'cl-lib)

(defconst neomoon-sync-frames ["⠋" "⠙" "⠹" "⠸" "⠼" "⠴" "⠦" "⠧" "⠇" "⠏"]
  "Spinner glyphs, all in the phone's glyph list (`claude-remote-glyph-ok').")
(defconst neomoon-sync-interval 0.11 "Seconds per tick: about 9 frames a second.")
(defconst neomoon-sync-hold 18 "Ticks \"Synced\" stays solid (about 2 s).")
(defconst neomoon-sync-fade 5 "Ticks the fade takes (about 0.6 s); the last one removes the string.")

(defvar neomoon-sync--state nil "The state, see the file header.")
(defvar neomoon-sync--timer nil "The one timer, or nil.")

;;; The model

(defun neomoon-sync-begin (state kind)
  "STATE after a check or update of KIND (`checking' or `updating') starts.
A running update keeps its label when a check starts under it."
  (if (and (eq kind 'checking) (eq (car-safe state) 'updating))
      state
    (cons kind 0)))

(defun neomoon-sync-finish (_state result)
  "The state after a run ends with RESULT: `ok', `changed' or `error'."
  (pcase result
    ('ok '(synced . 0))
    ('changed '(dot))
    (_ '(failed))))

(defun neomoon-sync-tick (state)
  "STATE one timer tick later."
  (pcase state
    (`(,(or 'checking 'updating) . ,n) (cons (car state) (mod (1+ n) (length neomoon-sync-frames))))
    (`(synced . ,n) (and (< (1+ n) (+ neomoon-sync-hold neomoon-sync-fade)) (cons 'synced (1+ n))))
    (_ state)))

(defun neomoon-sync-animated-p (state)
  "Non-nil when STATE needs the timer."
  (and (memq (car-safe state) '(checking updating synced)) t))

(defun neomoon-sync-fade-step (state)
  "How far STATE has faded, 0 (solid) to `neomoon-sync-fade' (gone)."
  (if (eq (car-safe state) 'synced) (max 0 (- (cdr state) neomoon-sync-hold -1)) 0))

(defun neomoon-sync-blend (fg bg step total)
  "The color STEP of TOTAL from FG toward BG, as \"#rrggbb\", or nil when unknown."
  (let ((a (color-values fg)) (b (color-values bg)))
    (when (and a b)
      (apply #'format "#%02x%02x%02x"
             (cl-mapcar (lambda (x y) (round (/ (+ x (* (/ (float step) total) (- y x))) 257.0))) a b)))))

(defun neomoon-sync-render (state &optional fg bg)
  "The string for STATE, or nil.  FG and BG are the colors the fade runs between."
  (pcase state
    (`(checking . ,n) (propertize (format "%s Checking…" (aref neomoon-sync-frames n)) 'face 'shadow))
    (`(updating . ,n) (propertize (format "%s Updating…" (aref neomoon-sync-frames n)) 'face 'shadow))
    (`(synced . ,_)
     (let* ((k (neomoon-sync-fade-step state))
            (color (and (> k 0) fg bg (neomoon-sync-blend fg bg k neomoon-sync-fade))))
       (propertize "✓ Synced" 'face (if color `(:foreground ,color) 'success))))
    ('(dot) (propertize "Update ●" 'face 'warning))
    ('(failed) (propertize "✗ Check failed" 'face 'error))))

;;; Drawing

(defun neomoon-sync--redraw ()
  "Redraw the selected window's header line only."
  (with-current-buffer (window-buffer (selected-window))
    (force-mode-line-update)))

(defun neomoon-sync--tick ()
  (setq neomoon-sync--state (neomoon-sync-tick neomoon-sync--state))
  (unless (neomoon-sync-animated-p neomoon-sync--state) (neomoon-sync--stop))
  (neomoon-sync--redraw))

(defun neomoon-sync--stop ()
  (when (timerp neomoon-sync--timer) (cancel-timer neomoon-sync--timer))
  (setq neomoon-sync--timer nil))

(defun neomoon-sync--set (state)
  "Make STATE current; the timer runs exactly while it is animated."
  (setq neomoon-sync--state state)
  (if (neomoon-sync-animated-p state)
      (unless neomoon-sync--timer
        (setq neomoon-sync--timer (run-at-time neomoon-sync-interval neomoon-sync-interval #'neomoon-sync--tick)))
    (neomoon-sync--stop))
  (neomoon-sync--redraw))

(defun neomoon-sync-clear ()
  "Drop the cue (a tap on it)."
  (neomoon-sync--set nil))

(defun neomoon-sync-string ()
  "The cue for the strip, tappable, or nil.
A tap clears it and opens the update dialog."
  (when-let* ((text (neomoon-sync-render neomoon-sync--state
                                         (face-foreground 'shadow nil t) (face-background 'header-line nil t))))
    (concat "  " (if (fboundp 'claude-phone--tap)
                     (claude-phone--tap text (lambda ()
                                               (neomoon-sync-clear)
                                               (when (fboundp 'claude-remote-update-open) (claude-remote-update-open))))
                   text))))

;;; The hooks into the updater

(defun neomoon-sync--around-check (orig done)
  "Advice for `neomoon--check': show the spinner, then the result."
  (neomoon-sync--set (neomoon-sync-begin neomoon-sync--state 'checking))
  (funcall orig (lambda (state)
                  (neomoon-sync--set
                   (neomoon-sync-finish neomoon-sync--state
                                        (cond ((plist-get state :error) 'error)
                                              ((> (or (plist-get state :changed) 0) 0) 'changed)
                                              (t 'ok))))
                  (when done (funcall done state)))))

(defun neomoon-sync--before-update (&rest _)
  (neomoon-sync--set (neomoon-sync-begin neomoon-sync--state 'updating)))

(defun neomoon-sync--before-done (_n msg)
  (when msg (neomoon-sync--set (neomoon-sync-finish neomoon-sync--state 'error))))

(defun neomoon-sync-install ()
  "Advise the updater so the strip shows its progress."
  (advice-add 'neomoon--check :around #'neomoon-sync--around-check)
  (advice-add 'claude-remote-update-now :before #'neomoon-sync--before-update)
  (advice-add 'claude-remote-update--done :before #'neomoon-sync--before-done))

(provide 'neomoon-sync-spinner)
;;; neomoon-sync-spinner.el ends here
