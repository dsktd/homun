;;; neomoon-wisp-edit.el --- A wisp flies to the spot of a live edit and leaves a mark when it goes -*- lexical-binding: t -*-
;; SPDX-License-Identifier: Unlicense

;; Serves MISSION principles 4 (honest state) and 12 (calm).
;;
;; When a buffer shown in a window is reverted from disk, the old text (snapshot before the
;; revert) and the new are compared by prefix and suffix; the changed lines get a flash face, and
;; the wisp of whoever wrote the file (the newest edit in claude-follow's logs; the manager's when
;; it is the manager or nobody is known) flies to the last changed position and hovers.  The flash
;; goes at the next revert or Cal's next command, never on a timer.  Point and window start are
;; never touched.  With reduced motion (`neomoon-neomacs-fx' nil) no wisp is drawn, so only the
;; flash and the marks show.
;;
;; A wisp that leaves its edit spot (to another file, or idle) leaves a mark there: a dim "•" in
;; its colour, one per wisp per buffer, whose help-echo says who left off and when; a click jumps
;; point there.  The wisp's return to the buffer removes the mark and starts its flight from it.
;; (The mark is a glyph on every display; the GPU resting dot is not drawn yet.)
;;
;; Where an agent's wisp waits when its board row is out of view: `neomoon-wisp-edit-anchor'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'neomoon-wisp)

(declare-function claude-follow-last-edit "claude-follow")
(declare-function claude-follow--manager-p "claude-follow")

(defface neomoon-wisp-edit-flash '((t :inherit highlight))
  "The lines a live edit changed, until the next revert or command."
  :group 'neomoon-wisp)
(defface neomoon-wisp-edit-mark '((t :weight light))
  "The place mark a wisp leaves, over the wisp's own face."
  :group 'neomoon-wisp)

(defvar neomoon-wisp-edit--snapshot nil "(BUFFER . TEXT) taken before a revert.")
(defvar neomoon-wisp-edit--flash nil "Overlays of the current flash.")
(defvar neomoon-wisp-edit--spots nil
  "Alist of (ID BUFFER MARKER TIME PRESENT) per wisp: where it last edited.")
(defvar neomoon-wisp-edit--marks nil "Alist of ((ID . BUFFER) . OVERLAY).")

;;; Region and writer

(defun neomoon-wisp-edit-region (old new)
  "The changed region of NEW against OLD as (START . END), or nil.
Common prefix and suffix are stripped; positions count from 1."
  (unless (equal old new)
    (let* ((cmp (compare-strings old nil nil new nil nil))
           (lo (length old)) (ln (length new))
           (pre (if (eq cmp t) (min lo ln) (1- (abs cmp))))
           (suf 0))
      (while (and (< suf (- (min lo ln) pre))
                  (eq (aref old (- lo suf 1)) (aref new (- ln suf 1))))
        (setq suf (1+ suf)))
      (cons (1+ pre) (1+ (- ln suf))))))

(defun neomoon-wisp-edit-writer-id (row manager-p)
  "The wisp id for the follow log ROW; the manager's when ROW is nil or its own.
MANAGER-P says whether ROW's session is the manager's."
  (let ((agent (plist-get row :agent)))
    (cond ((null row) neomoon-wisp--manager-id)
          ((member agent '("claude" "main"))
           (if manager-p neomoon-wisp--manager-id (plist-get row :session)))
          (t agent))))

(defun neomoon-wisp-edit--writer (file)
  "(ID . ROW) of the wisp that wrote FILE last."
  (let ((row (and (require 'claude-follow nil t) (ignore-errors (claude-follow-last-edit file)))))
    (cons (neomoon-wisp-edit-writer-id
           row (and row (fboundp 'claude-follow--manager-p)
                    (claude-follow--manager-p (plist-get row :session))))
          row)))

;;; Flash

(defun neomoon-wisp-edit--unflash ()
  "Remove the flash and stop watching commands."
  (mapc #'delete-overlay neomoon-wisp-edit--flash)
  (setq neomoon-wisp-edit--flash nil)
  (remove-hook 'pre-command-hook #'neomoon-wisp-edit--unflash))

(defun neomoon-wisp-edit--flash (region)
  "Flash the lines of REGION in the current buffer."
  (neomoon-wisp-edit--unflash)
  (save-excursion
    (let* ((beg (progn (goto-char (car region)) (line-beginning-position)))
           (end (progn (goto-char (max (car region) (min (point-max) (cdr region))))
                       (line-end-position)))
           (ov (make-overlay beg (min (point-max) (1+ end)))))
      (overlay-put ov 'face 'neomoon-wisp-edit-flash)
      (overlay-put ov 'evaporate t)
      (push ov neomoon-wisp-edit--flash)))
  (add-hook 'pre-command-hook #'neomoon-wisp-edit--unflash))

;;; Marks

(defun neomoon-wisp-edit--face (id)
  "The face of wisp ID."
  (if (equal id neomoon-wisp--manager-id) 'neomoon-wisp-manager 'neomoon-wisp-agent))

(defun neomoon-wisp-edit-jump (event)
  "Jump point to the place mark clicked in EVENT."
  (interactive "e")
  (let* ((pos (event-start event)) (win (posn-window pos)) (at (posn-point pos)))
    (when (and (window-live-p win) at)
      (select-window win)
      (goto-char at))))

(defvar neomoon-wisp-edit-mark-map
  (let ((m (make-sparse-keymap)))
    (define-key m [mouse-1] #'neomoon-wisp-edit-jump)
    m)
  "Keymap of a place mark.")

(defun neomoon-wisp-edit--age (time)
  "TIME's age as 12s, 5m or 2h."
  (let ((s (max 0 (round (- (float-time) time)))))
    (cond ((< s 90) (format "%ds" s)) ((< s 5400) (format "%dm" (round s 60)))
          (t (format "%dh" (round s 3600))))))

(defun neomoon-wisp-edit--unmark (id buf)
  "Remove ID's mark in BUF."
  (when-let* ((cell (assoc (cons id buf) neomoon-wisp-edit--marks)))
    (delete-overlay (cdr cell))
    (setq neomoon-wisp-edit--marks (delq cell neomoon-wisp-edit--marks))))

(defun neomoon-wisp-edit--mark (id buf pos time)
  "Leave ID's one mark in BUF at POS, left at TIME."
  (neomoon-wisp-edit--unmark id buf)
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (let* ((at (max (point-min) (min pos (point-max))))
             (ov (make-overlay at at buf t)))
        (overlay-put ov 'before-string
                     (propertize "•" 'face (list 'neomoon-wisp-edit-mark (neomoon-wisp-edit--face id))
                                 'mouse-face 'highlight 'keymap neomoon-wisp-edit-mark-map
                                 'help-echo (lambda (&rest _)
                                              (format "%s left off here · %s · click to jump"
                                                      id (neomoon-wisp-edit--age time)))))
        (push (cons (cons id buf) ov) neomoon-wisp-edit--marks)))))

(defun neomoon-wisp-edit--leave (id &optional file)
  "Wisp ID leaves its edit spot (unless on FILE, its own): mark it."
  (when-let* ((e (assoc id neomoon-wisp-edit--spots))
              ((nth 4 e))
              ((buffer-live-p (nth 1 e)))
              ((not (and file (equal file (buffer-file-name (nth 1 e)))))))
    (setcar (nthcdr 4 e) nil)
    (neomoon-wisp-edit--mark id (nth 1 e) (marker-position (nth 2 e)) (nth 3 e))))

(defun neomoon-wisp-edit--arrive (id buf pos)
  "ID is at POS in BUF: drop its mark, note the spot; return the mark pos."
  (let* ((old (cdr (assoc (cons id buf) neomoon-wisp-edit--marks)))
         (from (and old (overlay-buffer old) (overlay-start old))))
    (neomoon-wisp-edit--unmark id buf)
    (when-let* ((e (assoc id neomoon-wisp-edit--spots)))
      (unless (eq (nth 1 e) buf) (neomoon-wisp-edit--leave id)))
    (setq neomoon-wisp-edit--spots
          (cons (list id buf (copy-marker pos) (float-time) t)
                (assoc-delete-all id neomoon-wisp-edit--spots)))
    from))

;;; The revert

(defun neomoon-wisp-edit--shown-p ()
  "Non-nil when a window of the wisps' frame shows the current buffer."
  (seq-some (lambda (w) (eq (window-buffer w) (current-buffer))) (neomoon-wisp--windows)))

(defun neomoon-wisp-edit--before-revert ()
  "Snapshot the text of a shown file buffer."
  (setq neomoon-wisp-edit--snapshot
        (and buffer-file-name (neomoon-wisp-edit--shown-p)
             (cons (current-buffer)
                   (save-restriction (widen) (buffer-substring-no-properties (point-min) (point-max)))))))

(defun neomoon-wisp-edit--fly (id file line from-pos)
  "Send ID's wisp to LINE of FILE, starting at FROM-POS' mark when it had one."
  (let* ((from (and from-pos (neomoon-wisp--file-spot file (line-number-at-pos from-pos))))
         (w (and (neomoon-wisp--gpu-p)
                 (or (if (equal id neomoon-wisp--manager-id)
                         (neomoon-wisp--manager)
                       (neomoon-wisp--agent-wisp id))
                     (neomoon-wisp--manager)))))
    (when w
      (neomoon-wisp--agent-work (plist-get w :id) file line)
      (when from
        (plist-put w :from from)
        (neomoon-wisp--push w from)))))

(defun neomoon-wisp-edit--after-revert ()
  "Flash what the revert changed and send the writer's wisp there."
  (when-let* ((snap neomoon-wisp-edit--snapshot)
              ((eq (car snap) (current-buffer)))
              (region (neomoon-wisp-edit-region
                       (cdr snap)
                       (save-restriction (widen) (buffer-substring-no-properties (point-min) (point-max))))))
    (setq neomoon-wisp-edit--snapshot nil)
    (neomoon-wisp-edit--flash region)
    (let* ((file buffer-file-name)
           (pos (max (car region) (1- (cdr region))))
           (id (car (neomoon-wisp-edit--writer file)))
           (from (neomoon-wisp-edit--arrive id (current-buffer) pos)))
      (neomoon-wisp-edit--fly id file (line-number-at-pos pos) from))))

;;; Leaving

(defun neomoon-wisp-edit--work-advice (id file &rest _)
  "Before agent ID works on FILE: leave a mark if that is elsewhere."
  (neomoon-wisp-edit--leave id file))
(defun neomoon-wisp-edit--rest-advice (id &rest _)
  "After agent ID's call ended: it is idle, leave a mark."
  (neomoon-wisp-edit--leave id))
(defun neomoon-wisp-edit--roam-advice (&rest _)
  "After the manager's wisp roams: it left its edit spot."
  (neomoon-wisp-edit--leave neomoon-wisp--manager-id))

;;; Where an agent waits

(defun neomoon-wisp-edit--board-slot (id)
  "A spot on the board window edge by ID order, nil without a board."
  (when-let* ((win (and (frame-live-p neomoon-wisp--frame)
                        (get-buffer-window "*claude-board*" neomoon-wisp--frame))))
    (let* ((edges (window-inside-pixel-edges win))
           ;; the order the agents came on the board (`neomoon-wisp--agents' is newest first)
           (ids (let ((all (reverse (mapcar #'car neomoon-wisp--agents))))
                  (if (member id all) all (append all (list id)))))
           (n (max 1 (length ids)))
           (i (or (seq-position ids id) 0))
           (h (- (nth 3 edges) (nth 1 edges) 40)))
      (cons (- (nth 2 edges) 28)
            (+ (nth 1 edges) 20 (round (* (max h 0) (/ (float i) n))))))))

(defun neomoon-wisp-edit-anchor (id)
  "Where agent ID lingers with its board row out of view.
The file it last edited when a window shows it, else a slot along the
board window's edge (agents never stack), else the corner."
  (or (when-let* ((e (assoc id neomoon-wisp-edit--spots))
                  ((buffer-live-p (nth 1 e)))
                  (file (buffer-file-name (nth 1 e))))
        (neomoon-wisp--file-spot file (with-current-buffer (nth 1 e)
                                        (line-number-at-pos (marker-position (nth 2 e))))))
      (neomoon-wisp-edit--board-slot id)
      (neomoon-wisp--fallback)))

(defun neomoon-wisp-edit-install ()
  "Install the hooks and advice; safe to run again on a live reload."
  (add-hook 'before-revert-hook #'neomoon-wisp-edit--before-revert)
  (add-hook 'after-revert-hook #'neomoon-wisp-edit--after-revert)
  (advice-add 'neomoon-wisp--agent-work :before #'neomoon-wisp-edit--work-advice)
  (advice-add 'neomoon-wisp--agent-rest :after #'neomoon-wisp-edit--rest-advice)
  (advice-add 'neomoon-wisp--manager-roam :after #'neomoon-wisp-edit--roam-advice))

(neomoon-wisp-edit-install)

(provide 'neomoon-wisp-edit)
;;; neomoon-wisp-edit.el ends here
