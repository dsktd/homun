;;; claude-compose-model.el --- The compose box as one value -*- coding: utf-8; lexical-binding: t -*-

;; SPDX-License-Identifier: Unlicense

;;; Commentary:

;; `claude-compose-model' is a plist of everything the box shows: :route (the role), :who (the
;; answer of `claude-cal who'), :queue (the bus counts), :failed (the error of a failed message),
;; :status (the manager's turn, nil when idle) and :bus (the reader of the bus, nil without a
;; bus).  The header and the label state are drawn from it and kept per signature: a redisplay
;; that finds the same model draws nothing again.  The bus is read from disk at most every
;; `claude-compose-bus-ttl' seconds, and at once after `claude-compose-touch'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'seq)

(defvar claude-compose--who)
(defvar claude-compose--info)
(declare-function claude-compose--route "claude-compose")
(declare-function claude-compose--manager-p "claude-compose")
(declare-function claude-compose--failed-any "claude-compose-queue")
(declare-function claude-compose-route-role "claude-compose")
(declare-function claude-bus-user-dir "claude-bus")
(declare-function claude-bus-user-counts "claude-bus")
(declare-function claude-bus-reader-ok-p "claude-bus")

(defvar claude-compose-bus-ttl 5 "Seconds the bus counts are kept before they are read again.")

(defvar-local claude-compose--bus-cache nil "(TIME EPOCH ROLE BUS QUEUE) of the last read of the bus.")
(defvar-local claude-compose--memos nil "Alist SLOT -> (KEY . STRING): the last drawing of each part.")
(defvar claude-compose--epoch 0 "Counts the events that move the bus counts.")

(defun claude-compose-touch ()
  "Something moved in the queue or the bus: read the bus at the next draw."
  (cl-incf claude-compose--epoch)
  (force-mode-line-update t))

(defun claude-compose--bus-read (role)
  "(BUS QUEUE) of ROLE's bus: whether its reader is up, and the counts; nil without a bus."
  (when (and (require 'claude-bus nil t) (file-directory-p (claude-bus-user-dir role)))
    (list (if (claude-bus-reader-ok-p role) 'reader 'no-reader) (claude-bus-user-counts role))))

(defun claude-compose--bus-cached (role)
  "`claude-compose--bus-read' of ROLE, from the cache while it is fresh."
  (let ((c claude-compose--bus-cache))
    (unless (and c (eql (nth 1 c) claude-compose--epoch) (eq (nth 2 c) role)
                 (< (- (float-time) (nth 0 c)) claude-compose-bus-ttl))
      (setq c (append (list (float-time) claude-compose--epoch role)
                      (claude-compose--bus-read role))
            claude-compose--bus-cache c))
    (nthcdr 3 c)))

(defun claude-compose-model ()
  "The state of this compose box as a plist."
  (let* ((role (claude-compose-route-role (claude-compose--route)))
         (bus (claude-compose--bus-cached role))
         (failed (and (claude-compose--manager-p) (claude-compose--failed-any))))
    (list :route role :who claude-compose--who :queue (nth 1 bus)
          :failed (and failed (plist-get failed :error))
          :status (bound-and-true-p claude-compose--info) :bus (nth 0 bus))))

(defun claude-compose--memo (slot key fn)
  "The string FN draws for KEY, kept in SLOT until KEY changes."
  (let ((hit (assq slot claude-compose--memos)))
    (if (and hit (equal (cadr hit) key))
        (cddr hit)
      (let ((value (funcall fn)))
        (setf (alist-get slot claude-compose--memos) (cons key value))
        value))))

(defun claude-compose--bus-label (bus queue)
  "The bus part of the label state: BUS (reader or no-reader) and the counts QUEUE."
  (when bus
    (concat
     (if (eq bus 'reader) (propertize "  bus" 'face 'shadow)
       (propertize "  bus: no reader" 'face 'warning))
     (when (> (plist-get queue :queued) 0) (format "  ◌ %d queued" (plist-get queue :queued)))
     (when (> (plist-get queue :sending) 0) (format "  … %d sending" (plist-get queue :sending)))
     (when (> (plist-get queue :failed) 0)
       (propertize (format "  ✗ %d failed" (plist-get queue :failed)) 'face 'error))
     (when (plist-get queue :paused) (propertize "  paused" 'face 'warning)))))

(defun claude-compose--state ()
  "The box's `neomoon-label-state': the bus counts and a failed message."
  (let ((m (claude-compose-model)))
    (claude-compose--memo
     'state (list (plist-get m :bus) (plist-get m :queue) (plist-get m :failed))
     (lambda ()
       (concat (claude-compose--bus-label (plist-get m :bus) (plist-get m :queue))
               (when-let* ((error (plist-get m :failed)))
                 (propertize (format "  ✗ not sent: %s" error) 'face 'error)))))))

(provide 'claude-compose-model)
;;; claude-compose-model.el ends here
