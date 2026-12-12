;;; neomoon-iface.el --- Evil interface navigation by entry -*- lexical-binding: t -*-

;; The evil state `neomoon-interface' moves over whole entries (a message, a
;; tool block) instead of characters, and is the transcript's initial state.
;; M-j and M-k step entries (j and k stay evil line motions), ]] and [[
;; The user's turns, ]e ]l ]c errors, links and code blocks; TAB cycles the links, buttons and code blocks of the current
;; entry.  i, a, v, V and C-v leave for evil's normal or visual state on the
;; same text (the transcript is read-only, so i and a give normal, not
;; insert); ESC in normal state comes back, snapped to the entry at point.
;;
;; A view takes part by setting `neomoon-iface-entries-function' to a function
;; returning its entries as (START END SECTION KIND) in buffer order, so
;; another view (focus) can reuse every motion here.
;; Every key lives on the state's own map or as its auxiliary map of
;; `claude-transcript-mode-map'; nothing global changes.

;;; Code:

(require 'neomoon-apps)
(require 'seq)
(require 'subr-x)

(defvar evil-neomoon-interface-state-map)
(defvar evil-normal-state-map)
(defvar neomoon-iface-setup-hook nil
  "Run once the interface state and its keys are defined, and again on a reload.
Apps give their views their keys and initial state here.")
(declare-function evil-define-key* "evil-core")
(declare-function evil-set-initial-state "evil-core")
(declare-function evil-normal-state "evil-states")
(declare-function evil-neomoon-interface-state "neomoon-iface")
(declare-function evil-neomoon-interface-state-p "neomoon-iface")
(declare-function evil-visual-char "evil-commands")
(declare-function evil-visual-line "evil-commands")
(declare-function evil-visual-block "evil-commands")
(declare-function evil-scroll-down "evil-commands")
(declare-function evil-scroll-up "evil-commands")
(declare-function claude-transcript-copy "claude-transcript")
(declare-function claude-transcript-copy-block "claude-transcript")
(declare-function claude-transcript-goto-end "claude-transcript")
(declare-function claude-transcript-visit "claude-transcript")
(declare-function claude-transcript--source-only "claude-transcript")
(declare-function claude-compose "claude-compose")
(defvar claude-transcript-mode-map)
(declare-function claude-transcript-view-source "claude-transcript-source")
(declare-function claude-agent-view-quit-or-quote "claude-agent-view")

(defvar-local neomoon-iface-entries-function nil
  "Function returning this buffer's entries, a list of (START END SECTION KIND)
in buffer order; KIND is `turn' for a turn of the user's, else the section type.")

(defvar-local neomoon-iface--query nil
  "The last string `neomoon-iface-search' looked for.")

;;;; Entries

(defun neomoon-iface--entries ()
  "This buffer's entries, or nil."
  (and neomoon-iface-entries-function (funcall neomoon-iface-entries-function)))

;; An entry's third element is a model node (nil in the focus view).
(declare-function claude-transcript-node-kind "claude-transcript-model")
(declare-function claude-transcript-node-key "claude-transcript-model")
(declare-function claude-transcript-node-data "claude-transcript-model")
(declare-function claude-transcript-view--section "claude-transcript-view")
(declare-function claude-transcript-view-node-start "claude-transcript-view")
(declare-function claude-transcript-view-node-parent "claude-transcript-view")
(declare-function claude-transcript-view-node-foldable-p "claude-transcript-view")
(declare-function claude-transcript-view-node-toggle "claude-transcript-view")
(declare-function claude-transcript-view-node-text "claude-transcript-view")
(declare-function claude-transcript-view-fold "claude-transcript-view")
(declare-function claude-transcript-view--open-p "claude-transcript-view")
(declare-function claude-transcript-view-fold-all "claude-transcript-view")
(declare-function neomoon-view-region "neomoon-view")
(defvar neomoon-view--last)

(defun neomoon-iface--tool-p (thing)
  "Whether THING, a node, is a tool call."
  (and thing (eq (claude-transcript-node-kind thing) 'tool)))

(defun neomoon-iface--hidden-p (thing)
  "Whether the fold THING is closed."
  (not (claude-transcript-view--open-p thing)))

(defun neomoon-iface--set-fold (thing hide)
  "Close THING when HIDE, else open it."
  (claude-transcript-view-fold (claude-transcript-node-key thing) (not hide)))

(defun neomoon-iface--parent-start (thing)
  "The start of the turn THING is in, or nil."
  (and-let* ((parent (claude-transcript-view-node-parent thing)))
    (claude-transcript-view-node-start parent)))

(defun neomoon-iface--node-entries ()
  "The entries of a node buffer: one per drawn model node, a prompt being a `turn'."
  (let (out)
    (dolist (entry (cdr neomoon-view--last))
      (when-let* ((node (plist-get (nth 2 entry) :node))
                  (start (claude-transcript-view-node-start node)))
        (push (list start (cdr (neomoon-view-region (car entry))) node
                    (if (eq (claude-transcript-node-kind node) 'prompt) 'turn
                      (intern (concat "claude-transcript-" (car (claude-transcript-view--section node))))))
              out)))
    (nreverse out)))

(defun neomoon-iface-transcript-entries ()
  "The transcript's entries: each turn's prompt, then each node in a turn;
nodes outside a turn are entries of their own."
  (neomoon-iface--node-entries))

(defun neomoon-iface--index (entries &optional pos)
  "Index in ENTRIES of the entry holding POS (default point): the last one that
starts at or before it, else 0."
  (let ((pos (or pos (point))) (index 0) (i 0))
    (dolist (entry entries)
      (when (<= (car entry) pos) (setq index i))
      (setq i (1+ i)))
    index))

(defun neomoon-iface-current ()
  "The entry at point as (START END SECTION KIND), or nil."
  (when-let* ((entries (neomoon-iface--entries)))
    (nth (neomoon-iface--index entries) entries)))

(defun neomoon-iface--scroll-into-view (start end)
  "Scroll the selected window so START to END shows, START first when it does
not fit; smoothly when `pixel-scroll-precision-interpolate' is there."
  (let* ((window (selected-window))
         (top (window-start window))
         (want (cond ((not (pos-visible-in-window-p start window))
                      (save-excursion (goto-char start) (line-beginning-position)))
                     ((pos-visible-in-window-p (max start (1- end)) window) nil)
                     (t (min start
                             (save-excursion
                               (goto-char (max start (1- end)))
                               (vertical-motion (- 1 (window-body-height window)) window)
                               (point)))))))
    (when (and want (/= want top))
      (if (and (display-graphic-p) (fboundp 'pixel-scroll-precision-interpolate)
               (bound-and-true-p neomoon-smooth-scroll)
               (< (abs (- want top)) 20000))
          (let ((pixels (cdr (window-text-pixel-size window (min want top) (max want top)))))
            (pixel-scroll-precision-interpolate (if (> want top) (- pixels) pixels) window)
            (goto-char start))
        (set-window-start window want)))))

(defun neomoon-iface-goto (entry)
  "Put point on ENTRY and bring it into view."
  (goto-char (car entry))
  (when (eq (window-buffer) (current-buffer))
    (neomoon-iface--scroll-into-view (car entry) (cadr entry))))

(defvar-local neomoon-iface--before nil
  "Point before the current command, so a snap follows the way point moved.")

(defun neomoon-iface--snap ()
  "Keep point inside an entry: from a gap, go on the way point moved (the end of
the entry above when it moved up, else the next entry); past the last, stay.
A mouse press leaves point where it landed: by the way point moved, clicks at one
place in a gap alternated between the lines around it (evil's click also leaves
the state and enters it again, which snaps too)."
  (when-let* (((not (mouse-event-p last-command-event)))
              (entries (neomoon-iface--entries))
              (entry (nth (neomoon-iface--index entries) entries)))
    (unless (and (>= (point) (car entry)) (< (point) (max (1+ (car entry)) (cadr entry))))
      ;; Past the last entry (the tail, a stream, a drag) point stays: pulling it
      ;; back to the last entry's start made every other place unreachable.
      ;; Moving up into the gap above an entry must not push point back down.
      (if (and neomoon-iface--before (< (point) neomoon-iface--before)
               (>= (point) (car entry)))
          (goto-char (max (car entry) (1- (cadr entry))))
        (when-let* ((next (seq-find (lambda (e) (> (car e) (point))) entries)))
          (goto-char (car next)))))))

(defun neomoon-iface--pre-command ()
  "Remember point before each command."
  (setq neomoon-iface--before (point)))

(defun neomoon-iface--post-command ()
  "After each command in the interface state, snap point."
  (when (and (fboundp 'evil-neomoon-interface-state-p) (evil-neomoon-interface-state-p))
    (neomoon-iface--snap)))

;;;; Motions

(defun neomoon-iface--step (count pred)
  "Go COUNT entries on (back when negative) among those PRED accepts."
  (let* ((entries (neomoon-iface--entries))
         (here (point))
         (start (car (nth (neomoon-iface--index entries) entries)))
         (ahead (if (> count 0)
                    (seq-filter (lambda (e) (and (> (car e) here) (funcall pred e))) entries)
                  (reverse (seq-filter (lambda (e) (and (< (car e) start)
                                                        (funcall pred e)))
                                       entries))))
         (target (or (nth (1- (abs count)) ahead) (car (last ahead)))))
    (if target (neomoon-iface-goto target) (user-error "No more entries"))))

(defun neomoon-iface-next (&optional count)
  "Go to the next entry, COUNT times."
  (interactive "p")
  (neomoon-iface--step (or count 1) #'always))

(defun neomoon-iface-previous (&optional count)
  "Go to the previous entry, COUNT times."
  (interactive "p")
  (neomoon-iface--step (- (or count 1)) #'always))

(defun neomoon-iface--turn-p (entry)
  "Whether ENTRY is a turn of the user's."
  (eq (nth 3 entry) 'turn))

(defun neomoon-iface-next-turn (&optional count)
  "Go to the user's next turn, COUNT times."
  (interactive "p")
  (neomoon-iface--step (or count 1) #'neomoon-iface--turn-p))

(defun neomoon-iface-previous-turn (&optional count)
  "Go to the user's previous turn, COUNT times."
  (interactive "p")
  (neomoon-iface--step (- (or count 1)) #'neomoon-iface--turn-p))

(defun neomoon-iface--prompt-p (entry)
  "Whether ENTRY is a message the user wrote: a turn that is no local command."
  (and (neomoon-iface--turn-p entry)
       (not (plist-get (claude-transcript-node-data (nth 2 entry)) :command))))

(defun neomoon-iface-next-prompt (&optional count)
  "Go to the user's next own message, COUNT times."
  (interactive "p")
  (neomoon-iface--step (or count 1) #'neomoon-iface--prompt-p))

(defun neomoon-iface-previous-prompt (&optional count)
  "Go to the user's previous own message, COUNT times."
  (interactive "p")
  (neomoon-iface--step (- (or count 1)) #'neomoon-iface--prompt-p))

(defun neomoon-iface--face-at-p (pos faces)
  "Whether the face at POS is one of FACES or a list holding one."
  (let ((face (get-text-property pos 'face)))
    (if (listp face) (seq-some (lambda (f) (memq f faces)) face) (memq face faces))))

(defun neomoon-iface--error-p (entry)
  "Whether ENTRY failed: a tool call with an error result, or error text."
  (let ((section (nth 2 entry)))
    (or (and (neomoon-iface--tool-p section)
             (alist-get 'is_error (plist-get (claude-transcript-node-data section) :result)))
        (neomoon-iface--starts (car entry) (cadr entry) #'neomoon-iface--error-at-p))))

(defun neomoon-iface--error-at-p (pos)
  "Whether POS shows error text."
  (neomoon-iface--face-at-p pos '(error claude-transcript-error)))

(defun neomoon-iface-next-error (&optional count)
  "Go to the next entry with an error, COUNT times."
  (interactive "p")
  (neomoon-iface--step (or count 1) #'neomoon-iface--error-p))

(defun neomoon-iface-previous-error (&optional count)
  "Go to the previous entry with an error, COUNT times."
  (interactive "p")
  (neomoon-iface--step (- (or count 1)) #'neomoon-iface--error-p))

;;;; Items: links, buttons and code blocks

(defun neomoon-iface--link-at-p (pos)
  "Whether POS is on a web link."
  (and (<= (point-min) pos (point-max)) (get-text-property pos 'claude-transcript-url)))

(defun neomoon-iface--code-at-p (pos)
  "Whether POS is in a code block."
  (neomoon-iface--face-at-p pos '(claude-transcript-code)))

(defun neomoon-iface--item-at-p (pos)
  "Whether POS is on something to act on: a link, button, widget or code block."
  (or (get-char-property pos 'keymap) (get-char-property pos 'button)
      (neomoon-iface--code-at-p pos)))

(defun neomoon-iface--starts (start end pred)
  "Positions from START to END where PRED turns true after a position where it
was false (or at START)."
  (let ((pos start) (was nil) out)
    (while (< pos end)
      (let ((on (and (funcall pred pos) t)))
        (when (and on (not was)) (push pos out))
        (setq was on
              pos (min end (next-char-property-change pos end)))))
    (nreverse out)))

(defun neomoon-iface--jump (pred count)
  "Go to the COUNTth start of PRED after point (before it when negative)."
  (let* ((starts (neomoon-iface--starts (point-min) (point-max) pred))
         (here (point))
         (ahead (if (> count 0)
                    (seq-filter (lambda (p) (> p here)) starts)
                  (reverse (seq-filter (lambda (p) (< p here)) starts))))
         (target (nth (1- (abs count)) ahead)))
    (unless target (user-error "None further"))
    (goto-char target)
    (neomoon-iface--scroll-into-view target (1+ target))))

(defun neomoon-iface-next-link (&optional count)
  "Go to the next web link, COUNT times."
  (interactive "p")
  (neomoon-iface--jump #'neomoon-iface--link-at-p (or count 1)))

(defun neomoon-iface-previous-link (&optional count)
  "Go to the previous web link, COUNT times."
  (interactive "p")
  (neomoon-iface--jump #'neomoon-iface--link-at-p (- (or count 1))))

(defun neomoon-iface-next-code (&optional count)
  "Go to the next code block, COUNT times."
  (interactive "p")
  (neomoon-iface--jump #'neomoon-iface--code-at-p (or count 1)))

(defun neomoon-iface-previous-code (&optional count)
  "Go to the previous code block, COUNT times."
  (interactive "p")
  (neomoon-iface--jump #'neomoon-iface--code-at-p (- (or count 1))))

(defun neomoon-iface--cycle (direction)
  "Go to the item DIRECTION (1 or -1) away inside the current entry, wrapping."
  (let* ((entry (or (neomoon-iface-current) (user-error "No entry here")))
         (items (neomoon-iface--starts (car entry) (cadr entry) #'neomoon-iface--item-at-p))
         (here (point)))
    (unless items (user-error "Nothing to act on in this entry"))
    (goto-char (if (> direction 0)
                   (or (seq-find (lambda (p) (> p here)) items) (car items))
                 (or (seq-find (lambda (p) (< p here)) (reverse items)) (car (last items)))))))

(defun neomoon-iface-next-item ()
  "Go to the next link, button or code block of the current entry, wrapping."
  (interactive)
  (neomoon-iface--cycle 1))

(defun neomoon-iface-previous-item ()
  "Go to the previous link, button or code block of the current entry, wrapping."
  (interactive)
  (neomoon-iface--cycle -1))

;;;; Acting on the entry

(defun neomoon-iface--foldable-p (section)
  "Whether SECTION, a node, folds on its own (not a turn, which holds the others)."
  (and section (claude-transcript-view-node-foldable-p section)))

(defun neomoon-iface-toggle-fold ()
  "Fold or unfold what is at point: a code block, else the entry; else say so."
  (interactive)
  (cond
   ((neomoon-apps-first 'fold-at-point))
   ((let ((section (nth 2 (neomoon-iface-current))))
      (and (neomoon-iface--foldable-p section) (progn (neomoon-iface-toggle) t))))
   (t (message "Nothing to fold here"))))

(defun neomoon-iface-enter ()
  "Act on the entry: the item at point, else expand it, else visit its tool
call, else go to its first item."
  (interactive)
  (let* ((entry (or (neomoon-iface-current) (user-error "No entry here")))
         (section (nth 2 entry)))
    (cond
     ((neomoon-iface--item-at-p (point))
      (if (get-char-property (point) 'button) (push-button) (claude-transcript-visit section)))
     ((and (neomoon-iface--foldable-p section) (neomoon-iface--hidden-p section))
      (neomoon-iface--set-fold section nil))
     ((neomoon-iface--tool-p section) (claude-transcript-visit section))
     (t (neomoon-iface-next-item)))))

(defun neomoon-iface-leave ()
  "Collapse the entry when it is open, else go to its start, else up to its turn."
  (interactive)
  (let* ((entry (or (neomoon-iface-current) (user-error "No entry here")))
         (section (nth 2 entry)))
    (cond
     ((and (neomoon-iface--foldable-p section) (not (neomoon-iface--hidden-p section)))
      (neomoon-iface--set-fold section t)
      (neomoon-iface-goto entry))
     ((/= (point) (car entry)) (neomoon-iface-goto entry))
     ((when-let* ((start (and section (neomoon-iface--parent-start section))))
        (neomoon-iface-goto (nth (neomoon-iface--index (neomoon-iface--entries) start)
                               (neomoon-iface--entries)))
        t))
     (t (user-error "At the top")))))

(defun neomoon-iface-toggle ()
  "Fold or unfold the entry."
  (interactive)
  (let ((section (nth 2 (or (neomoon-iface-current) (user-error "No entry here")))))
    (when (neomoon-iface--foldable-p section)
      (claude-transcript-view-node-toggle section))
    (neomoon-iface--snap)))

(defun neomoon-iface--fold-all (hide)
  "Hide every foldable entry when HIDE, else show them."
  (claude-transcript-view-fold-all (not hide))
  (neomoon-iface--snap))

(defun neomoon-iface-fold-all ()
  "Fold every entry that folds."
  (interactive)
  (neomoon-iface--fold-all t))

(defun neomoon-iface-unfold-all ()
  "Unfold every entry that folds."
  (interactive)
  (neomoon-iface--fold-all nil))

(defun neomoon-iface--text (entry)
  "The text of ENTRY: a turn's prompt alone, else its node with its body."
  (if (eq (nth 3 entry) 'turn)
      (string-trim (claude-transcript--source-only (car entry) (cadr entry)))
    (string-trim (claude-transcript-view-node-text (nth 2 entry)))))

(defun neomoon-iface-copy ()
  "Copy the code block at point, else the entry."
  (interactive)
  (let ((entry (or (neomoon-iface-current) (user-error "No entry here"))))
    (cond ((neomoon-iface--code-at-p (point)) (claude-transcript-copy-block))
          ((eq (nth 3 entry) 'turn)
           (kill-new (neomoon-iface--text entry))
           (message "Copied the prompt"))
          (t (claude-transcript-copy (nth 2 entry))))))

(defun neomoon-iface-quote ()
  "Quote the entry into the compose box, as Markdown."
  (interactive)
  (let* ((entry (or (neomoon-iface-current) (user-error "No entry here")))
         (quoted (concat (mapconcat (lambda (line) (string-trim-right (concat "> " line)))
                                    (split-string (neomoon-iface--text entry) "\n")
                                    "\n")
                         "\n\n"))
         (window (claude-compose)))
    (with-current-buffer (window-buffer (if (windowp window) window (selected-window)))
      (goto-char (point-max))
      (unless (bolp) (insert "\n"))
      (insert quoted))))

(defun neomoon-iface-open ()
  "Open the web link at point, else the entry's first, on the host."
  (interactive)
  (let* ((entry (or (neomoon-iface-current) (user-error "No entry here")))
         (pos (if (neomoon-iface--link-at-p (point)) (point)
                (car (neomoon-iface--starts (car entry) (cadr entry) #'neomoon-iface--link-at-p))))
         (url (and pos (get-text-property pos 'claude-transcript-url))))
    (if url (browse-url url) (user-error "No link in this entry"))))

(defun neomoon-iface-first ()
  "Go to the first entry."
  (interactive)
  (if-let* ((entry (car (neomoon-iface--entries))))
      (neomoon-iface-goto entry)
    (goto-char (point-min))))

(defun neomoon-iface-last ()
  "Go to the end of the transcript and follow new output again."
  (interactive)
  (if (fboundp 'claude-transcript-goto-end)
      (claude-transcript-goto-end)
    (goto-char (point-max))))

(defun neomoon-iface-search (query)
  "Go to the next entry whose text holds QUERY; n and N repeat it."
  (interactive (list (read-string "Search entries: " nil nil neomoon-iface--query)))
  (setq neomoon-iface--query query)
  (neomoon-iface--search 1))

(defun neomoon-iface--search (direction)
  "Go to the next match of the last query in DIRECTION, in a later entry."
  (unless neomoon-iface--query (user-error "No search yet"))
  (let* ((entry (neomoon-iface-current))
         (case-fold-search t)
         (found (save-excursion
                  (if (> direction 0)
                      (progn (goto-char (if entry (cadr entry) (point)))
                             (search-forward neomoon-iface--query nil t))
                    (goto-char (if entry (car entry) (point)))
                    (search-backward neomoon-iface--query nil t)))))
    (unless found (user-error "No more \"%s\"" neomoon-iface--query))
    (goto-char (if (> direction 0) (match-beginning 0) found))
    (neomoon-iface--scroll-into-view (point) (1+ (point)))))

(defun neomoon-iface-search-next ()
  "Repeat the last entry search forward."
  (interactive)
  (neomoon-iface--search 1))

(defun neomoon-iface-search-previous ()
  "Repeat the last entry search backward."
  (interactive)
  (neomoon-iface--search -1))

(defun neomoon-iface-half-down ()
  "Scroll half a page down, onto an entry."
  (interactive)
  (evil-scroll-down 0)
  (neomoon-iface--snap))

(defun neomoon-iface-half-up ()
  "Scroll half a page up, onto an entry."
  (interactive)
  (evil-scroll-up 0)
  (neomoon-iface--snap))

;;;; Leaving and coming back

(defun neomoon-iface-to-normal ()
  "Leave for evil's normal state on the same text.  The transcript is read-only,
so i and a land here rather than in insert state."
  (interactive)
  (evil-normal-state))

(defun neomoon-iface-to-visual ()
  "Leave for evil's visual state, by character."
  (interactive)
  (evil-normal-state)
  (evil-visual-char))

(defun neomoon-iface-to-visual-line ()
  "Leave for evil's visual state, by line."
  (interactive)
  (evil-normal-state)
  (evil-visual-line))

(defun neomoon-iface-to-visual-block ()
  "Leave for evil's visual state, by block."
  (interactive)
  (evil-normal-state)
  (evil-visual-block))

(defun neomoon-iface-return ()
  "Come back to the interface state, point on the start of the entry holding it
(left alone when that start is off screen)."
  (interactive)
  (evil-neomoon-interface-state)
  (when-let* ((entry (neomoon-iface-current)))
    (when (or (not (eq (window-buffer) (current-buffer)))
              (pos-visible-in-window-p (car entry)))
      (goto-char (car entry))))
  (neomoon-iface--snap))

(defun neomoon-iface--state-entry ()
  "Snap point to entries in this buffer."
  (when neomoon-iface-entries-function
    (add-hook 'pre-command-hook #'neomoon-iface--pre-command nil t)
    (add-hook 'post-command-hook #'neomoon-iface--post-command nil t)
    (neomoon-iface--snap)))

(defconst neomoon-iface-keys
  '(("M-j" . neomoon-iface-next) ("M-k" . neomoon-iface-previous)
    ("gb" . neomoon-ask) ("gt" . neomoon-switch-role) ("gT" . neomoon-switch-role-previous) ("gg" . neomoon-iface-first) ("G" . neomoon-iface-last)
    ("]]" . neomoon-iface-next-turn) ("[[" . neomoon-iface-previous-turn)
    ("]e" . neomoon-iface-next-error) ("[e" . neomoon-iface-previous-error)
    ("]l" . neomoon-iface-next-link) ("[l" . neomoon-iface-previous-link)
    ("]c" . neomoon-iface-next-code) ("[c" . neomoon-iface-previous-code)
    ("RET" . neomoon-iface-enter) ("<escape>" . neomoon-iface-leave)
    ("za" . neomoon-iface-toggle) ("zM" . neomoon-iface-fold-all) ("zR" . neomoon-iface-unfold-all)
    ("TAB" . neomoon-iface-toggle-fold) ("]i" . neomoon-iface-next-item) ("[i" . neomoon-iface-previous-item)
    ("<backtab>" . neomoon-iface-previous-item)
    ("y" . neomoon-iface-copy) ("q" . neomoon-iface-quote) ("o" . neomoon-iface-open)
    ("/" . neomoon-iface-search) ("n" . neomoon-iface-search-next)
    ("N" . neomoon-iface-search-previous)
    ("C-d" . neomoon-iface-half-down) ("C-u" . neomoon-iface-half-up)
    ("i" . neomoon-iface-to-normal) ("a" . neomoon-iface-to-normal)
    ("v" . neomoon-iface-to-visual) ("V" . neomoon-iface-to-visual-line)
    ("C-v" . neomoon-iface-to-visual-block))
  "The keys of the interface state and their commands; j and k are not here.")

(defun neomoon-iface--setup ()
  "Define the state and its keys; evil is loaded."
  ;; `eval': the macro needs evil, which a Neomoon without it never loads
  (eval '(evil-define-state neomoon-interface
           "Interface state: move over whole entries, act on them; i, a, v leave."
           :tag " <I> "
           :cursor box
           :enable (motion)
           :entry-hook (neomoon-iface--state-entry)
)
        t)
  ;; Empty the map first, so a reload drops keys no longer in the list
  (let ((parent (keymap-parent evil-neomoon-interface-state-map)))
    (setcdr evil-neomoon-interface-state-map nil)
    (set-keymap-parent evil-neomoon-interface-state-map parent))
  (dolist (key neomoon-iface-keys)
    (define-key evil-neomoon-interface-state-map (kbd (car key)) (cdr key)))
  (with-eval-after-load 'claude-transcript
    (evil-define-key* 'normal claude-transcript-mode-map [escape] #'neomoon-iface-return)
    (apply #'evil-define-key* 'neomoon-interface claude-transcript-mode-map
           (kbd "gS") #'claude-transcript-view-source
           (kbd "q") #'claude-agent-view-quit-or-quote
           (mapcan (lambda (key) (list (kbd (car key)) (cdr key)))
                   (neomoon-apps-data 'transcript-iface-keys)))
    (evil-set-initial-state 'claude-transcript-mode 'neomoon-interface))
  (run-hooks 'neomoon-iface-setup-hook))

(defun neomoon-iface-transcript-setup ()
  "Give this transcript buffer its entries."
  (setq neomoon-iface-entries-function #'neomoon-iface-transcript-entries))

(add-hook 'claude-transcript-mode-hook #'neomoon-iface-transcript-setup)

(with-eval-after-load 'evil (neomoon-iface--setup))

(provide 'neomoon-iface)
;;; neomoon-iface.el ends here
