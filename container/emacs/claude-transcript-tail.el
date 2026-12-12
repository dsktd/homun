;;; claude-transcript-tail.el --- The live tail of the node transcript -*- coding: utf-8; lexical-binding: t -*-

;; SPDX-License-Identifier: Unlicense

;;; Commentary:

;; The nodes after the entries of a transcript: the plan
;; card (`plan'), the reply being written (`stream') and the messages of the outbox
;; (`(outbox ID)'), in that order.  `claude-transcript-tail-sync' compares them with what the buffer
;; shows: a node that is new enters before the next one shown, one that is gone is removed, the others
;; are updated in place, which changes nothing when their signature did not change.  A delta of
;; the stream is one such update.  The spinner is not a signature: it only sets `display' on the
;; pending ticks of the outbox.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'neomoon-view)
(require 'neomoon-apps)
(require 'claude-transcript-faces)
(require 'claude-transcript-stream)

(defvar claude-transcript-view--model)
(defvar claude-transcript--speaker)
(declare-function claude-transcript-speaker "claude-transcript")
(defvar claude-transcript--code-memo)
(defvar claude-transcript--printing)
(defvar claude-transcript--own-message)
(defvar claude-transcript--widget-refs)
(defvar claude-transcript--widget-blocks)
(defvar claude-transcript--widget-lines)
(defvar claude-transcript-view--split)
(declare-function claude-transcript-view--draw-rest "claude-transcript-view")
(declare-function claude-transcript-view--rest-of "claude-transcript-view")
(declare-function claude-transcript--decorate "claude-transcript-faces")
(defvar claude-transcript--widget-message)
(defvar claude-compose--outbox)
(defvar claude-transcript-plan-hide-after)
(declare-function claude-transcript--main-buffer-p "claude-transcript-status")
(declare-function claude-transcript--decorating "claude-transcript-faces")
(declare-function claude-transcript--fmt-tool "claude-transcript-tools")
(defvar claude-transcript--printing)
(declare-function claude-transcript-view--heading "claude-transcript-view")
(declare-function claude-transcript-view--note "claude-transcript-view")
(declare-function claude-transcript-model-in-tools "claude-transcript-model")
(declare-function claude-transcript--tick "claude-transcript")
(declare-function claude-transcript--item-state "claude-transcript")
(declare-function claude-transcript--logged-item "claude-transcript")
(declare-function claude-transcript--retry-button "claude-transcript")
(declare-function claude-transcript--spin-region "claude-transcript")
(declare-function claude-transcript--pasted-split "claude-transcript-read")
(declare-function claude-transcript--pasted-prose "claude-transcript-read")
(declare-function claude-transcript--fmt-time "claude-transcript-faces")
(declare-function claude-transcript--plan-heading "claude-transcript")
(declare-function claude-transcript--plan-body "claude-transcript")
(declare-function claude-transcript-plan-read "claude-transcript")
(declare-function claude-transcript-plan-active-p "claude-transcript")
(defun claude-transcript-tail-strip (text)
  "TEXT as the apps rewrite it before it is drawn (point `text-strip')."
  (dolist (fn (neomoon-apps-fns 'text-strip) text) (setq text (funcall fn text))))
(declare-function claude-transcript-view--message "claude-transcript-view")
(declare-function claude-transcript-view--pastes "claude-transcript-view")
(declare-function claude-transcript-view--redraw "claude-transcript-view")
(declare-function claude-transcript-model-last "claude-transcript-model")
(declare-function claude-transcript-model-node "claude-transcript-model")
(declare-function claude-transcript-model-nodes "claude-transcript-model")
(declare-function claude-transcript-node-kind "claude-transcript-model")
(declare-function claude-transcript-node-key "claude-transcript-model")
(declare-function claude-transcript-node-data "claude-transcript-model")
(declare-function neomoon-key-hint "homun-key")
(declare-function widgetry-spinner-frame "widgetry")
(defvar claude-transcript--pending-map)

(defvar-local claude-transcript-tail--plan nil "The plan the card shows, or nil.")
(defvar-local claude-transcript-tail--ticked nil "Keys of the prompts drawn with an outbox item's tick.")

(defun claude-transcript-tail-key-p (key)
  "Non-nil when KEY is a node of the tail."
  (or (memq key '(plan stream)) (eq (car-safe key) 'outbox)))

(defun claude-transcript-tail--have ()
  "The keys of the tail nodes shown, in order."
  (seq-filter #'claude-transcript-tail-key-p (mapcar #'car (last neomoon-view--last 50))))

(defun claude-transcript-tail-start ()
  "Where the tail starts in the buffer, or nil without one."
  (when-let* ((key (car (claude-transcript-tail--have))))
    (car (neomoon-view-region key))))

;;;; The nodes

(defun claude-transcript-tail--items ()
  "The outbox items not yet in the session, when this is the main transcript."
  (and (bound-and-true-p claude-compose--outbox)
       (claude-transcript--main-buffer-p)
       (seq-remove (lambda (m) (plist-get m :seen)) claude-compose--outbox)))

(defun claude-transcript-tail--named-p ()
  "Whether a reply drawn now starts under a name row."
  (not (eq (claude-transcript-model-last claude-transcript-view--model) 'claude)))

(defun claude-transcript-tail-nodes ()
  "The neomoon-view nodes (KEY SIGNATURE DATA) of the tail."
  (let (nodes)
    (when-let* ((plan claude-transcript-tail--plan))
      (push (list 'plan (list (plist-get plan :title) (plist-get plan :steps))
                  (list :printer #'claude-transcript-tail--print-plan :plan plan))
            nodes))
    (when (and (claude-transcript-stream--buffer-p)
               (not (eq claude-transcript-stream--state 'idle))
               (not (and (string-empty-p claude-transcript-stream--text)
                         (string-empty-p claude-transcript-stream--tool))))
      (let* ((text claude-transcript-stream--text)
             (text (substring text (max 0 (- (length text) claude-transcript-stream-chars))))
             (segments (claude-transcript-stream-segments text claude-transcript-stream--tool))
             (named (claude-transcript-tail--named-p))
             (in-tools (claude-transcript-model-in-tools claude-transcript-view--model)))
        (push (list 'stream (list segments named in-tools claude-transcript--speaker
                                  claude-transcript-stream--tool-input
                                  (eq claude-transcript-stream--state 'streaming)
                                  (and claude-transcript-stream--tool-started t))
                    (list :printer #'claude-transcript-tail--print-stream
                          :draw-over #'claude-transcript-tail--patch-stream :segments segments
                          :named named :in-tools in-tools
                          :input claude-transcript-stream--tool-input
                          :started claude-transcript-stream--tool-started))
              nodes)))
    (dolist (m (claude-transcript-tail--items))
      (push (list (list 'outbox (plist-get m :id))
                  (list (claude-transcript--item-state m) (plist-get m :error) (plist-get m :text)
                        (plist-get m :time))
                  (list :printer #'claude-transcript-tail--print-outbox :item m))
            nodes))
    (nreverse nodes)))

;;;; Printers

(defun claude-transcript-tail--print-plan (data)
  "Insert the plan card of DATA."
  (let ((plan (plist-get data :plan)))
    (insert (claude-transcript--plan-heading plan) "\n" (claude-transcript--plan-body plan))))

(defvar-local claude-transcript-tail--span nil
  "(DATA . SPAN) of the stream node drawn last: DATA is its printer data, SPAN the
last part of its reply text (`claude-transcript-view--draw-rest').")

(defun claude-transcript-tail--patch-stream (old new start end)
  "Draw NEW over OLD, the stream node between START and END, by redrawing only the
last part of the reply when NEW only appends text to it.  Non-nil when it did."
  (pcase-let ((`(,data . ,span) claude-transcript-tail--span))
    (when (and data (eq data (nth 2 old)) (null claude-transcript--widget-message)
               (equal (cdr (nth 1 old)) (cdr (nth 1 new))))
      (let* ((ts (plist-get span :start)) (te (plist-get span :end))
             (olds (car (nth 1 old))) (news (car (nth 1 new)))
             (was (car (last olds))) (now (car (last news)))
             (rest-was (and (eq (car was) 'text) (claude-transcript-view--rest-of (cdr was))))
             (rest-now (and (eq (car now) 'text) (claude-transcript-view--rest-of (cdr now))))
             (offset (plist-get span :offset)))
        (when (and rest-was rest-now (eq (marker-buffer ts) (current-buffer))
                   (<= start ts te end)
                   ;; Points inside the text to go are kept by the slow path
                   (not (seq-some (lambda (p) (and (< ts p) (<= p te)))
                                  (cons (point)
                                        (mapcan (lambda (w) (list (window-point w) (window-start w)))
                                                (get-buffer-window-list (current-buffer) nil t)))))
                   (= (length olds) (length news))
                   (equal (butlast olds) (butlast news))
                   (string-prefix-p rest-was rest-now)
                   (<= offset (length rest-was))
                   (null (cdr (claude-transcript-stream-split-open (cdr now))))
                   (not (string-match-p "^[ \t]*```more" (substring rest-now offset))))
          (let ((inhibit-read-only t)
                (claude-transcript--code-memo claude-transcript-stream--memo)
                (claude-transcript--printing (nth 5 (nth 1 new)))
                (claude-transcript--own-message t)
                (claude-transcript--widget-refs nil)
                (claude-transcript--widget-blocks (plist-get span :blocks))
                (claude-transcript--widget-lines (plist-get span :lines))
                (key (car old)) from)
            (neomoon-view--forget ts te)
            (delete-region ts te)
            (goto-char ts)
            (setq from (point))
            (let ((fresh (claude-transcript-view--draw-rest rest-now offset)))
              (claude-transcript--decorate from (point) 'claude)
              (add-text-properties from (point) `(claude-transcript-streaming t neomoon-view-key ,key))
              (set-marker ts nil) (set-marker te nil)
              (setq claude-transcript-tail--span (cons (nth 2 new) fresh)))
            t))))))

(defun claude-transcript-tail--print-stream (data)
  "Insert the reply being written, as the finished message will draw it.
Thinking and a running tool are the compact rows of the settled view; a name row
comes with reply text only, where the settled view puts one."
  (let ((start (point)) (named (plist-get data :named)) (in-tools (plist-get data :in-tools))
        (claude-transcript--code-memo claude-transcript-stream--memo))
    (setq claude-transcript-tail--span nil)
    (dolist (segment (plist-get data :segments))
      (pcase (car segment)
        ('text
         (when named (insert "\n"))
         (pcase-let ((`(,head . ,open) (claude-transcript-stream-split-open (cdr segment)))
                     (claude-transcript--printing (eq claude-transcript-stream--state 'streaming)))
           (let ((claude-transcript-view--split t))
             (claude-transcript--decorating 'claude
               (claude-transcript-view--message
                (claude-transcript-speaker)
                'claude-transcript-claude-name 'claude-transcript-claude-header
                (claude-transcript--fmt-time (format-time-string "%FT%TZ" nil t))
                (claude-transcript-tail-strip head) t nil nil named))
             ;; The last part of a last text segment is what a pure append redraws alone
             (when (and (consp claude-transcript-view--split) (not open)
                        (eq segment (car (last (plist-get data :segments)))))
               (setq claude-transcript-tail--span (cons data claude-transcript-view--split))))
           (when open
             (claude-transcript--decorating 'claude
               (claude-transcript-view--heading (claude-transcript-stream-draw-row open)))))
         (setq named nil in-tools nil))
        (kind
         (unless in-tools (insert "\n"))
         (cond
          ((and (eq kind 'think) (eq segment (car (last (plist-get data :segments))))
                claude-transcript-stream-thinking-function
                (funcall claude-transcript-stream-thinking-function))
           (insert (propertize " \n" 'claude-transcript-thinking t)))
          ((eq kind 'think)
           (claude-transcript-view--note "Thinking" 'claude-transcript-note (cdr segment) 'note nil))
          (t (claude-transcript--decorating 'tool
               (claude-transcript-view--heading
                (claude-transcript-stream-tool-row (cdr segment) (or (plist-get data :input) "")
                                                   (plist-get data :started))))))
         (setq named t in-tools t))))
    (add-text-properties start (point) '(claude-transcript-streaming t))))

(defun claude-transcript-tail--print-outbox (data)
  "Insert the outbox item of DATA as the user's message with its tick."
  (let* ((m (plist-get data :item)) (start (point))
         (parts (claude-transcript--pasted-split (plist-get m :text)))
         (claude-transcript--widget-message nil))
    (insert "\n")
    (claude-transcript--decorating 'you
      (claude-transcript-view--message
       "You" 'claude-transcript-you-name 'claude-transcript-you-header
       (format-time-string "%H:%M" (plist-get m :time))
       (claude-transcript--pasted-prose parts) t 'claude-transcript-you-prompt
       (claude-transcript--tick (claude-transcript--item-state m) (plist-get m :error)) t)
      (claude-transcript-view--pastes parts)
      (when (eq (plist-get m :state) 'failed)
        (insert (claude-transcript--retry-button
                 (propertize (format "✗ %s  (%sretry, %sdrop)\n" (plist-get m :error)
                                     (neomoon-key-hint "C-c C-r ") (neomoon-key-hint "C-c C-d "))
                             'face 'error 'claude-compose-id (plist-get m :id))))))
    (put-text-property start (point) 'claude-compose-id (plist-get m :id))
    (when (memq (plist-get m :state) '(pending held))
      (put-text-property start (point) 'keymap claude-transcript--pending-map))))

(defun claude-transcript-tail-outbox-string (items)
  "The text of the outbox ITEMS as the transcript draws them, without a buffer."
  (with-temp-buffer
    (dolist (m items)
      (claude-transcript-tail--print-outbox (list :item m)))
    (buffer-string)))

;;;; Sync

(defun claude-transcript-tail-plan-refresh ()
  "Read the plan file into the card of this buffer."
  (setq claude-transcript-tail--plan
        (and (claude-transcript--main-buffer-p)
             (let ((plan (claude-transcript-plan-read)))
               (and plan (claude-transcript-plan-active-p plan) plan)))))

(defun claude-transcript-tail--ticks ()
  "Draw again the prompts whose tick follows an outbox item, now or a moment ago."
  (when (or claude-transcript-tail--ticked (bound-and-true-p claude-compose--outbox))
    (let ((now nil) (turns 0))
      (catch 'done
        (dolist (node (claude-transcript-model-nodes claude-transcript-view--model))
          (when (eq (claude-transcript-node-kind node) 'prompt)
            (when (> (cl-incf turns) 30) (throw 'done nil))
            (when (claude-transcript--logged-item (plist-get (claude-transcript-node-data node) :text))
              (push (claude-transcript-node-key node) now)))))
      (dolist (key (cl-union now claude-transcript-tail--ticked :test #'equal))
        (when-let* ((node (claude-transcript-model-node claude-transcript-view--model key)))
          (claude-transcript-view--redraw node)))
      (setq claude-transcript-tail--ticked now))))

(defun claude-transcript-tail-sync ()
  "Make the tail of the current node transcript what the state says."
  (when (and (claude-transcript-buffer-p) neomoon-view--ewoc claude-transcript-view--model)
    (let ((want (claude-transcript-tail-nodes)) next)
      (dolist (key (claude-transcript-tail--have))
        (unless (assoc key want) (neomoon-view-remove key)))
      (dolist (node (reverse want))
        (if (neomoon-view--node (car node))
            (neomoon-view-update node)
          (neomoon-view-enter (list node) next))
        (setq next (car node)))
      (claude-transcript-tail--ticks))))

;;;; The spinner

(defun claude-transcript-tail-spin ()
  "Show the spinner frame on the pending ticks of the outbox; no signature changes."
  (when-let* ((key (seq-find (lambda (k) (eq (car-safe k) 'outbox)) (claude-transcript-tail--have)))
              (region (neomoon-view-region key)))
    (with-silent-modifications
      (claude-transcript--spin-region (widgetry-spinner-frame) (car region) (point-max)))))

(provide 'claude-transcript-tail)
;;; claude-transcript-tail.el ends here
