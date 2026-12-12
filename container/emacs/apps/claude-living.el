;;; claude-living.el --- Living conversation: revisions of past entries  -*- lexical-binding: t; -*-

;; The transcript as a living document (design: the living-conversation design note).
;; This file keeps the revision store and overlays the latest revision on the node model;
;; The manager revises its own entries with a line "revise <id>: <text>", played as live edits.
;; Draft edits (the user to the manager) are in claude-living-draft.el.  Loads only when
;; `neomoon-living' is on (claude-transcript-view.el).  On the phone there is no draft:
;; revised entries just show their latest text.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'json)
(require 'neomoon-paths)
(require 'claude-transcript-model)
(require 'claude-transcript-view)
(require 'claude-compose)

(defvar claude-transcript--file)
(defvar claude-living-draft-mode)
(declare-function claude-transcript--kind-of "claude-transcript")
(declare-function claude-transcript--text-of "claude-transcript")
(declare-function claude-transcript--content-of "claude-transcript")
(declare-function claude-living-draft-install "claude-living-draft")
(declare-function evil-define-key* "evil-core")

(defcustom claude-living-file
  (neomoon-service-file "transcript/revisions.jsonl")
  "The revision store: one JSON object a line (uuid old new ts by ref)."
  :type 'file :group 'claude)

(defcustom claude-living-step-seconds 0.03
  "Seconds between two word steps of a revision played into the transcript."
  :type 'number :group 'claude)

(defcustom claude-living-play-cap 1.5
  "Seconds a played revision takes at most; its steps get quicker to fit."
  :type 'number :group 'claude)

(defface claude-living-cursor
  '((t :inherit claude-transcript-claude-name :inverse-video t))
  "The manager's cursor while a revision plays."
  :group 'claude)

;;;; The store

(defvar claude-living--cache nil "(MTIME . (TABLE . REFS)) of the store as last read.")

(defun claude-living--records ()
  "The records of the store, oldest first."
  (when (file-readable-p claude-living-file)
    (with-temp-buffer
      (insert-file-contents claude-living-file)
      (let (out)
        (dolist (line (split-string (buffer-string) "\n" t))
          (when-let* ((r (ignore-errors (json-parse-string line :object-type 'alist))))
            (push r out)))
        (nreverse out)))))

(defun claude-living--table ()
  "Cons of a hash uuid to records (oldest first) and a hash of refs seen.
Cached by modification time."
  (let ((mtime (file-attribute-modification-time (file-attributes claude-living-file))))
    (unless (and claude-living--cache (equal (car claude-living--cache) mtime))
      (let ((table (make-hash-table :test #'equal)) (refs (make-hash-table :test #'equal)))
        (dolist (r (claude-living--records))
          (puthash (alist-get 'uuid r) (append (gethash (alist-get 'uuid r) table) (list r)) table)
          (when-let* ((ref (alist-get 'ref r))) (puthash ref t refs)))
        (setq claude-living--cache (cons mtime (cons table refs)))))
    (cdr claude-living--cache)))

(defun claude-living-revisions (uuid)
  "The records revising UUID, oldest first."
  (gethash uuid (car (claude-living--table))))

(defun claude-living-record (uuid old new by &optional ref)
  "Append a revision of UUID from OLD to NEW by BY (cal or tally).
REF names the message that carried it."
  (make-directory (file-name-directory claude-living-file) t)
  (let ((line (json-serialize `((uuid . ,uuid) (old . ,old) (new . ,new)
                                (ts . ,(float-time)) (by . ,by) (ref . ,(or ref :null)))))
        (tmp (make-temp-file "revisions")))
    (when (file-exists-p claude-living-file) (copy-file claude-living-file tmp t))
    (with-temp-buffer (insert line "\n") (write-region (point-min) (point-max) tmp t 'silent))
    (rename-file tmp claude-living-file t)
    (setq claude-living--cache nil)))

;;;; The overlay on the model

(defun claude-living-id (key)
  "The id of the node KEY in the store and in messages to the manager.
A prompt or the first text of a message is its uuid; a later text is UUID/INDEX."
  (pcase key
    (`(prompt ,uuid) uuid)
    (`(text ,uuid 0) uuid)
    (`(text ,uuid ,i) (format "%s/%d" uuid i))))

(defun claude-living--overlay (node)
  "Put the latest revision into the data of NODE; non-nil if it changed."
  (when (memq (claude-transcript-node-kind node) '(prompt text))
    (when-let* ((uuid (claude-living-id (claude-transcript-node-key node)))
                (records (claude-living-revisions uuid)))
      (let ((d (claude-transcript-node-data node)))
        (unless (eql (plist-get d :revised) (length records))
          (unless (plist-get d :original)
            (setq d (plist-put d :original (plist-get d :text))))
          (setq d (plist-put d :text (alist-get 'new (car (last records)))))
          (setq d (plist-put d :history records))
          (setq d (plist-put d :revised (length records)))
          (setf (claude-transcript-node-data node) d)
          (setf (claude-transcript-node-signature node) (claude-transcript-model--sign node))
          t)))))

(defun claude-living--add (node)
  "Filter the return of `claude-transcript-model--add': overlay a new NODE."
  (claude-living--overlay node)
  node)

(defun claude-living--sign-around (orig node)
  "Call ORIG on NODE and add its revision count to the signature."
  (let ((sig (funcall orig node)))
    (if-let* ((n (plist-get (claude-transcript-node-data node) :revised)))
        (append sig (list (list 'revised n)))
      sig)))

(defun claude-living-refresh (model)
  "Apply the store to every node of MODEL and mark the changed ones dirty."
  (dolist (node (claude-transcript-model-nodes model))
    (when (claude-living--overlay node)
      (cl-pushnew (claude-transcript-node-key node) (claude-transcript-model-dirty model)
                  :test #'equal))))

;;;; The manager's format: a line "revise <id>: <new text>" in an assistant message

(defconst claude-living--revise-re
  (concat "^revise \\([0-9a-f]\\{8\\}-[0-9a-f]\\{4\\}-[0-9a-f]\\{4\\}-[0-9a-f]\\{4\\}"
          "-[0-9a-f]\\{12\\}\\(?:/[0-9]+\\)?\\): \\(\\(?:.\\|\n\\)*\\)\\'")
  "A revise line: the id (a uuid or UUID/INDEX), then the new text to the end.")

(defun claude-living-node-by-id (model id)
  "The prompt or text node of MODEL with the id ID, or nil.
See `claude-living-id'."
  (pcase (split-string id "/")
    (`(,uuid) (or (claude-transcript-model-node model (list 'prompt uuid))
                  (claude-transcript-model-node model (list 'text uuid 0))))
    (`(,uuid ,i) (claude-transcript-model-node model (list 'text uuid (string-to-number i))))))

(defvar claude-living--to-play nil
  "(KEY OLD NEW) of the manager's revisions recorded since the view last drew, newest first.")

(defun claude-living--scan (model entry)
  "After `claude-transcript-model--entry': apply a revise line in ENTRY."
  (when (eq (claude-transcript--kind-of entry) 'assistant)
    (let* ((text (or (claude-transcript--text-of (claude-transcript--content-of entry)) ""))
           (ref (alist-get 'uuid entry)))
      (when (and ref (string-match claude-living--revise-re text)
                 (not (gethash ref (cdr (claude-living--table)))))
        (let* ((id (match-string 1 text)) (new (string-trim (match-string 2 text)))
               (node (claude-living-node-by-id model id)))
          (when node
            (let ((old (plist-get (claude-transcript-node-data node) :text)))
              (claude-living-record id old new "tally" ref)
              (push (list (claude-transcript-node-key node) old new) claude-living--to-play))
            (claude-living-refresh model)))))))

;;;; Playing a revision: the manager's cursor edits the entry word by word

(defun claude-living-diff (old new)
  "The word diff of OLD to NEW: a list of (OP . WORD), OP being eq, del or ins."
  (let* ((a (vconcat (split-string old "[ \t\n]+" t))) (b (vconcat (split-string new "[ \t\n]+" t)))
         (n (length a)) (m (length b))
         (tab (make-vector (1+ n) nil)) out (i 0) (j 0))
    (dotimes (k (1+ n)) (aset tab k (make-vector (1+ m) 0)))
    (cl-loop for x from (1- n) downto 0 do
             (cl-loop for y from (1- m) downto 0 do
                      (aset (aref tab x) y
                            (if (equal (aref a x) (aref b y))
                                (1+ (aref (aref tab (1+ x)) (1+ y)))
                              (max (aref (aref tab (1+ x)) y) (aref (aref tab x) (1+ y)))))))
    (while (or (< i n) (< j m))
      (cond ((and (< i n) (< j m) (equal (aref a i) (aref b j)))
             (push (cons 'eq (aref a i)) out) (cl-incf i) (cl-incf j))
            ((and (< i n) (or (= j m) (>= (aref (aref tab (1+ i)) j) (aref (aref tab i) (1+ j)))))
             (push (cons 'del (aref a i)) out) (cl-incf i))
            (t (push (cons 'ins (aref b j)) out) (cl-incf j))))
    (nreverse out)))

(defun claude-living-play-frames (old new)
  "The texts the manager's cursor passes through from OLD to NEW, one a word step.
Each is (WORDS . CURSOR): the words so far and the index the cursor
stands before.
A run of changes deletes its old words first, then inserts the new ones."
  (let ((words (split-string old "[ \t\n]+" t)) (pos 0) frames ops)
    ;; deletions of a run before its insertions
    (dolist (op (claude-living-diff old new))
      (if (and (eq (car op) 'del) ops (eq (caar ops) 'ins))
          (let ((ins (seq-take-while (lambda (o) (eq (car o) 'ins)) ops)))
            (setq ops (append ins (list op) (nthcdr (length ins) ops))))
        (push op ops)))
    (dolist (op (nreverse ops))
      (pcase (car op)
        ('eq (cl-incf pos))
        ('del (setq words (append (seq-take words pos) (nthcdr (1+ pos) words)))
              (push (cons words pos) frames))
        ('ins (setq words (append (seq-take words pos) (list (cdr op)) (nthcdr pos words)))
              (cl-incf pos)
              (push (cons words pos) frames))))
    (nreverse frames)))

(defun claude-living--frame-string (frame)
  "FRAME as text with the manager's cursor in it."
  (pcase-let ((`(,words . ,pos) frame))
    (concat (string-join (seq-take words pos) " ")
            (propertize (if (< pos (length words)) " " "▏") 'face 'claude-living-cursor)
            (string-join (nthcdr pos words) " "))))

(defun claude-living--body-region (key)
  "(BEG . END) of the text of the drawn node KEY, its name row left out."
  (when-let* ((region (neomoon-view-region key)))
    (let ((beg (car region)) (end (cdr region)))
      (when (cdr (get-text-property beg 'claude-transcript-author))
        (setq beg (save-excursion (goto-char beg) (min end (1+ (line-end-position))))))
      (when (> end beg) (cons beg (max beg (1- end)))))))

(defcustom claude-living-afterimage-seconds 4.0
  "Seconds the inserted words of a revision glow before they fade back to normal."
  :type 'number :group 'claude)

(defcustom claude-living-ghost-seconds 1.2
  "Seconds the deleted words of a revision stay as a struck ghost."
  :type 'number :group 'claude)

(defconst claude-living--fade-tick 0.1 "Seconds between two steps of the afterimage fade.")

(defun claude-living--colour (face attribute)
  "The ATTRIBUTE colour of FACE, or nil (no colours in batch).
A remap of FACE in this buffer wins: the speaker's role colour."
  (let ((c (or (seq-some (lambda (spec) (and (consp spec) (keywordp (car spec)) (plist-get spec attribute)))
                         (ensure-list (alist-get face face-remapping-alist)))
               (face-attribute face attribute nil 'default))))
    (and (stringp c) (color-values c) c)))

(defun claude-living--blend (from to amount)
  "FROM AMOUNT of the way towards TO, both colour names.
FROM when either is unknown."
  (if (and from to)
      (apply #'format "#%02X%02X%02X"
             (cl-mapcar (lambda (a b) (round (/ (+ a (* amount (- b a))) 257)))
                        (color-values from) (color-values to)))
    from))

(defun claude-living--afterimage-string (ops glow amount ghost)
  "The text of OPS (a word diff) with inserted words in GLOW, faded AMOUNT (0 to 1)
towards normal, and deleted words as a struck ghost while GHOST."
  (let ((fg (claude-living--colour 'default :foreground))
        (bg (claude-living--colour 'default :background))
        out)
    (dolist (op ops)
      (pcase op
        (`(eq . ,w) (push w out))
        (`(ins . ,w)
         (push (if glow
                   (propertize w 'face (list :foreground (claude-living--blend glow fg amount)
                                             :background (claude-living--blend
                                                          (claude-living--blend glow bg 0.75) bg amount)))
                 w)
               out))
        (`(del . ,w)
         (when ghost
           (push (propertize w 'face (list :strike-through t :inherit 'shadow
                                           :foreground (claude-living--blend
                                                        (claude-living--colour 'shadow :foreground) bg amount)))
                 out)))))
    (string-join (nreverse out) " ")))

(defun claude-living-afterimage (key old new face &optional ov)
  "Let the edit of the drawn node KEY from OLD to NEW glow, then fade.
The glow is the colour of FACE.
OV is an overlay already over the node's text, else one is made.  The overlay
shows plain words and goes after `claude-living-afterimage-seconds'."
  (let ((region (and (not ov) (claude-living--body-region key))))
    (when (or ov region)
      (let* ((ov (or ov (make-overlay (car region) (cdr region) nil t nil)))
             (ops (claude-living-diff old new))
             (glow (claude-living--colour face :foreground))
             (start (float-time))
             (buffer (current-buffer)))
        (overlay-put ov 'claude-living-play t)
        (cl-labels ((tick ()
                      (let ((age (- (float-time) start)))
                        (if (or (>= age claude-living-afterimage-seconds) (not (buffer-live-p buffer))
                                (not (overlay-buffer ov)))
                            (delete-overlay ov)
                          (overlay-put ov 'display
                                       (claude-living--afterimage-string
                                        ops glow (/ age claude-living-afterimage-seconds)
                                        (< age claude-living-ghost-seconds)))
                          ;; Bare timers in this file: they step an animation on a fixed beat, a busy skip would stutter it
                          (run-with-timer claude-living--fade-tick nil #'tick)))))
          (tick))))))

(defun claude-living-play (key old new)
  "Show the manager editing the drawn node KEY from OLD to NEW, word by word.
The afterimage follows.
The buffer already holds NEW: an overlay shows the steps over it and goes when
they end, so point and the text under it are never touched."
  (when-let* ((region (claude-living--body-region key))
              (frames (claude-living-play-frames old new)))
    (let* ((ov (make-overlay (car region) (cdr region) nil t nil))
           (step (min claude-living-step-seconds (/ claude-living-play-cap (length frames))))
           (buffer (current-buffer)))
      (overlay-put ov 'claude-living-play t)
      (overlay-put ov 'display (claude-living--frame-string (cons (split-string old "[ \t\n]+" t) 0)))
      (cl-labels ((next (rest)
                    (cond ((not (and (buffer-live-p buffer) (overlay-buffer ov))) (delete-overlay ov))
                          ((null rest)
                           (with-current-buffer buffer
                             (claude-living-afterimage key old new 'claude-transcript-claude-name ov)))
                          (t (overlay-put ov 'display (claude-living--frame-string (car rest)))
                             (run-with-timer step nil #'next (cdr rest))))))
        (run-with-timer step nil #'next frames)))))

(defun claude-living--update-after (buffer)
  "After `claude-transcript-view--update' of BUFFER: play new revisions."
  (when (and claude-living--to-play (buffer-live-p buffer)
             (not (buffer-local-value 'claude-living-draft-mode buffer)))
    (let ((plays (reverse claude-living--to-play)))
      (setq claude-living--to-play nil)
      (with-current-buffer buffer
        (pcase-dolist (`(,key ,old ,new) plays)
          (claude-living-play key old new))))))

(defun claude-living--render-all-after (&rest _)
  "After a full draw: revisions found in the history play no more."
  (unless (bound-and-true-p claude-living-draft-mode)
    (setq claude-living--to-play nil)))

;;;; The view: a mark and the history

(defvar-local claude-living--history nil "Hash of node key to t: its revision history is unfolded.")

(defun claude-living--history-open-p (key)
  "Whether the history of the node KEY is unfolded."
  (and claude-living--history (gethash key claude-living--history)))

(defun claude-living--extra (orig node)
  "Around `claude-transcript-view--extra': the signature knows the history fold."
  (list (funcall orig node) (claude-living--history-open-p (claude-transcript-node-key node))
        (bound-and-true-p claude-living-draft-mode)))

(defun claude-living-toggle-history ()
  "Fold or unfold the revision history of the node at point."
  (interactive)
  (let ((node (claude-transcript-view-node-at)))
    (unless (and node (plist-get (claude-transcript-node-data node) :revised))
      (user-error "Not revised"))
    (unless claude-living--history
      (setq claude-living--history (make-hash-table :test #'equal)))
    (let ((key (claude-transcript-node-key node)))
      (puthash key (not (gethash key claude-living--history)) claude-living--history)
      (claude-transcript-view-redraw key))))

(defun claude-living--print-after (data)
  "After `claude-transcript-view--print' of DATA: the mark, the folded history.
The phone shows only the latest text."
  (when-let* (((not (featurep 'claude-remote)))
              ((not (bound-and-true-p claude-living-draft-mode)))
              (node (plist-get data :node))
              (d (claude-transcript-node-data node))
              (n (plist-get d :revised)))
    (insert (propertize (format "  revised x%d by %s · H history\n" n
                                (alist-get 'by (car (last (plist-get d :history)))))
                        'face 'font-lock-comment-face))
    (when (claude-living--history-open-p (claude-transcript-node-key node))
      (dolist (r (plist-get d :history))
        (insert (propertize (format "  was: %s\n" (string-replace "\n" " " (alist-get 'old r)))
                            'face '(:inherit font-lock-comment-face :strike-through t)))))))

;;;; Sending

(defun claude-living--send (route text)
  "Send TEXT over ROUTE as `claude-compose-send' does."
  (with-temp-buffer
    (setq-local claude-compose--route route)
    (cond ((claude-compose--stream-dir)
           (claude-compose--send-direct text (claude-compose--stream-dir)))
          ((claude-compose--bus-p (claude-compose--route))
           (claude-compose--bus-send (claude-compose--route) text))
          ((claude-compose--manager-p)
           (claude-compose--enqueue (claude-compose--wire text nil)))
          ((claude-compose-route-send (claude-compose--route))
           (claude-compose--send-direct text))
          (t (user-error "That session reads no messages now")))))

;;;; The mode

(define-minor-mode claude-living-mode
  "The transcript as a living document: revisions, and on the desktop draft edits.
Global; `neomoon-living' turns it on."
  :global t :group 'claude
  (let ((on claude-living-mode))
    (if on
        (progn
          (advice-add 'claude-transcript-model--add :filter-return #'claude-living--add)
          (advice-add 'claude-transcript-model--sign :around #'claude-living--sign-around)
          (advice-add 'claude-transcript-model--entry :after #'claude-living--scan)
          (advice-add 'claude-transcript-view--print :after #'claude-living--print-after)
          (advice-add 'claude-transcript-view--extra :around #'claude-living--extra)
          (advice-add 'claude-transcript-view--update :after #'claude-living--update-after)
          (advice-add 'claude-transcript-view--render-all :after #'claude-living--render-all-after))
      (advice-remove 'claude-transcript-model--add #'claude-living--add)
      (advice-remove 'claude-transcript-model--sign #'claude-living--sign-around)
      (advice-remove 'claude-transcript-model--entry #'claude-living--scan)
      (advice-remove 'claude-transcript-view--print #'claude-living--print-after)
      (advice-remove 'claude-transcript-view--extra #'claude-living--extra)
      (advice-remove 'claude-transcript-view--update #'claude-living--update-after)
      (advice-remove 'claude-transcript-view--render-all #'claude-living--render-all-after))
    (let ((cmd (and on #'claude-living-toggle-history)))
      (define-key claude-transcript-mode-map "H" cmd)
      (when (fboundp 'evil-define-key*)
        (evil-define-key* 'neomoon-interface claude-transcript-mode-map "H" cmd)))
    (unless (featurep 'claude-remote)
      (require 'claude-living-draft)
      (claude-living-draft-install on))))

(provide 'claude-living)
;;; claude-living.el ends here
