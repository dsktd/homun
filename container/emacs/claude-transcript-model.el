;;; claude-transcript-model.el --- Entries to a flat node list, incrementally -*- coding: utf-8; lexical-binding: t -*-

;; SPDX-License-Identifier: Unlicense

;;; Commentary:

;; The model of a transcript: the entries of a session file as a flat list of nodes, each with a
;; unique key, a kind, the key of the prompt of its turn and a signature.  No buffer state and no
;; rendering: a view draws the nodes and redraws a node whose signature changed.
;;
;; Keys: head, plan, stream (view-owned, not made here), (prompt UUID), (text UUID IDX),
;; (think UUID IDX), (tool TOOL_USE_ID), (note UUID), (outbox ID).  A repeated uuid or tool use
;; id is dropped and counted (`claude-transcript-model-duplicates'), never renamed.
;;
;; A signature is a list of the objects a node is drawn from, compared with `eq' (strings and
;; blocks of the entry are shared, never copied), so it is cheap and no hash is computed.  What
;; depends on the order of the entries (a name row for a new speaker, a blank line before a run of
;; commands, the receipt of a prompt) is model state kept in the node and in its signature.
;;
;; `claude-transcript-model-ingest' takes the next entries and returns (NEW-NODES . DIRTY-KEYS):
;; the nodes it made, in order, and the keys of older nodes it changed (a result, a finish, a
;; receipt).  Split out of claude-transcript.el; nothing draws from it yet.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'neomoon-apps)
(require 'claude-transcript-read)
(require 'neomoon-data)

(declare-function claude-transcript--noop-p "claude-transcript")
(declare-function claude-transcript--tag-how "claude-transcript")

(cl-defstruct (claude-transcript-node (:constructor claude-transcript-node--make) (:copier nil))
  "One node: KEY, KIND (prompt text think tool note), PARENT (key of its turn's prompt),
SIGNATURE (objects to compare with `eq') and DATA (a plist of what a printer needs)."
  key kind parent signature data)

(cl-defstruct (claude-transcript-model (:constructor claude-transcript-model--make) (:copier nil))
  "The nodes drawn so far and the state the next entries need."
  (nodes nil)                           ; newest first
  (index (make-hash-table :test #'equal)) ; key -> node
  (seen (make-hash-table :test #'equal))  ; uuid -> t
  (duplicates 0)
  (turn nil)                            ; key of the current prompt
  (last nil)                            ; you, claude, event or nil: who spoke last
  (in-tools nil)                        ; the last node is a tool call or thinking
  (tools (make-hash-table :test #'equal))    ; tool use id -> (NAME . INPUT), shown or not
  (agents (make-hash-table :test #'equal))   ; agent id -> tool use id
  (finishes (make-hash-table :test #'equal)) ; tool use id -> plist
  (ancestry (make-hash-table :test #'equal)) ; uuid -> parentUuid
  (replied (make-hash-table :test #'equal))  ; uuid of a real reply -> t
  (receipts (make-hash-table :test #'equal)) ; prompt uuid -> sent seen answered noop flag
  (questions (make-hash-table :test #'equal)) ; prompt uuid -> its text ends in ?
  (open nil)                            ; uuids of receipts still sent or seen, newest first
  (anon 0)
  (start nil)                           ; when the current turn began (float time)
  (call nil)                            ; the last tool call of the turn, as the block
  (ended t)                             ; the turn ended (end_turn); nil while it works
  (collect nil)                         ; keep the strings of user and attachment entries
  (arrivals nil)                        ; those strings, newest first, until drained
  (file nil)                            ; `claude-transcript-model-feed': the file read
  (offset 0)                            ; and how far
  (cut nil)                             ; the first line read may be cut
  (pending nil)                         ; (TOOL-KEY . MESSAGE-ID) of calls with no result and nothing after
  (dirty nil))                          ; keys of older nodes changed by this ingest, newest first

;; A live reload can add a slot while an older instance lives on; its record is shorter, so
;; the new accessors index past its end.  `claude-transcript-model-stale-p' spots that.
(defun claude-transcript-model-stale-p (model)
  "Non-nil when MODEL is a record of an older shape of the struct."
  (and model (not (and (recordp model) (= (length model) (length (claude-transcript-model--make)))))))

(defun claude-transcript-model-create ()
  "A model with no entries."
  (claude-transcript-model--make))

;;;; Reading the nodes

(defun claude-transcript-model-node-list (model)
  "The nodes of MODEL in order."
  (reverse (claude-transcript-model-nodes model)))

(defun claude-transcript-model-node (model key)
  "The node of KEY in MODEL, or nil."
  (gethash key (claude-transcript-model-index model)))

(defun claude-transcript-model-receipt (model uuid)
  "The receipt of prompt UUID in MODEL: sent, seen, answered, noop, flag or nil."
  (gethash uuid (claude-transcript-model-receipts model)))

(defun claude-transcript-model-listing (model)
  "One line per node of MODEL: KEY, KIND and PARENT, for the goldens."
  (mapconcat (lambda (node)
               (format "%S %s %S" (claude-transcript-node-key node) (claude-transcript-node-kind node)
                       (claude-transcript-node-parent node)))
             (claude-transcript-model-node-list model) "\n"))

(defun claude-transcript-model-turn-count (model)
  "The number of prompts in MODEL."
  (cl-count 'prompt (claude-transcript-model-nodes model) :key #'claude-transcript-node-kind))

(defun claude-transcript-model-drop-first-turn (model)
  "Forget the nodes before the second prompt of MODEL; return the keys dropped.
Nil, and nothing dropped, without a second prompt."
  (let* ((nodes (claude-transcript-model-node-list model))
         (cut (cl-position 'prompt (cdr nodes) :key #'claude-transcript-node-kind)))
    (when cut
      (let ((gone (seq-take nodes (1+ cut))))
        (dolist (node gone)
          (remhash (claude-transcript-node-key node) (claude-transcript-model-index model)))
        (setf (claude-transcript-model-nodes model) (nreverse (seq-drop nodes (1+ cut))))
        (mapcar #'claude-transcript-node-key gone)))))

;;;; The turn
;; What a status line needs: when the turn began, its last tool call, whether it ended.

(defun claude-transcript-model--notice-p (entry)
  "Non-nil when ENTRY is a task notification.
It has no reply of its own: it must not make an ended turn look like work."
  (and (equal (alist-get 'type entry) "user")
       (let ((content (alist-get 'content (alist-get 'message entry))))
         (and (stringp content) (string-prefix-p "<task-notification" content)))))

(defun claude-transcript-model--strings (x)
  "The strings inside the JSON value X."
  (cond ((stringp x) (list x))
        ((vectorp x) (mapcan #'claude-transcript-model--strings (append x nil)))
        ((consp x) (mapcan #'claude-transcript-model--strings
                           (if (consp (car x)) x (list (cdr x)))))))

(defun claude-transcript-model--turn (model entry)
  "Fold ENTRY into the turn state of MODEL."
  (let ((type (alist-get 'type entry))
        (message (alist-get 'message entry)))
    (when (and (claude-transcript-model-collect model) (member type '("user" "attachment")))
      (setf (claude-transcript-model-arrivals model)
            (nconc (reverse (claude-transcript-model--strings entry))
                   (claude-transcript-model-arrivals model))))
    (cond
     ((claude-transcript-model--notice-p entry))
     ((equal type "user")
      (let ((content (alist-get 'content message)))
        (unless (and (vectorp content)
                     (seq-some (lambda (block) (equal (alist-get 'type block) "tool_result"))
                               content))
          (setf (claude-transcript-model-start model)
                (neomoon-data-iso-time (alist-get 'timestamp entry))
                (claude-transcript-model-call model) nil)))
      (setf (claude-transcript-model-ended model) nil))
     ((equal type "assistant")
      (let ((content (alist-get 'content message)))
        (when-let* (((vectorp content))
                    (call (seq-find (lambda (block) (equal (alist-get 'type block) "tool_use"))
                                    content)))
          (setf (claude-transcript-model-call model) call)))
      (setf (claude-transcript-model-ended model)
            (equal (alist-get 'stop_reason message) "end_turn"))))))

(defun claude-transcript-model-working (model)
  "The turn of MODEL as (:start TIME :call BLOCK) while it works, else nil."
  (unless (claude-transcript-model-ended model)
    (list :start (claude-transcript-model-start model) :call (claude-transcript-model-call model))))

(defun claude-transcript-model-arrivals-drain (model)
  "The strings of the user and attachment entries MODEL took in, oldest first.
Only those since the last drain."
  (prog1 (nreverse (claude-transcript-model-arrivals model))
    (setf (claude-transcript-model-arrivals model) nil)))

;;;; Making nodes

(defun claude-transcript-model--sign (node)
  "The signature of NODE from its data."
  (let ((d (claude-transcript-node-data node)))
    (pcase (claude-transcript-node-kind node)
      ('prompt (list (plist-get d :text) (plist-get d :receipt) (plist-get d :device)
                     (plist-get d :named-p) (plist-get d :command)))
      ('text (list (plist-get d :text) (plist-get d :named-p) (plist-get d :pad-p) (plist-get d :answers)))
      ('think (list (plist-get d :text) (plist-get d :pad-p)))
      ('tool (list (plist-get d :name) (plist-get d :input) (plist-get d :result)
                   (alist-get 'is_error (plist-get d :result)) (plist-get d :agent-id)
                   (plist-get d :finish) (plist-get d :later) (plist-get d :pad-p)))
      (_ (list (plist-get d :kind) (plist-get d :text))))))

(defun claude-transcript-model--add (model key kind data)
  "Make the node KEY of KIND with DATA, in the turn of MODEL, and return it."
  (let ((node (claude-transcript-node--make
               :key key :kind kind
               :parent (and (not (eq kind 'prompt)) (claude-transcript-model-turn model))
               :data data)))
    (setf (claude-transcript-node-signature node) (claude-transcript-model--sign node))
    (push node (claude-transcript-model-nodes model))
    (puthash key node (claude-transcript-model-index model))
    node))

(defun claude-transcript-model--touch (model node &rest changes)
  "Put CHANGES (a plist) into the data of NODE, sign it again, mark it dirty."
  (let ((data (claude-transcript-node-data node)))
    (while changes
      (setq data (plist-put data (pop changes) (pop changes))))
    (setf (claude-transcript-node-data node) data
          (claude-transcript-node-signature node) (claude-transcript-model--sign node))
    (cl-pushnew (claude-transcript-node-key node) (claude-transcript-model-dirty model)
                :test #'equal)))

(defun claude-transcript-model--uuid (model entry)
  "The uuid of ENTRY, or a made-up one when it has none."
  (or (alist-get 'uuid entry)
      (format "anon-%d" (cl-incf (claude-transcript-model-anon model)))))

;;;; Receipts
;; The rules of `claude-transcript--receipt-note', with a state per prompt instead of an overlay.

(defun claude-transcript-model--receipt-set (model uuid state)
  "Set the receipt of prompt UUID to STATE; the prompt is dirty if it changed."
  (unless (eq state (gethash uuid (claude-transcript-model-receipts model)))
    (puthash uuid state (claude-transcript-model-receipts model))
    (when-let* ((node (claude-transcript-model-node model (list 'prompt uuid))))
      (claude-transcript-model--touch model node :receipt state)))
  (unless (memq state '(sent seen))
    (setf (claude-transcript-model-open model) (delete uuid (claude-transcript-model-open model)))))

(defun claude-transcript-model--receipt-place (model uuid &optional stop-at-reply)
  "The uuid of the prompt nearest above UUID (by parentUuid), or nil.
With STOP-AT-REPLY a real reply on the way ends the search."
  (let ((steps 0))
    (while (and uuid (< steps 500)
                (not (and stop-at-reply (gethash uuid (claude-transcript-model-replied model))))
                (not (gethash uuid (claude-transcript-model-receipts model))))
      (setq uuid (gethash uuid (claude-transcript-model-ancestry model)) steps (1+ steps)))
    (and uuid (gethash uuid (claude-transcript-model-receipts model)) uuid)))

(defun claude-transcript-model--receipt-note (model entry kind)
  "Note ENTRY, of KIND, for the receipts.  Non-nil when a receipt absorbed a no-op."
  (let ((uuid (alist-get 'uuid entry)) (parent (alist-get 'parentUuid entry)) absorbed)
    (when (and uuid parent) (puthash uuid parent (claude-transcript-model-ancestry model)))
    (when (equal (alist-get 'type entry) "assistant")
      (dolist (open (copy-sequence (claude-transcript-model-open model)))
        (when (eq (claude-transcript-model-receipt model open) 'sent)
          (claude-transcript-model--receipt-set model open 'seen)))
      (let ((reply (claude-transcript--reply-p entry kind)))
        (when (and uuid reply (not (eq kind 'noop)))
          (puthash uuid t (claude-transcript-model-replied model)))
        (when-let* (((or reply (eq kind 'noop)))
                    (place (claude-transcript-model--receipt-place model parent (eq kind 'noop))))
          (cond
           ((not (eq kind 'noop)) (claude-transcript-model--receipt-set model place 'answered))
           ;; The salute never takes an answer back, nor marks a question
           ((eq (claude-transcript-model-receipt model place) 'answered) nil)
           ((gethash place (claude-transcript-model-questions model)) nil)
           (t (claude-transcript-model--receipt-set model place 'noop)
              (setq absorbed t))))
        (when (equal (alist-get 'stop_reason (alist-get 'message entry)) "end_turn")
          (dolist (open (copy-sequence (claude-transcript-model-open model)))
            (when (eq (claude-transcript-model-receipt model open) 'seen)
              (claude-transcript-model--receipt-set model open (if reply 'answered 'flag)))))))
    absorbed))

;;;; Results and finishes

(defun claude-transcript-model--add-result (model block)
  "Join the tool_result BLOCK to its tool call."
  (let* ((id (alist-get 'tool_use_id block))
         (text (claude-transcript--text-of (alist-get 'content block)))
         (agent-id (and (equal (car (gethash id (claude-transcript-model-tools model))) "Agent")
                        (or (claude-transcript--result-stat block :agent-id)
                            (and (string-match "agentId: \\([[:alnum:]]+\\)" text)
                                 (match-string 1 text))))))
    (when agent-id (puthash agent-id id (claude-transcript-model-agents model)))
    (setf (claude-transcript-model-pending model)
          (cl-remove (list 'tool id) (claude-transcript-model-pending model)
                     :key #'car :test #'equal))
    (when-let* ((node (claude-transcript-model-node model (list 'tool id))))
      (apply #'claude-transcript-model--touch model node :result block
             (and agent-id (list :agent-id agent-id))))))

(defun claude-transcript-model--agent-call (model agent-id tool-use-id)
  "The tool use id of the Agent call of AGENT-ID, or nil.
TOOL-USE-ID, from a notification, is the call itself when it is an Agent call."
  (or (and agent-id (gethash agent-id (claude-transcript-model-agents model)))
      (and tool-use-id
           (equal (car (gethash tool-use-id (claude-transcript-model-tools model))) "Agent")
           tool-use-id)))

(defun claude-transcript-model--add-finish (model entry)
  "Fold the finish ENTRY into its Agent call; nil when there is none."
  (let* ((info (claude-transcript--parse-finish
                (claude-transcript--text-of (claude-transcript--content-of entry))))
         (id (claude-transcript-model--agent-call
              model (or (plist-get info :from) (plist-get info :task-id)) (plist-get info :tool-use-id))))
    (when id
      (let ((old (gethash id (claude-transcript-model-finishes model))))
        (if (plist-get info :from)
            (setq old (plist-put old :report (plist-get info :report)))
          (dolist (key '(:status :summary :tokens :duration))
            (setq old (plist-put old key (plist-get info key))))
          (let ((result (plist-get info :result)))
            (when (and result (not (string-prefix-p "This agent" (string-trim result)))
                       (not (plist-get old :report)))
              (setq old (plist-put old :report (string-trim result))))))
        (puthash id old (claude-transcript-model-finishes model))
        (when-let* ((node (claude-transcript-model-node model (list 'tool id))))
          (claude-transcript-model--touch model node :finish old))
        t))))

;;;; Entries to nodes

(defun claude-transcript-model--prompt (model entry)
  "The prompt node of ENTRY, or nil when it draws nothing (widget answer, expand)."
  (let* ((raw (claude-transcript--text-of (claude-transcript--content-of entry)))
         (text (claude-transcript--unwrap-channel raw))
         (uuid (claude-transcript-model--uuid model entry))
         (command (claude-transcript--local-command text)))
    (unless (and (not command)
                 (or (claude-transcript--widget-click-p text)
                     (neomoon-apps-first 'prompt-hidden text)))
      (let ((named (not (eq (claude-transcript-model-last model) 'you))))
        (setf (claude-transcript-model-turn model) nil
              (claude-transcript-model-last model) (if command 'event 'you)
              (claude-transcript-model-in-tools model) nil)
        (let ((node (claude-transcript-model--add
                     model (list 'prompt uuid) 'prompt
                     (list :entry entry :text text :device (claude-transcript--device-of raw)
                           :command command :named-p named :receipt (and (not command) 'sent)))))
          (setf (claude-transcript-model-turn model) (claude-transcript-node-key node))
          (unless command
            (puthash uuid (eq (car (last (string-to-list (string-trim-right text)))) ??)
                     (claude-transcript-model-questions model))
            (puthash uuid 'sent (claude-transcript-model-receipts model))
            (push uuid (claude-transcript-model-open model)))
          node)))))

(defun claude-transcript-model--answer (model text)
  "Keep the expand answer TEXT in the message node of its item.
Non-nil when the item has one.
The node draws it under the item (`:answers', an alist of item key to text)."
  (when-let* ((key (neomoon-apps-first 'answer-key text))
              (uuid (car (split-string key "#")))
              (node (seq-some (lambda (i) (claude-transcript-model-node model (list 'text uuid i)))
                              (number-sequence 0 9))))
    (claude-transcript-model--touch
     model node :answers (cons (cons key text)
                               (cl-remove key (plist-get (claude-transcript-node-data node) :answers)
                                          :key #'car :test #'equal)))
    t))

(defun claude-transcript-model--assistant (model entry)
  "The nodes of the assistant ENTRY: its text, thinking and tool calls."
  (let ((uuid (claude-transcript-model--uuid model entry)) (index 0) nodes)
    (seq-doseq (block (claude-transcript--content-of entry))
      (let ((type (alist-get 'type block))
            (in-tools (claude-transcript-model-in-tools model)))
        (cond
         ((and (equal type "text") (claude-transcript-model--answer model (alist-get 'text block))))
         ((equal type "text")
          (let ((named (not (eq (claude-transcript-model-last model) 'claude))))
            (push (claude-transcript-model--add
                   model (list 'text uuid index) 'text
                   (list :entry entry :text (alist-get 'text block) :named-p named :pad-p named))
                  nodes)
            (setf (claude-transcript-model-last model) 'claude
                  (claude-transcript-model-in-tools model) nil)))
         ((and (equal type "thinking") (not (string-empty-p (or (alist-get 'thinking block) ""))))
          (push (claude-transcript-model--add
                 model (list 'think uuid index) 'think
                 (list :text (alist-get 'thinking block) :pad-p (not in-tools)))
                nodes)
          (setf (claude-transcript-model-last model) nil (claude-transcript-model-in-tools model) t))
         ((equal type "tool_use")
          (let ((id (alist-get 'id block)) (name (alist-get 'name block)))
            (cond
             ((gethash id (claude-transcript-model-tools model))
              (cl-incf (claude-transcript-model-duplicates model)))
             (t
              (puthash id (cons name (alist-get 'input block)) (claude-transcript-model-tools model))
              ;; A stop of a task shows on the board, not here
              (unless (equal name "TaskStop")
                (push (claude-transcript-model--add
                       model (list 'tool id) 'tool
                       (list :name name :input (alist-get 'input block) :pad-p (not in-tools)
                             :time (neomoon-data-iso-time (alist-get 'timestamp entry))))
                      nodes)
                (push (cons (list 'tool id) (alist-get 'id (alist-get 'message entry)))
                      (claude-transcript-model-pending model))
                (setf (claude-transcript-model-last model) nil
                      (claude-transcript-model-in-tools model) t))))))))
      (cl-incf index))
    (nreverse nodes)))

(defun claude-transcript-model--other (model entry kind)
  "The nodes of ENTRY of KIND: an assistant message, a note, a finish."
  (let ((uuid (claude-transcript-model--uuid model entry))
        (text (claude-transcript--text-of (claude-transcript--content-of entry))))
    (if (eq kind 'assistant)
        (claude-transcript-model--assistant model entry)
      (unless (eq kind 'noop)
        (setf (claude-transcript-model-last model) nil (claude-transcript-model-in-tools model) nil))
      (list (claude-transcript-model--add
             model (list 'note uuid) 'note
             (list :entry entry :kind kind
                   :text (if (eq kind 'system) (or (alist-get 'content entry) text) text)))))))

(defun claude-transcript-model--supersede (model entry kind)
  "Mark the calls with no result as followed when ENTRY of KIND comes after them.
A user entry that is no result, or an assistant message of another id, counts:
the siblings of a call (its own message) and the results do not."
  (let ((type (alist-get 'type entry))
        (msg (alist-get 'id (alist-get 'message entry))))
    (when (or (and (equal type "user") (not (eq kind 'result)))
              (equal type "assistant"))
      (dolist (item (copy-sequence (claude-transcript-model-pending model)))
        (unless (and (equal type "assistant") msg (equal msg (cdr item)))
          (setf (claude-transcript-model-pending model)
                (delq item (claude-transcript-model-pending model)))
          (when-let* ((node (claude-transcript-model-node model (car item))))
            (claude-transcript-model--touch model node :later t)))))))

(defun claude-transcript-model--entry (model entry)
  "The nodes ENTRY makes in MODEL, in order."
  (let ((kind (claude-transcript--kind-of entry))
        (uuid (alist-get 'uuid entry)))
    (claude-transcript-model--turn model entry)
    (cond
     ((and uuid (gethash uuid (claude-transcript-model-seen model)))
      (cl-incf (claude-transcript-model-duplicates model))
      nil)
     (t
      (when uuid (puthash uuid t (claude-transcript-model-seen model)))
      (claude-transcript-model--supersede model entry kind)
      (cond
       ((claude-transcript-model--receipt-note model entry kind) nil)
       ((not kind) nil)
       ((eq kind 'result)
        (dolist (block (claude-transcript--blocks-of (claude-transcript--content-of entry) "tool_result"))
          (claude-transcript-model--add-result model block))
        nil)
       ((eq kind 'finish)
        (unless (claude-transcript-model--add-finish model entry)
          (setf (claude-transcript-model-last model) nil)
          (list (claude-transcript-model--add
                 model (list 'note (claude-transcript-model--uuid model entry)) 'note
                 (list :entry entry :kind 'finish
                       :text (claude-transcript--text-of (claude-transcript--content-of entry)))))))
       ((eq kind 'prompt) (and-let* ((node (claude-transcript-model--prompt model entry))) (list node)))
       (t (claude-transcript-model--other model entry kind)))))))

(defun claude-transcript-model-ingest (model entries)
  "Add ENTRIES to MODEL; return (NEW-NODES . DIRTY-KEYS).
NEW-NODES are the nodes made, in order.  DIRTY-KEYS are the keys of nodes made
before that changed: a result, a finish or a receipt arrived.
A MODEL of an older struct shape is left alone: the entries go into a fresh
one and the caller should draw afresh (`claude-transcript-model-stale-p')."
  (when (claude-transcript-model-stale-p model)
    (setq model (claude-transcript-model-create)))
  (setf (claude-transcript-model-dirty model) nil)
  (let ((new (mapcan (lambda (entry) (claude-transcript-model--entry model entry)) entries)))
    (cons new (seq-remove (lambda (key) (seq-find (lambda (n) (equal (claude-transcript-node-key n) key)) new))
                          (nreverse (claude-transcript-model-dirty model))))))

;;;; Reading a file

(defvar claude-transcript-model-feed-turns 30 "Turns `claude-transcript-model-feed' keeps.")

(defun claude-transcript-model-feed (model file bytes)
  "MODEL fed with what FILE gained since the last feed; the model, or a new one.
A new model starts BYTES from the end of FILE, and another when FILE changes
or shrinks.  It collects arrivals and keeps the last few turns."
  (let ((size (and file (file-attribute-size (file-attributes file)))))
    (when (claude-transcript-model-stale-p model) (setq model nil))
    (when (and file (or (null model) (not (equal file (claude-transcript-model-file model)))
                        (and size (< size (claude-transcript-model-offset model)))))
      (setq model (claude-transcript-model--make
                   :file file :offset (max 0 (- (or size 0) bytes)) :cut t :collect t)))
    (when (and model size (> size (claude-transcript-model-offset model)))
      (let (entries from)
        (with-temp-buffer
          (insert-file-contents-literally file nil (claude-transcript-model-offset model) size)
          (goto-char (point-min))
          (when (and (claude-transcript-model-cut model) (> (claude-transcript-model-offset model) 0))
            (forward-line 1))             ; the first line may be cut
          (setq from (point))
          (while (search-forward "\n" nil t)
            (when-let* ((entry (ignore-errors
                                 (json-parse-string
                                  (decode-coding-string (buffer-substring from (1- (point))) 'utf-8)
                                  :object-type 'alist))))
              (push entry entries))
            (setq from (point)))
          (cl-incf (claude-transcript-model-offset model) (1- from))
          (setf (claude-transcript-model-cut model) nil))
        (claude-transcript-model-ingest model (nreverse entries))
        (while (and (> (claude-transcript-model-turn-count model) claude-transcript-model-feed-turns)
                    (claude-transcript-model-drop-first-turn model)))))
    model))

(provide 'claude-transcript-model)
;;; claude-transcript-model.el ends here
