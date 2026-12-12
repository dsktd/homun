;;; nm-op.el --- Input as ops: an id, a pending record, an ack -*- lexical-binding: t -*-

;; An op is something the user asks an owner to do: `say', `interrupt',
;; `approve', `deny', `rewind' (design/session-shim).  It has an id the owner acts on
;; once, and its record lives in the document ui/ops, a list kept in a file
;; (P1: UI state is state).  The record is written, and the file with it,
;; BEFORE the op goes to the socket, so a daemon killed in the middle of a
;; send loses no text.  Nothing is optimistic: a sent message is a pending
;; record, drawn as pending; it leaves ui/ops on the owner's ack, and the
;; user block arrives as a delta.
;;
;; Records: (id role op text|permission... state at [error] [late]).  State is
;; `pending' (sent or to send) or `failed' (the owner refused, or the link
;; dropped under an op that must not be sent late); a failure carries its
;; error, which is drawn (P4: nothing silent), "input disabled" included.
;; An op with no ack after `nm-op-ack-wait' seconds is marked `late' and
;; passed to `nm-op-signal-hook'.
;;
;; The double-send rule: a `say' is sent again, with the SAME id, when the
;; link comes back or the editor starts and its ack never arrived; the owner
;; answers a seen id again without acting, so the text arrives once.  An
;; interrupt, an approval or a denial is never sent late (a stale one could
;; stop another turn or answer another prompt): it fails visibly, and the
;; user presses again.  A refused op never acted, so `nm-op-retry' gives it a
;; new id.

;;; Code:

(require 'cl-lib)
(require 'nm-paths)
(require 'nm-sched)
(require 'nm-state)
(require 'nm-shim)

(defcustom nm-op-ack-wait 5 "Seconds without an ack before an op is late."
  :type 'number :group 'nm)
(defcustom nm-op-device "host" "The device a say op names as its sender."
  :type 'string :group 'nm)

(defvar nm-op-signal-hook nil
  "Functions called with (KIND OP) when an op is `late' or `failed' (P3, P4).")

(defconst nm-op--wire '(op id text permission message updated_input device agent block)
  "The fields of a record that go to the owner.")

(defvar nm-op--inflight (make-hash-table :test #'equal) "Ids sent, awaiting their ack.")
(defvar nm-op--watched (make-hash-table :test #'equal) "Roles whose link is watched.")
(defvar nm-op--serial 0 "Ops made in this run.")
(defvar nm-op--boot (format "%x%04x" (floor (float-time)) (random 65536))
  "Makes an id differ from every id of an earlier run.")

(defun nm-op-list (&optional role)
  "The records of ui/ops, those of ROLE when given."
  (seq-filter (lambda (r) (or (null role) (equal (alist-get 'role r) role))) (nm-get "ui/ops")))

(defun nm-op--edit (id fn)
  "Replace the record ID by FN of it (drop it when FN gives nil), and flush."
  (nm-ui-set "ops" (delq nil (mapcar (lambda (r) (if (equal (alist-get 'id r) id) (funcall fn r) r))
                                     (nm-get "ui/ops")))))

(defun nm-op--field (rec key value)
  "The record REC with KEY set to VALUE."
  (cons (cons key value) (assq-delete-all key (copy-sequence rec))))

(defvar nm-op--accepted (make-hash-table :test #'equal)
  "Functions to call when the owner accepts an op, by id (not kept past this run).")

(defun nm-op--done (id ok err)
  "The owner answered op ID with OK, or the transport failed with ERR."
  (remhash id nm-op--inflight)
  (let ((fn (gethash id nm-op--accepted)))
    (when (or ok err) (remhash id nm-op--accepted))
    (when (and ok fn) (funcall fn)))
  (nm-sched-cancel (list 'nm-op id))
  (nm-op--edit id (lambda (rec)
                    (cond (ok nil)
                          ((and (equal (alist-get 'op rec) "say")
                                (member err '("disconnected" "not connected")))
                           (nm-op--field (nm-op--field rec 'late nil) 'error err))
                          (t (let ((new (nm-op--field (nm-op--field rec 'state 'failed) 'error
                                                      (or err "refused"))))
                               (run-hook-with-args 'nm-op-signal-hook 'failed new)
                               new))))))

(defun nm-op--late (id)
  "Mark op ID late when its ack has not come."
  (when (gethash id nm-op--inflight)
    (nm-op--edit id (lambda (rec)
                      (run-hook-with-args 'nm-op-signal-hook 'late rec)
                      (nm-op--field rec 'late t)))))

(defun nm-op--transmit (rec)
  "Send the pending record REC to its owner unless it is in flight."
  (let ((id (alist-get 'id rec)))
    (unless (gethash id nm-op--inflight)
      (puthash id t nm-op--inflight)
      (nm-defer (lambda () (nm-op--late id)) nm-op-ack-wait (list 'nm-op id))
      (nm-shim-send (alist-get 'role rec)
                    (seq-filter (lambda (c) (memq (car c) nm-op--wire)) rec)
                    (lambda (ok err) (nm-op--done id ok err))))))

(defun nm-op-resume (role)
  "Send again the pending says of ROLE that no ack answered (same ids)."
  (dolist (rec (nm-op-list role))
    (when (and (eq (alist-get 'state rec) 'pending) (equal (alist-get 'op rec) "say"))
      (nm-op--transmit rec))))

(defun nm-op--watch (role)
  "Resume the pending says of ROLE each time its link is live."
  (unless (gethash role nm-op--watched)
    (puthash role t nm-op--watched)
    (nm-subscribe (list (concat "ui/shim/" role))
                  (lambda (_) (when (eq (nm-get (concat "ui/shim/" role) 'state) 'live)
                                (nm-op-resume role))))))

(defun nm-op-send (role op &optional on-accept)
  "Make OP, an alist such as ((op . \"say\") (text . \"hi\")), for ROLE; its id.
The record is in ui/ops, and in its file, before the op is sent.
ON-ACCEPT, a function of no arguments, runs when the owner accepts it."
  (let* ((id (format "o%s-%d" nm-op--boot (cl-incf nm-op--serial)))
         (rec `((id . ,id) (role . ,role) ,@op (state . pending) (at . ,(float-time)))))
    (when (equal (alist-get 'op op) "say")
      (setq rec (nm-op--field rec 'device nm-op-device)))
    (nm-op--watch role)
    (when on-accept (puthash id on-accept nm-op--accepted))
    (nm-ui-set "ops" (append (nm-get "ui/ops") (list rec)))
    (nm-op--transmit rec)
    id))

(defun nm-op-say (role text) "Say TEXT to ROLE's session as the user." (nm-op-send role `((op . "say") (text . ,text))))
(defun nm-op-interrupt (role) "Interrupt ROLE's turn." (nm-op-send role '((op . "interrupt"))))
(defun nm-op-background (role) "Move ROLE's running foreground commands to the background." (nm-op-send role '((op . "background"))))
(defun nm-op-approve (role permission &optional updated)
  "Allow PERMISSION of ROLE, with UPDATED as the changed input."
  (nm-op-send role `((op . "approve") (permission . ,permission)
                     ,@(and updated `((updated_input . ,updated))))))
(defun nm-op-deny (role permission &optional message)
  "Deny PERMISSION of ROLE, telling the agent MESSAGE."
  (nm-op-send role `((op . "deny") (permission . ,permission) ,@(and message `((message . ,message))))))

(defvar nm-detail-send-function)

(defun nm-op-agent (op role id text)
  "Stop or message agent ID of ROLE's session (OP: `stop' or `message').
This is the board detail's send function.
A stop is the shim's `stop' op for that agent; a message is a say to the
session that names the agent."
  (pcase op
    ('message (nm-op-say role (format "[to agent %s] %s" id text)))
    (_ (nm-op-send role `((op . "stop") (agent . ,id))))))

(setq nm-detail-send-function #'nm-op-agent)

(defun nm-op-discard (id)
  "Drop the record ID: a failed message the user gives up on."
  (nm-op--edit id #'ignore))

(defun nm-op-retry (id)
  "Send the failed record ID again as a new op.
It never acted, so a new id is safe."
  (let ((rec (seq-find (lambda (r) (and (equal (alist-get 'id r) id) (eq (alist-get 'state r) 'failed)))
                       (nm-get "ui/ops"))))
    (when rec
      (nm-op-discard id)
      (nm-op-send (alist-get 'role rec) (seq-filter (lambda (c) (memq (car c) '(op text permission message updated_input agent block)))
                                                    rec)))))

(defun nm-op-restore ()
  "Load ui/ops from its file; what was in flight is sent again.
A say goes again with its id; any other op has failed (it must not run late)."
  (nm-state-persist "ui/ops" (nm-ui-file "ops"))
  (nm-ui-set "ops" (mapcar (lambda (rec)
                             (cond ((not (eq (alist-get 'state rec) 'pending)) rec)
                                   ((equal (alist-get 'op rec) "say") (nm-op--field rec 'late nil))
                                   (t (nm-op--field (nm-op--field rec 'state 'failed)
                                                    'error "not acknowledged before the editor stopped"))))
                           (nm-get "ui/ops")))
  (dolist (rec (nm-get "ui/ops")) (nm-op--watch (alist-get 'role rec))))

(provide 'nm-op)
;;; nm-op.el ends here
