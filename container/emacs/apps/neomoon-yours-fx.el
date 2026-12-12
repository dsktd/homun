;;; neomoon-yours-fx.el --- The Yours view's moments: entries added, changed, done -*- lexical-binding: t -*-

;; This is free and unencumbered software released into the public domain.

;;; Commentary:

;; Links the board and the Yours view through the animation layer.  Work happens only on an
;; edge: a revert of the Yours buffer (before and after it, the entries are read once, O(entries))
;; or `d'.  Each entry is keyed by project/title and carries its TODO state and a hash of its body;
;; the difference of the two readings is a list of events:
;;
;;   added    an agent's wisp (the entry's :AGENT: property names a live one) or else the manager's
;;            flies to the entry and pulses (drops a card), and the line fades in
;;   changed  a glyph-sized pulse at the end of the line (a region effect, ~0.5 s)
;;   done     the removed line stays a moment as a ghost that dissolves; the agent's board row pulses
;;
;; Reduced motion (`neomoon-neomacs-fx' nil), GNU Emacs and the phone get only a brief highlight
;; (pulse.el).  One animation plays at a time, at most `neomoon-yours-fx-queue-max' wait, the
;; rest are dropped.  The only timers are one-shots for an animation's own steps (`neomoon-sched').

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'pulse)
(require 'color)
(require 'neomoon-sched)

(declare-function org-entry-get "org")
(declare-function org-get-todo-state "org")
(declare-function org-get-heading "org")
(declare-function org-end-of-subtree "org")
(declare-function neomoon-has "neomoon-host")
(declare-function neomoon-region-fx-add "neomoon-region-fx")
(declare-function neomoon-region-fx-rect "neomoon-region-fx")
(declare-function neomoon-wisp-touch "neomoon-wisp")
(declare-function neomoon-wisp--agent-rest "neomoon-wisp")
(declare-function neomoon-wisp-row-pulse "neomoon-wisp")
(declare-function claude-board--pulse-row "claude-board")
(defvar neomoon-neomacs-fx)
(defvar neomoon-wisp--wisps)
(defvar neomoon-wisp--agents)

(defvar neomoon-yours-fx-queue-max 3 "Animations that may wait behind the one playing; more are dropped.")
(defvar neomoon-yours-fx-step 0.12 "Seconds between two steps of a fade.")
(defvar neomoon-yours-fx-flourish 0.5 "Seconds a changed entry's flourish lasts.")
(defvar neomoon-yours-fx-touch 0.9 "Seconds an added entry's animation holds the queue (the wisp's flight).")

(defvar-local neomoon-yours-fx--before nil "The entries read before the revert in progress.")
(defvar neomoon-yours-fx--queue nil "Waiting animations, oldest first: (KIND BUFFER POS INFO).")
(defvar neomoon-yours-fx--playing nil "Non-nil while an animation plays.")

;;; Reading and comparing

(defun neomoon-yours-fx-entries ()
  "The entries of this Org buffer: a list of (KEY STATE HASH POS AGENT TEXT).
KEY is project/title, STATE the TODO keyword, HASH one of the body, POS the
heading's start, AGENT the :AGENT: property, TEXT the heading line."
  (save-excursion
    (save-restriction
      (widen)
      (goto-char (point-min))
      (let ((case-fold-search nil) project out)
        (while (re-search-forward "^\\(\\*\\*?\\) " nil t)
          (let ((beg (match-beginning 0)))
            (if (= (length (match-string 1)) 1)
                (setq project (org-get-heading t t t t))
              (let ((eol (line-end-position))
                    (end (save-excursion (org-end-of-subtree t t) (point))))
                (push (list (concat project "/" (org-get-heading t t t t))
                            (org-get-todo-state)
                            (sxhash-equal (buffer-substring-no-properties eol end))
                            beg
                            (org-entry-get beg "AGENT")
                            (buffer-substring-no-properties beg eol))
                      out)))
            (forward-line 1)))
        (nreverse out)))))

(defun neomoon-yours-fx-diff (before after)
  "Events from the entries BEFORE to AFTER.
Both are as `neomoon-yours-fx-entries' gives them.  A list of
\(KIND POS INFO) in buffer order, KIND `added', `changed' or `done', INFO
the entry.  A done entry's POS is where it was, clamped later."
  (let ((old (make-hash-table :test #'equal)) (new (make-hash-table :test #'equal)) out)
    (dolist (e before) (puthash (car e) e old))
    (dolist (e after) (puthash (car e) e new))
    (dolist (e after)
      (let ((o (gethash (car e) old)))
        (cond ((null o) (push (list 'added (nth 3 e) e) out))
              ((not (and (equal (nth 1 o) (nth 1 e)) (eql (nth 2 o) (nth 2 e))))
               (push (list 'changed (nth 3 e) e) out)))))
    (dolist (o before)
      (unless (gethash (car o) new)
        (push (list 'done (nth 3 o) o) out)))
    (sort out (lambda (a b) (< (nth 1 a) (nth 1 b))))))

;;; Hooks: the edges

(defun neomoon-yours-fx-before-revert ()
  "Read the entries before the revert."
  (setq neomoon-yours-fx--before (ignore-errors (neomoon-yours-fx-entries))))

(defun neomoon-yours-fx-after-revert ()
  "Compare with the reading before the revert and play what changed."
  (condition-case err
      (when-let* ((before neomoon-yours-fx--before))
        (setq neomoon-yours-fx--before nil)
        (dolist (ev (neomoon-yours-fx-diff before (neomoon-yours-fx-entries)))
          (neomoon-yours-fx-emit (car ev) (current-buffer) (nth 1 ev) (nth 2 ev))))
    (error (message "Yours fx: %s" (error-message-string err)))))

(defun neomoon-yours-fx-setup ()
  "Hook the revert edges in the current (Yours) buffer."
  (add-hook 'before-revert-hook #'neomoon-yours-fx-before-revert nil t)
  (add-hook 'after-revert-hook #'neomoon-yours-fx-after-revert 90 t))

;;; The queue

(defun neomoon-yours-fx-emit (kind buffer pos info)
  "Queue the animation of KIND at POS of BUFFER for entry INFO; drop it when full."
  (when (and (buffer-live-p buffer) (get-buffer-window buffer t))
    (when (< (length neomoon-yours-fx--queue) neomoon-yours-fx-queue-max)
      (setq neomoon-yours-fx--queue
            (append neomoon-yours-fx--queue (list (list kind buffer pos info)))))
    (unless neomoon-yours-fx--playing (neomoon-yours-fx--next))))

(defun neomoon-yours-fx--next ()
  "Play the next waiting animation, if any."
  (setq neomoon-yours-fx--playing nil)
  (when-let* ((job (pop neomoon-yours-fx--queue)))
    (setq neomoon-yours-fx--playing t)
    (let ((secs (condition-case err (apply #'neomoon-yours-fx--play job)
                  (error (message "Yours fx: %s" (error-message-string err)) 0))))
      (neomoon-yours-fx--after (or secs 0) #'neomoon-yours-fx--next 'yours-fx-next))))

(defun neomoon-yours-fx--after (secs fn name)
  "Call FN once, SECS from now, under NAME (a one-shot of the scheduler)."
  (neomoon-sched-cancel name)
  (neomoon-sched-after-idle 0 fn name :wait secs :always t))

;;; Playing

(defun neomoon-yours-fx-motion-p (buffer)
  "Non-nil when BUFFER's window can show more than a highlight."
  (when-let* ((win (get-buffer-window buffer t)))
    (and (bound-and-true-p neomoon-neomacs-fx)
         (display-graphic-p (window-frame win))
         (require 'neomoon-host nil t) (neomoon-has 'gpu-fx))))

(defun neomoon-yours-fx--line (buffer pos)
  "The start and end of the line at POS of BUFFER, POS clamped to the buffer."
  (with-current-buffer buffer
    (save-excursion
      (goto-char (max (point-min) (min pos (point-max))))
      (cons (line-beginning-position) (line-end-position)))))

(defun neomoon-yours-fx--play (kind buffer pos info)
  "Play KIND at POS of BUFFER for entry INFO; return the seconds it takes."
  (when (buffer-live-p buffer)
    (let ((motion (neomoon-yours-fx-motion-p buffer))
          (line (neomoon-yours-fx--line buffer pos)))
      (pcase kind
        ('done (neomoon-yours-fx--ghost buffer (car line) (nth 5 info) motion)
               (when motion (neomoon-yours-fx--board-pulse (nth 4 info)))
               (if motion (* 4 neomoon-yours-fx-step) pulse-delay))
        ((guard (not motion))
         (with-current-buffer buffer
           (pulse-momentary-highlight-region (car line) (cdr line)))
         (* pulse-iterations pulse-delay))
        ('added (neomoon-yours-fx--fade-in buffer line)
                (neomoon-yours-fx--drop buffer (car line) (nth 4 info))
                neomoon-yours-fx-touch)
        ('changed (neomoon-yours-fx--flourish buffer line) neomoon-yours-fx-flourish)))))

(defun neomoon-yours-fx--blend (a b f)
  "Colour A moved F (0 to 1) of the way to colour B, as a hex string.
Nil without both."
  (when-let* ((x (ignore-errors (color-name-to-rgb a))) (y (ignore-errors (color-name-to-rgb b))))
    (apply #'color-rgb-to-hex (append (cl-mapcar (lambda (p q) (+ p (* f (- q p)))) x y) '(2)))))

(defun neomoon-yours-fx--steps (ov faces)
  "Give overlay OV each face of FACES in turn, a step apart, then delete it."
  (if (null faces)
      (delete-overlay ov)
    (when (overlay-buffer ov)
      (overlay-put ov 'face (car faces))
      (neomoon-yours-fx--after neomoon-yours-fx-step
                                (lambda () (neomoon-yours-fx--steps ov (cdr faces)))
                                'yours-fx-step))))

(defun neomoon-yours-fx--fades (from to)
  "Foreground faces from colour FROM toward TO in three steps."
  (delq nil (mapcar (lambda (f) (when-let* ((c (neomoon-yours-fx--blend from to f))) `(:foreground ,c)))
                    '(0.25 0.5 0.75))))

(defun neomoon-yours-fx--fade-in (buffer line)
  "Fade the LINE (BEG . END) of BUFFER in from the background."
  (with-current-buffer buffer
    (let ((ov (make-overlay (car line) (cdr line)))
          (bg (face-background 'default nil t)) (fg (face-foreground 'default nil t)))
      (overlay-put ov 'priority 100)
      (neomoon-yours-fx--steps ov (neomoon-yours-fx--fades bg fg)))))

(defun neomoon-yours-fx--ghost (buffer pos text motion)
  "Show TEXT, a removed line, at POS of BUFFER for a moment.
With MOTION it dissolves into the background; else it is a brief highlight."
  (with-current-buffer buffer
    (let ((ov (make-overlay pos pos)))
      (overlay-put ov 'priority 100)
      (overlay-put ov 'before-string
                   (propertize (concat (or text "") "\n")
                               'face (if motion '(:strike-through t) 'pulse-highlight-start-face)))
      (if motion
          (let ((faces (neomoon-yours-fx--fades (face-foreground 'shadow nil t)
                                                 (face-background 'default nil t))))
            (neomoon-yours-fx--ghost-steps ov faces))
        (neomoon-yours-fx--after pulse-delay (lambda () (delete-overlay ov)) 'yours-fx-step)))))

(defun neomoon-yours-fx--ghost-steps (ov faces)
  "Step the ghost overlay OV through FACES, then delete it."
  (if (or (null faces) (not (overlay-buffer ov)))
      (delete-overlay ov)
    (let ((s (overlay-get ov 'before-string)))
      (overlay-put ov 'before-string
                   (propertize s 'face (append '(:strike-through t) (car faces))))
      (neomoon-yours-fx--after neomoon-yours-fx-step
                                (lambda () (neomoon-yours-fx--ghost-steps ov (cdr faces)))
                                'yours-fx-step))))

(defun neomoon-yours-fx--flourish (buffer line)
  "A glyph-sized pulse at the end of LINE (BEG . END) of BUFFER.
A highlight where the region layer cannot draw."
  (let* ((win (get-buffer-window buffer t))
         (end (cdr line))
         (rect (with-current-buffer buffer
                 (when (require 'neomoon-region-fx nil t)
                   (neomoon-region-fx-rect win (max (car line) (1- end)) end t))))
         (h (and rect (nth 3 rect)))
         (glyph (and rect (list (+ (nth 0 rect) (nth 2 rect)) (nth 1 rect) h h)))
         (rgb (or (ignore-errors (color-name-to-rgb (face-foreground 'font-lock-keyword-face nil t)))
                  '(1.0 1.0 1.0))))
    (unless (and glyph (neomoon-region-fx-add 'pulse glyph (apply #'vector rgb)
                                              :duration neomoon-yours-fx-flourish :strength 0.8))
      (with-current-buffer buffer (pulse-momentary-highlight-region (car line) end)))))

;;; Wisps and the board

(defun neomoon-yours-fx-agent-id (name)
  "The id of the live agent wisp NAME names, or nil.
NAME matches the end of its id, its agent type or its role."
  (when (and name (boundp 'neomoon-wisp--wisps))
    (seq-some (lambda (w)
                (let* ((id (format "%s" (plist-get w :id)))
                       (e (cdr (assoc (plist-get w :id) (bound-and-true-p neomoon-wisp--agents)))))
                  (when (and (plist-get w :agent) (not (plist-get w :fade))
                             (or (string-suffix-p name id)
                                 (equal name (plist-get e :type)) (equal name (plist-get e :role))))
                    (plist-get w :id))))
              neomoon-wisp--wisps)))

(defun neomoon-yours-fx--drop (buffer pos agent)
  "The wisp of AGENT, or the manager's, flies to POS of BUFFER and pulses there."
  (when (require 'neomoon-wisp nil t)
    (let ((id (neomoon-yours-fx-agent-id agent)))
      (when (and (neomoon-wisp-touch buffer pos nil id) id)
        (neomoon-wisp--agent-rest id)))))

(defun neomoon-yours-fx--board-pulse (agent)
  "Pulse the board row of AGENT's live wisp once, when one is shown."
  (when-let* ((id (neomoon-yours-fx-agent-id agent))
              (board (get-buffer "*claude-board*")))
    (with-current-buffer board
      (let ((at (point-min)) task)
        (while (and at (< at (point-max)) (not task))
          (let ((tk (get-text-property at 'claude-board-task)))
            (when (and tk (string-suffix-p id (format "%s" (plist-get tk :id)))) (setq task tk)))
          (setq at (next-single-property-change at 'claude-board-task)))
        (when task
          (when (fboundp 'claude-board--pulse-row) (claude-board--pulse-row task))
          (when (fboundp 'neomoon-wisp-row-pulse) (neomoon-wisp-row-pulse task)))))))

(provide 'neomoon-yours-fx)
;;; neomoon-yours-fx.el ends here
