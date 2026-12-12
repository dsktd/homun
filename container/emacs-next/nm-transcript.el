;;; nm-transcript.el --- A session's blocks as nodes of a view, read only -*- lexical-binding: t -*-

;; The view `transcript' (argument: a role) turns the blocks of the document
;; session/<role> into keyed nodes for `nm-view' (P1: it reads the replica
;; and nothing else).  A node is a header, a turn of the user, a reply, a
;; tool row (its tool_use block paired with its tool_result block), a note.
;; Each block is its own node, so a streamed delta redraws one node, with no
;; timer and no polling (P9); the caret is an effect, not text (P8).  The
;; reply of a turn is named once.  Only the last `nm-transcript-viewport'
;; nodes are drawn, a row says how many are not.  TAB folds a tool row open,
;; and a ```more block of a reply (the fold is the document ui/folds), RET on
;; the "earlier" row shows more.  A window at the end stays there (`nm-view');
;; below one that is not, the header line counts the nodes that arrived until
;; the end is on screen again or G goes there.
;; A line says so when the link to the owner is not live (P4).  The records
;; of ui/ops for the role close the transcript as pending rows ("sending",
;; "waiting", "no answer yet"), and a failed one says why, with Retry and
;; Discard (P4, P11); the owner's own user block replaces it.
;;
;; A result belongs to the tool_use block whose use_id it names.  A call
;; without a use_id (an older document) takes the result of its agent entry's
;; parent_block, else the oldest call still unanswered.  Blocks of a subagent
;; are left to the board.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'nm-view)
(require 'nm-api)
(require 'nm-theme)
(require 'nm-md)
(require 'nm-tools)
(require 'nm-op)
(require 'nm-widget)
(require 'nm-inline)

(defcustom nm-transcript-viewport 200
  "How many nodes of a transcript are drawn; the rest are one row."
  :type 'integer :group 'nm)

(defconst nm-transcript--expand-re
  "\\`[ \t\n]*<!--[ \t]*expands[ \t]+[-[:alnum:]]+#[0-9]+[ \t]*-->[ \t]*\n?"
  "The first line of an old expand answer, `<!-- expands UUID#N -->'.
Nothing asks for one any more and a block is not named by that UUID, so
the reply is drawn as a message without its marker, as the old tree drew
an answer whose bullet was not shown.")

(defvar-local nm-transcript--limit nil "How many nodes this buffer draws.")
(defvar-local nm-transcript--seen nil
  "How many block nodes there were when a window last sat at the end, or nil.")

(defun nm-transcript--caught-up (&optional seen)
  "Count no node as new any more: SEEN of them are seen, nil for all there are."
  (setq nm-transcript--seen seen nm-view-note nil)
  (remove-hook 'post-command-hook #'nm-transcript--check t))

(defun nm-transcript--check ()
  "After a command: drop the count of new nodes once the end is on screen."
  (when (and (eq (window-buffer) (current-buffer)) (pos-visible-in-window-p (point-max)))
    (nm-transcript--caught-up)))

(defun nm-transcript--arrived (n)
  "Note that this transcript has N block nodes.
A window at the end, or no window, has seen them all; else the header line
says how many came since one had, until the end is on screen again (P4)."
  (let ((windows (get-buffer-window-list nil nil t)))
    (when (or (null nm-transcript--seen) (null windows)
              (seq-some (lambda (w) (= (window-point w) (point-max))) windows))
      (setq nm-transcript--seen n)))
  (let ((new (- n (setq nm-transcript--seen (min n nm-transcript--seen)))))
    (if (<= new 0) (nm-transcript--caught-up nm-transcript--seen)
      (setq nm-view-note (propertize (format "↓ %d new (G goes to the end)" new) 'face 'nm-pending))
      (add-hook 'post-command-hook #'nm-transcript--check nil t))))

(defun nm-transcript-end ()
  "Go to the end of the transcript, so that the window follows it again."
  (interactive)
  (goto-char (point-max))
  (nm-transcript--caught-up))

(defun nm-transcript--pairs (blocks agents)
  "A table from the id of each tool_use block of BLOCKS to its tool_result block."
  (let ((pairs (make-hash-table :test #'equal)) (by-use (make-hash-table :test #'equal))
        (parents (make-hash-table :test #'equal)) pending)
    ;; one table, not a scan of AGENTS per result: the first agent of an id wins
    (dolist (a agents)
      (unless (gethash (alist-get 'id a) parents)
        (puthash (alist-get 'id a) (list (alist-get 'parent_block a)) parents)))
    (dolist (b blocks)
      (unless (alist-get 'agent b)
        (pcase (alist-get 'type b)
          ("tool_use" (let ((use (alist-get 'use_id b)))
                        (if (and use (not (string-empty-p use)))
                            (puthash use (alist-get 'id b) by-use)
                          (setq pending (append pending (list (alist-get 'id b)))))))
          ("tool_result"
           (let* ((use (alist-get 'tool_use b))
                  (own (gethash use by-use))
                  (parent (car (gethash use parents)))
                  (target (cond (own) ((member parent pending) parent) (t (car pending)))))
             (when target (puthash target b pairs) (setq pending (delete target pending))))))))
    pairs))

(defun nm-transcript--described (to blocks pairs)
  "The description of the Agent call whose result named the agent TO, or nil."
  (cl-loop for b in blocks
           for r = (and (equal (alist-get 'tool b) "Agent") (gethash (alist-get 'id b) pairs))
           when (and r (string-match-p (concat "agentId: " (regexp-quote to)) (or (alist-get 'text r) "")))
           return (nm-tools--str (alist-get 'input b) 'description)))

(defun nm-transcript--nodes (role)
  "The nodes (KEY . DATA) of ROLE's transcript: the header, then the blocks."
  (let* ((key (concat "session/" role)) (blocks (nm-get key 'blocks)) (turns (nm-get key 'turns))
         (pairs (nm-transcript--pairs blocks (nm-get key 'agents)))
         (used (let ((set (make-hash-table :test #'equal)))
                 (maphash (lambda (_ r) (puthash (alist-get 'id r) t set)) pairs)
                 set))
         ;; a turn is found by its id once, not by a scan of TURNS for each block:
         ;; every delta of a live session redraws the nodes, so a scan per block
         ;; made each flush grow with blocks times turns
         (by-turn (let ((table (make-hash-table :test #'equal)))
                    (dolist (x turns table)
                      (unless (gethash (alist-get 'id x) table)
                        (puthash (alist-get 'id x) x table)))))
         (folds (nm-get "ui/folds")) (link (nm-get (concat "ui/shim/" role)))
         named row nodes)
    (dolist (b blocks)
      (let* ((id (alist-get 'id b)) (type (alist-get 'type b))
             (turn (gethash (alist-get 'turn b) by-turn))
             (lead row) (started (alist-get 'started turn)) data)
        (unless (or (alist-get 'agent b) (gethash id used))
          (pcase type
            ("user" (setq data `(user ,b ,started ,lead)))
            ("text" (setq data `(text ,b ,(and (not (equal named (alist-get 'turn b))) started) ,lead
                                    ,(nm-inline-state role b))
                          named (alist-get 'turn b)))
            ("tool_use"
             (let ((to (nm-tools--str (alist-get 'input b) 'to)))
               (setq data `(tool ,b ,(gethash id pairs) ,(alist-get 'state turn)
                                       ,(and to (nm-transcript--described to blocks pairs))
                                       ,(alist-get (intern id) folds)))))
            ((or "note" "thinking" "tool_result")
             (when (not (string-empty-p (or (alist-get 'text b) "")))
               (setq data `(note ,b))))))
        (when data
          (setq row (and (memq (car data) '(tool note)) t))
          (push (cons id data) nodes))))
    (setq nodes (nreverse nodes))
    (when nm-view--def (nm-transcript--arrived (length nodes)))
    (let ((hidden (- (length nodes) (or nm-transcript--limit nm-transcript-viewport))))
      (when (> hidden 0) (setq nodes (cons (cons "more" `(more ,hidden)) (nthcdr hidden nodes)))))
    (cons (cons "head" `(head ,(nm-get key 'session 'id) ,(nm-get key 'session 'cwd) ,link))
          (append nodes (mapcar (lambda (r) (cons (concat "op:" (alist-get 'id r)) `(op ,r)))
                                (nm-op-list role))))))

(defun nm-transcript--time (started)
  "The clock time of STARTED, an epoch, flush right after a blank; empty
without one."
  (if started (concat " " (nm-tools-right (propertize (format-time-string "%H:%M" started) 'face 'nm-time))) ""))

(defun nm-transcript--turn (lead colour body)
  "A turn: the gap when LEAD (it follows rows), then BODY with the bar in
COLOUR, then a blank line without it."
  (concat (and lead nm-theme-gap) (nm-theme-barred body colour) "\n\n"))

(defun nm-transcript--note (b)
  "The row of the note, thinking or orphan result block B."
  (let ((text (alist-get 'text b)))
    (propertize
     (pcase (alist-get 'type b)
       ("thinking" (concat "💭 " (nm-tools-first-line text)))
       ("tool_result" (concat "↳ " (nm-tools-first-line text)))
       (_ (cond ((string-match "<agent-message from=\"\\([^\"]*\\)\"" text)
                 (concat "Hand-off: from " (match-string 1 text)))
                (t (concat "Note: " (nm-tools-first-line
                                     (replace-regexp-in-string "</?system-reminder>" "" text)))))))
     'face 'nm-note)))

(defun nm-transcript--op (r)
  "The row of the op record R: what the user sent and has not seen arrive (P4).
A failed one says why and offers Retry and Discard."
  (let* ((id (alist-get 'id r)) (err (alist-get 'error r)) (failed (eq (alist-get 'state r) 'failed))
         (say (equal (alist-get 'op r) "say")))
    (concat "\n" (propertize "You" 'face 'nm-you) "  "
            (propertize (cond (failed (format "✗ not sent: %s" err))
                              ((alist-get 'late r) "… no answer yet")
                              (err (format "… waiting: %s" err))
                              (t "… sending"))
                        'face (if failed 'nm-error 'nm-pending))
            "\n" (if say (alist-get 'text r)
                   (string-join (delq nil (list (alist-get 'op r) (alist-get 'permission r))) " "))
            "\n"
            (and failed (concat (nm-widget-button "Retry" 'primary (lambda () (nm-op-retry id))) " "
                                (nm-widget-button "Discard" 'danger (lambda () (nm-op-discard id))) "\n"))
            "\n")))

(defun nm-transcript--draw (data role)
  "The text of the node DATA of ROLE's transcript."
  (pcase data
    (`(head ,id ,cwd ,link)
     (concat (propertize (format "%s  %s" (or id "") (file-name-nondirectory (or cwd ""))) 'face 'nm-title) "\n"
             (let ((state (format "%s" (alist-get 'state link))) (why (or (alist-get 'text link) "")))
               (unless (or (null link) (and (equal state "live") (string-empty-p why)))
                 (propertize (format "link %s%s\n" state (if (string-empty-p why) "" (concat " · " why)))
                             'face 'nm-pending)))))
    (`(user ,b ,started ,lead)
     (let ((device (alist-get 'device b)))
       (nm-transcript--turn
        lead (nm-theme-color 'you)
        (concat (propertize "You" 'face 'nm-you)
                (and device (not (member device '("" "host"))) (propertize (concat "  " device) 'face 'nm-time))
                (nm-transcript--time started) "\n" (alist-get 'text b)))))
    (`(text ,b ,started ,lead ,_state)
     (let ((colour (nm-role-colour role)))
       (nm-transcript--turn
        lead colour
        (concat (and started (concat (propertize (nm-role-name role) 'face `(:inherit nm-name :foreground ,colour))
                                     (nm-transcript--time started) "\n"))
                (let ((nm-widget-context (cons role (alist-get 'id b))))
                  (nm-md-render (replace-regexp-in-string nm-transcript--expand-re ""
                                                          (or (alist-get 'text b) ""))))))))
    (`(tool ,b ,result ,turn ,desc ,open)
     (concat (nm-tools-row b result (list :turn turn :describe (lambda (_) desc))) "\n"
             (and open (replace-regexp-in-string "^\\(.\\)" "    \\1" (nm-tools-body b result)))))
    (`(note ,b) (concat (nm-transcript--note b) "\n"))
    (`(op ,r) (nm-transcript--op r))
    (`(more ,n) (propertize (format "⋯ %d earlier nodes (RET shows more)\n" n) 'face 'nm-time))))

(defun nm-transcript-more ()
  "Show more of the earlier nodes."
  (interactive)
  (setq nm-transcript--limit (+ (or nm-transcript--limit nm-transcript-viewport) nm-transcript-viewport))
  (nm-view-render))

(defun nm-transcript-fold ()
  "Open the tool row or the ```more fold at point, or fold it again.
RET on the earlier row shows more."
  (interactive)
  (let ((id (nm-view-key-at)) (fold (get-text-property (point) 'nm-fold)))
    (cond ((equal id "more") (nm-transcript-more))
          (fold (nm-inline-fold-toggle fold))
          (id (nm-inline-fold-toggle (intern id))))))

(nm-defview transcript
  :reads (lambda (role) (list (list (concat "session/" role)) (list (concat "ui/shim/" role))
                              (list "ui/folds") (list "ui/ops") (list "ui/widgets") (list "role-colours")))
  :nodes #'nm-transcript--nodes
  :draw #'nm-transcript--draw
  :keys (define-keymap "TAB" #'nm-transcript-fold "RET" #'nm-transcript-fold "<" #'nm-transcript-more
                       "] ]" #'nm-view-node-next "[ [" #'nm-view-node-prev "G" #'nm-transcript-end
                       "g" #'nm-view-render)
  :args (lambda () (cl-loop for k in (nm-state-keys)
                            when (string-prefix-p "session/" k) collect (substring k 8))))

;; evil's motion state owns the ] and [ prefixes (]] is a section motion), so the keys
;; are ]] and [[ and evil gets them as motion-state bindings on the same map.
(declare-function evil-define-key* "evil-core")
(with-eval-after-load 'evil
  (evil-define-key* 'motion (nm-view-keymap 'transcript)
    "]]" #'nm-view-node-next "[[" #'nm-view-node-prev))

(defun nm-transcript-open (role)
  "The buffer showing ROLE's transcript."
  (nm-view-open 'transcript role))

(nm-api-define "transcript refresh" "Draw a transcript buffer again (the first one, or BUFFER)."
    ((buffer string) (turns int))
  (ignore turns)
  (let ((buf (or (and buffer (get-buffer buffer))
                 (seq-find (lambda (b) (string-prefix-p "*nm:transcript" (buffer-name b))) nm-view--live)
                 (nm-api-fail 'invalid "no transcript"))))
    (with-current-buffer buf (nm-view-render))
    (buffer-name buf)))

(provide 'nm-transcript)
;;; nm-transcript.el ends here
