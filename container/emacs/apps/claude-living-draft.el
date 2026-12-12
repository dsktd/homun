;;; claude-living-draft.el --- Draft edits of the living transcript  -*- lexical-binding: t; -*-

;; Tool 1 of the living-conversation design note (the user to the manager).
;; M-x claude-living-draft-start in a node transcript turns it into a draft (no key and no
;; insert state starts one: a stray `e' froze the transcript for the user): the user's own messages are editable
;; where they stand, drawn as always, and the Markdown pass runs again on an edited message
;; 150 ms after the last change.  Its hidden markers are text, so the buffer text of a
;; message is its source.  Everything else (the manager's entries, tools) is read-only; incoming
;; entries wait.  Leaving insert state keeps the draft.  C-c C-c sends one message of word
;; diffs through the compose send path and records the revisions; C-c C-k discards.
;; Desktop only.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'claude-transcript-model)
(require 'claude-transcript-view)
(require 'neomoon-view)
(require 'neomoon-sched)
(require 'claude-living)

(defvar claude-transcript--file)
(defvar claude-transcript--speaker)
(declare-function evil-define-key* "evil-core")
(declare-function evil-normal-state "evil-states")

(defvar claude-living-send-function nil
  "Function of one string that sends a message to the session of the transcript.
Nil: the compose send path over the route of the buffer's file.")

(defun claude-living--deliver (text)
  "Send TEXT through `claude-living-send-function', else the compose send path."
  (if claude-living-send-function
      (funcall claude-living-send-function text)
    (claude-living--send (claude-compose--route-for-file claude-transcript--file) text)))

;;;; The commit message

(defun claude-living-diff-compact (old new &optional context)
  "OLD to NEW as `{-old-}{+new+}' marks, CONTEXT (default 2) words round them.
Skipped words show as an ellipsis."
  (let* ((context (or context 2)) (ops (claude-living-diff old new)) (len (length ops))
         (keep (make-vector len nil)) out run-del run-ins skipped)
    (dotimes (k len)
      (unless (eq (car (nth k ops)) 'eq)
        (cl-loop for x from (max 0 (- k context)) to (min (1- len) (+ k context))
                 do (aset keep x t))))
    (let ((flush (lambda ()
                   (when (or run-del run-ins)
                     (push (concat (and run-del (format "{-%s-}" (string-join (nreverse run-del) " ")))
                                   (and run-ins (format "{+%s+}" (string-join (nreverse run-ins) " "))))
                           out))
                   (setq run-del nil run-ins nil))))
      (dotimes (k len)
        (pcase (nth k ops)
          (`(del . ,w) (push w run-del))
          (`(ins . ,w) (push w run-ins))
          (`(eq . ,w)
           (funcall flush)
           (if (aref keep k)
               (progn (when skipped (push "…" out) (setq skipped nil)) (push w out))
             (setq skipped t)))))
      (funcall flush)
      (when (and skipped out) (push "…" out)))
    (string-join (nreverse out) " ")))

(defun claude-living-draft-message (edits)
  "The message that commits EDITS, a list of (ID WHO OLD NEW) in document order."
  (concat (format "The user edited the document, %d entr%s:\n" (length edits)
                  (if (= (length edits) 1) "y" "ies"))
          (mapconcat (lambda (e)
                       (pcase-let ((`(,id ,who ,old ,new) e))
                         (format "%s %s: %s\n" who id (claude-living-diff-compact old new))))
                     edits "")
          "Treat this as the current document."))

;;;; The draft

(defvar-local claude-living-draft--originals nil "Hash of node key to the source text at the start.")
(defvar-local claude-living-draft--changed nil "Hash of node key to t for a key whose text differs.")
(defvar-local claude-living-draft--saved nil "(HEADER-LINE READ-ONLY) of the buffer before the draft.")
(defvar-local claude-living-draft--texts nil "Hash of node key to the :text of its node before an edit.")
(defvar-local claude-living-draft--dirty nil "Keys of the messages edited since the last redraw.")
(defvar claude-living-draft--tag nil "Key of the message being drawn, tagged on its Markdown text.")
(defconst claude-living-draft-delay 0.15 "Seconds after the last change before the Markdown pass runs again.")

(defvar claude-living-draft-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "C-c C-c") #'claude-living-draft-commit)
    (define-key map (kbd "C-c C-k") #'claude-living-draft-discard)
    map))

(define-minor-mode claude-living-draft-mode
  "The transcript is a draft: the user's messages are editable where they stand."
  :lighter " Draft" :keymap claude-living-draft-mode-map)

(with-eval-after-load 'evil
  ;; the transcript's own normal-state C-c C-c would win over the minor mode's plain map
  (evil-define-key* '(normal motion insert neomoon-interface) claude-living-draft-mode-map
    (kbd "C-c C-c") #'claude-living-draft-commit
    (kbd "C-c C-k") #'claude-living-draft-discard))

(defun claude-living-draft--editable-node-p (node)
  "Whether NODE is one of the user's own messages, the only editable text.
The manager's entries change only through its `revise' lines."
  (and (eq (claude-transcript-node-kind node) 'prompt)
       (not (plist-get (claude-transcript-node-data node) :command))))

(defun claude-living-draft--who (node)
  "Who wrote NODE: cal, or the name of the speaker."
  (if (eq (claude-transcript-node-kind node) 'prompt) "cal"
    (downcase (or (bound-and-true-p claude-transcript--speaker) "tally"))))

(defun claude-living-draft--mark (text)
  "Filter the Markdown TEXT of the message being drawn: tag it with its key."
  (if (and claude-living-draft--tag (stringp text))
      (propertize text 'claude-living-key claude-living-draft--tag)
    text))

(defun claude-living-draft--protect (beg end)
  "Make BEG to END read-only, except the tagged text of the user's messages.
The text before a message does not pass its protection on, so typing at the
start of a message works; the buffer's first character refuses text before it."
  (let ((inhibit-read-only t) (inhibit-modification-hooks t) (pos beg))
    (save-restriction
    (widen)                             ; the node printer narrows to its own text
    (add-text-properties beg end '(read-only claude-living))
    (when (= beg (point-min)) (put-text-property beg (1+ beg) 'front-sticky '(read-only)))
    (while (< pos end)
      (let ((next (next-single-property-change pos 'claude-living-key nil end)))
        (when (get-text-property pos 'claude-living-key)
          (remove-text-properties pos next '(read-only nil))
          (when (> pos (point-min)) (put-text-property (1- pos) pos 'rear-nonsticky '(read-only))))
        (setq pos next))))))

(defun claude-living-draft--print (orig data)
  "Around `claude-transcript-view--print' of DATA, ORIG.
In a draft the node is drawn as always, its message tagged when editable."
  (let* ((node (plist-get data :node)) (key (and node (claude-transcript-node-key node)))
         (claude-living-draft--tag (and (bound-and-true-p claude-living-draft-mode) key
                                        (gethash key claude-living-draft--originals) key))
         (start (point)))
    (funcall orig data)
    (when (bound-and-true-p claude-living-draft-mode) (claude-living-draft--protect start (point)))))

(defun claude-living-draft--runs (&optional beg end)
  "The (KEY BEG END) of each message text from BEG to END (default all), in order."
  (let ((pos (or beg (point-min))) (end (or end (point-max))) out)
    (while (< pos end)
      (let ((next (or (next-single-property-change pos 'claude-living-key nil end) end))
            (key (get-text-property pos 'claude-living-key)))
        (when key (push (list key pos next) out))
        (setq pos next)))
    (nreverse out)))

(defun claude-living-draft--source (key &optional runs)
  "The source of the message KEY: its tagged text, hidden markers included.
RUNS are its (KEY BEG END), default those of its node."
  (let ((runs (or runs (let ((region (neomoon-view-region key)))
                         (claude-living-draft--runs (car region) (cdr region))))))
    (string-trim
     (mapconcat (lambda (run)
                  (string-trim-right (buffer-substring-no-properties (nth 1 run) (nth 2 run)) "\n+"))
                (seq-filter (lambda (run) (equal (car run) key)) runs) "\n"))))

(defun claude-living-draft--header ()
  "Show the state of the draft in the header line."
  (setq header-line-format
        (format "DRAFT: %d changed · C-c C-c commit · C-c C-k discard"
                (hash-table-count claude-living-draft--changed))))

(defun claude-living-draft--after (beg end _len)
  "After a change: note whether the message at BEG still differs.
Text inserted without inheriting (a yank, `replace-match') joins the
message it is in."
  (when (and claude-living-draft-mode (not inhibit-read-only))
    (when (and (< beg end) (not (get-text-property beg 'claude-living-key)))
      (when-let* ((key (or (and (> beg (point-min)) (get-text-property (1- beg) 'claude-living-key))
                           (and (< end (point-max)) (get-text-property end 'claude-living-key)))))
        (let ((inhibit-modification-hooks t))
          (put-text-property beg end 'claude-living-key key))))
    (when-let* ((key (or (get-text-property (min beg (1- (point-max))) 'claude-living-key)
                         (and (> beg (point-min)) (get-text-property (1- beg) 'claude-living-key)))))
      (if (equal (claude-living-draft--source key) (gethash key claude-living-draft--originals))
          (remhash key claude-living-draft--changed)
        (puthash key t claude-living-draft--changed))
      (claude-living-draft--header)
      (claude-living-draft--schedule key))))

(defun claude-living-draft--schedule (key)
  "Run the Markdown pass again on the message KEY, once changes pause."
  (cl-pushnew key claude-living-draft--dirty :test #'equal)
  (let ((buffer (current-buffer)))
    (neomoon-sched-cancel (cons 'living-draft buffer))
    (neomoon-sched-after-idle 0 (lambda () (claude-living-draft--redraw buffer))
                              (cons 'living-draft buffer)
                              :wait claude-living-draft-delay)))

(defun claude-living-draft--offset (runs pos)
  "How many source characters lie before POS in RUNS, or nil outside them."
  (let ((n 0))
    (cl-loop for (_key beg end) in runs
             if (<= beg pos end) return (+ n (- pos beg))
             else do (setq n (+ n (- end beg) 1)))))

(defun claude-living-draft--position (runs offset)
  "The buffer position OFFSET characters into the source text of RUNS."
  (cl-loop for (_key beg end) in runs
           if (<= offset (- end beg)) return (+ beg offset)
           else do (setq offset (- offset (- end beg) 1))
           finally return (nth 2 (car (last runs)))))

(defun claude-living-draft--redraw (buffer)
  "Draw the edited messages of BUFFER again, the Markdown pass run on their text.
Point stays at the same place in the text."
  (when (and (buffer-live-p buffer) (buffer-local-value 'claude-living-draft-mode buffer))
    (with-current-buffer buffer
      (dolist (key (prog1 (nreverse claude-living-draft--dirty) (setq claude-living-draft--dirty nil)))
        (let* ((node (claude-transcript-model-node claude-transcript-view--model key))
               (data (claude-transcript-node-data node))
               (region (neomoon-view-region key))
               (runs (claude-living-draft--runs (car region) (cdr region)))
               (mine (seq-filter (lambda (run) (equal (car run) key)) runs))
               (offset (claude-living-draft--offset mine (point)))
               (text (claude-living-draft--source key runs))
               (entry (seq-find (lambda (e) (equal (car e) key)) (claude-transcript-view--list))))
          (unless (gethash key claude-living-draft--texts)
            (puthash key (plist-get data :text) claude-living-draft--texts))
          (plist-put data :text text)
          (neomoon-view-update (list key (list 'draft text) (nth 2 entry)))
          (when offset
            (let ((region (neomoon-view-region key)))
              (goto-char (claude-living-draft--position
                          (seq-filter (lambda (run) (equal (car run) key))
                                      (claude-living-draft--runs (car region) (cdr region)))
                          offset)))))))))

(defun claude-living-draft-start ()
  "Turn this node transcript into a draft."
  (interactive)
  (unless (bound-and-true-p claude-transcript-view--model) (user-error "Not a node transcript"))
  (unless claude-living-draft-mode
    (setq claude-living-draft--originals (make-hash-table :test #'equal)
          claude-living-draft--changed (make-hash-table :test #'equal)
          claude-living-draft--texts (make-hash-table :test #'equal)
          claude-living-draft--saved (list header-line-format buffer-read-only))
    (dolist (node (claude-transcript-model-node-list claude-transcript-view--model))
      (when (claude-living-draft--editable-node-p node)
        (puthash (claude-transcript-node-key node)
                 (string-trim (or (plist-get (claude-transcript-node-data node) :text) ""))
                 claude-living-draft--originals)))
    (claude-living-draft-mode 1)
    (neomoon-view-draw (claude-transcript-view--list) #'claude-transcript-view--print)
    (claude-living-draft--protect (point-min) (point-max)) ; nodes the render kept as they were
    ;; A message whose drawn text is not its source (a table, a paste) stays read-only
    (let ((runs (claude-living-draft--runs)) (inhibit-read-only t) (inhibit-modification-hooks t))
      (maphash (lambda (key old)
                 (unless (equal (claude-living-draft--source key runs) old)
                   (remhash key claude-living-draft--originals)
                   (pcase-let ((`(,beg . ,end) (neomoon-view-region key)))
                     (remove-text-properties beg end '(claude-living-key nil))
                     (claude-living-draft--protect beg end))))
               claude-living-draft--originals))
    (setq buffer-read-only nil)
    (add-hook 'after-change-functions #'claude-living-draft--after nil t)
    (claude-living-draft--header)))

(defun claude-living-draft--leave ()
  "Leave the draft, draw the document again and take the entries held meanwhile."
  (remove-hook 'after-change-functions #'claude-living-draft--after t)
  (neomoon-sched-cancel (cons 'living-draft (current-buffer)))
  (setq claude-living-draft--dirty nil)
  (maphash (lambda (key text)
             (plist-put (claude-transcript-node-data
                         (claude-transcript-model-node claude-transcript-view--model key))
                        :text text))
           claude-living-draft--texts)
  (claude-living-draft-mode -1)
  (let ((inhibit-read-only t) (inhibit-modification-hooks t) (pos (point-min)))
    (while (< pos (point-max))
      (let ((next (next-single-property-change pos 'read-only nil (point-max))))
        (when (eq (get-text-property pos 'read-only) 'claude-living)
          (remove-text-properties pos next '(read-only nil front-sticky nil rear-nonsticky nil)))
        (setq pos next))))
  (setq header-line-format (car claude-living-draft--saved)
        buffer-read-only (cadr claude-living-draft--saved))
  (when (and (bound-and-true-p evil-state) (fboundp 'evil-normal-state))
    (evil-normal-state))
  (claude-living-refresh claude-transcript-view--model)
  (setf (claude-transcript-model-dirty claude-transcript-view--model) nil)
  (neomoon-view-draw (claude-transcript-view--list) #'claude-transcript-view--print)
  (claude-transcript-view--update (current-buffer)))

(defun claude-living-draft-edits ()
  "The changed messages of the draft, in document order.
A list of (ID WHO OLD NEW KEY)."
  (let ((runs (claude-living-draft--runs)))
    (cl-loop for key in (seq-uniq (mapcar #'car runs))
             for new = (claude-living-draft--source key runs)
             for old = (gethash key claude-living-draft--originals)
             when (and old (not (equal old new)))
             collect (list (claude-living-id key)
                           (claude-living-draft--who (claude-transcript-model-node
                                                      claude-transcript-view--model key))
                           old new key))))

(defun claude-living-draft-commit ()
  "Send the changes as one message, record the revisions and leave the draft."
  (interactive)
  (let ((edits (claude-living-draft-edits)))
    (when edits
      (claude-living--deliver (claude-living-draft-message edits))
      (pcase-dolist (`(,id ,_who ,old ,new) edits)
        (claude-living-record id old new "cal")))
    (claude-living-draft--leave)
    (pcase-dolist (`(,_id ,_who ,old ,new ,key) edits)
      (claude-living-afterimage key old new 'claude-transcript-you-name))
    (message (if edits "Draft committed: %d changed" "Nothing changed") (length edits))))

(defun claude-living-draft-discard ()
  "Drop the changes and leave the draft."
  (interactive)
  (claude-living-draft--leave)
  (message "Draft discarded"))

(defun claude-living-draft--update-around (orig buffer)
  "Around `claude-transcript-view--update': hold incoming entries during a draft.
A draft with no edit ends when an entry comes: an `e' typed by mistake must
not freeze the transcript."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when (and claude-living-draft-mode (zerop (hash-table-count claude-living-draft--changed))
                 (< (or (bound-and-true-p claude-transcript--offset) 0)
                    (or (file-attribute-size (file-attributes claude-transcript--file)) 0)))
        (claude-living-draft--leave)))
    (unless (buffer-local-value 'claude-living-draft-mode buffer)
      (funcall orig buffer))))

(defun claude-living-draft--render-all-around (orig &rest args)
  "Around `claude-transcript-view--render-all', ORIG with ARGS.
A draft is never redrawn under the user's hands."
  (unless claude-living-draft-mode (apply orig args)))

;;;; Install

(defun claude-living-draft-install (on)
  "Add the draft hooks when ON, else remove them."
  (let ((map claude-transcript-mode-map))
    (if on
        (progn
          (advice-add 'claude-transcript-view--print :around #'claude-living-draft--print)
          (advice-add 'claude-transcript--fmt-markdown :filter-return #'claude-living-draft--mark)
          (advice-add 'claude-transcript-view--update :around #'claude-living-draft--update-around)
          (advice-add 'claude-transcript-view--render-all :around #'claude-living-draft--render-all-around))
      (advice-remove 'claude-transcript-view--print #'claude-living-draft--print)
      (advice-remove 'claude-transcript--fmt-markdown #'claude-living-draft--mark)
      (advice-remove 'claude-transcript-view--update #'claude-living-draft--update-around)
      (advice-remove 'claude-transcript-view--render-all #'claude-living-draft--render-all-around))
    ;; Older versions bound e and started a draft on insert state: undo both on a live reload.
    (remove-hook 'evil-insert-state-entry-hook 'claude-living-draft--evil-entry)
    (when (eq (lookup-key map "e") #'claude-living-draft-start) (define-key map "e" nil))
    (when (fboundp 'evil-define-key*)
      (evil-define-key* 'neomoon-interface map "e" nil))))

(provide 'claude-living-draft)
;;; claude-living-draft.el ends here
