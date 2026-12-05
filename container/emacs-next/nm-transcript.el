;;; nm-transcript.el --- A session's blocks as nodes of a view, read only -*- lexical-binding: t -*-

;; The view `transcript' (argument: a role) turns the blocks of the document
;; session/<role> into keyed nodes for `nm-view' (P1: it reads the replica
;; and nothing else).  A node is a header, a turn of the user, a reply, a
;; tool row (its tool_use block paired with its tool_result block), a note.
;; Each block is its own node, so a streamed delta redraws one node, with no
;; timer and no polling (P9); the caret is an effect, not text (P8).  The
;; reply of a turn is named once.  Only the last `nm-transcript-viewport'
;; nodes are drawn, a row says how many are not.  TAB folds a tool row open
;; (the fold is the document ui/folds), RET on the "earlier" row shows more.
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

(defvar-local nm-transcript--limit nil "How many nodes this buffer draws.")

(defun nm-transcript--pairs (blocks agents)
  "A table from the id of each tool_use block of BLOCKS to its tool_result block."
  (let ((pairs (make-hash-table :test #'equal)) (by-use (make-hash-table :test #'equal)) pending)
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
                  (parent (alist-get 'parent_block
                                     (seq-find (lambda (a) (equal (alist-get 'id a) use)) agents)))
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
         (used (mapcar (lambda (r) (alist-get 'id r)) (hash-table-values pairs)))
         (folds (nm-get "ui/folds")) (link (nm-get (concat "ui/shim/" role)))
         named row nodes)
    (dolist (b blocks)
      (let* ((id (alist-get 'id b)) (type (alist-get 'type b))
             (turn (seq-find (lambda (x) (equal (alist-get 'id x) (alist-get 'turn b))) turns))
             (lead row) (started (alist-get 'started turn)) data)
        (unless (or (alist-get 'agent b) (member id used))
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
    (let ((hidden (- (length nodes) (or nm-transcript--limit nm-transcript-viewport))))
      (when (> hidden 0) (setq nodes (cons (cons "more" `(more ,hidden)) (nthcdr hidden nodes)))))
    (cons (cons "head" `(head ,(nm-get key 'session 'id) ,(nm-get key 'session 'cwd) ,link))
          (append nodes (mapcar (lambda (r) (cons (concat "op:" (alist-get 'id r)) `(op ,r)))
                                (nm-op-list role))))))

(defun nm-transcript--time (started)
  "The clock time of STARTED, an epoch, after two blanks; empty without one."
  (if started (propertize (format-time-string "  %H:%M" started) 'face 'nm-time) ""))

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
       (concat (and lead "\n") (propertize "You" 'face 'nm-you)
               (and device (not (member device '("" "host"))) (propertize (concat "  " device) 'face 'nm-time))
               (nm-transcript--time started) "\n" (alist-get 'text b) "\n\n")))
    (`(text ,b ,started ,lead ,_state)
     (concat (and lead "\n")
             (and started (concat (propertize (capitalize role) 'face 'nm-name)
                                  (nm-transcript--time started) "\n"))
             (let ((nm-widget-context (cons role (alist-get 'id b))))
               (nm-md-render (or (alist-get 'text b) "")))
             "\n\n"))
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
  "Open the tool row at point, or fold it again; RET on the earlier row shows more."
  (interactive)
  (let ((id (nm-view-key-at)))
    (cond ((equal id "more") (nm-transcript-more))
          (id (let ((folds (nm-get "ui/folds")) (k (intern id)))
                (nm-ui-set "folds" (if (alist-get k folds) (assq-delete-all k (copy-sequence folds))
                                     (cons (cons k t) folds))))))))

(nm-defview transcript
  :reads (lambda (role) (list (list (concat "session/" role)) (list (concat "ui/shim/" role))
                              (list "ui/folds") (list "ui/ops") (list "ui/widgets")))
  :nodes #'nm-transcript--nodes
  :draw #'nm-transcript--draw
  :keys (define-keymap "TAB" #'nm-transcript-fold "RET" #'nm-transcript-fold "<" #'nm-transcript-more
                       "g" #'nm-view-render)
  :args (lambda () (cl-loop for k in (nm-state-keys)
                            when (string-prefix-p "session/" k) collect (substring k 8))))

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
