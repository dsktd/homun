;;; claude-board-queue.el --- The work queue: the tracker's NEXT entries and their keys -*- coding: utf-8; lexical-binding: t -*-

;; SPDX-License-Identifier: Unlicense

;;; Commentary:

;; A queued item is a prepared agent: a tracker entry in state NEXT with :AGENT: (type), :BRIEF:
;; (the brief or the path of its file, ~/claude/briefs/ID.md) and optional :MODEL:, in its ORDER
;; property (`tracker next' reads the same order: the first is launched by the manager when a
;; slot frees).  The Next view (neomoon-next.el) shows them, with the other owners' NEXT
;; entries.  The entries are read when the tracker file changes (file-notify, then an idle
;; timer), never at a redraw; news runs
;; `claude-board-queue-changed-hook'.  On a line carrying an entry (text property
;; `claude-board-queue'): M-k / M-j (also M-<up> / M-<down>) move it, P opens its brief in the
;; stage (made from the entry when new), S marks it go-now (top, flagged: the governor alarms at
;; once), x drops it after a confirm, RET opens it in tracker.org.

;;; Code:

(require 'cl-lib)
(require 'filenotify)
(require 'seq)
(require 'subr-x)
(require 'claude-tracker)
(require 'neomoon-sched)

(declare-function claude-task-detail-file "claude-task-detail")
(declare-function neomoon-layout-detail-open "neomoon-layout")
(declare-function org-find-property "org")
(declare-function org-fold-show-entry "org-fold")

(defvar claude-board-queue--entries nil "The tracker entries as last read, a list of plists.")
(defvar claude-board-queue--watch nil "The file-notify descriptor on the tracker file's directory.")
(defvar claude-board-queue-delay 0.5 "Idle seconds after a change of the tracker file before it is read.")
(defvar claude-board-queue-changed-hook nil "Run after the entries changed.")

(defun claude-board-queue--file ()
  (require 'claude-task-detail)
  (claude-task-detail-file))

(defun claude-board-queue--read ()
  "Read the tracker file into the cache; non-nil when the entries changed."
  (let ((entries (ignore-errors (append (claude-tracker-list (claude-board-queue--file) "all") nil))))
    (unless (equal entries claude-board-queue--entries)
      (setq claude-board-queue--entries entries)
      t)))

(defun claude-board-queue--changed ()
  "Read the file and run `claude-board-queue-changed-hook' when it brought news."
  (when (claude-board-queue--read)
    (run-hooks 'claude-board-queue-changed-hook)))

(defun claude-board-queue--soon ()
  (neomoon-sched-after-idle claude-board-queue-delay #'claude-board-queue--changed
                            'board-queue))

(defun claude-board-queue-watch ()
  "Keep the cache current: read the file once, then again at each change."
  (unless claude-board-queue--watch
    (let* ((file (claude-board-queue--file))
           (dir (file-name-directory file)))
      (when (file-directory-p dir)
        (setq claude-board-queue--watch
              (file-notify-add-watch
               dir '(change)
               (lambda (event)
                 (when (string-prefix-p (file-name-nondirectory file)
                                        (file-name-nondirectory (nth 2 event)))
                   (claude-board-queue--soon)))))
        (claude-board-queue--soon)))))

(defun claude-board-queue-next (entries)
  "The NEXT entries of ENTRIES, in queue order."
  (sort (seq-filter (lambda (e) (equal (plist-get e :state) "NEXT")) entries)
        #'claude-tracker--queue-before-p))

;;;; Commands

(defvar claude-board-queue-map (make-sparse-keymap) "Keys of a line carrying an entry.")
(defvar claude-board-queue-default-agent "implementer" "The agent type a prepared entry gets.")
(defvar claude-board-queue-brief-dir "~/claude/briefs/" "Where an entry's brief file lives: ID.md.")

(defun claude-board-queue-item-at ()
  "The tracker entry of the line at point, or nil."
  (get-text-property (if (and (eolp) (not (bolp))) (1- (point)) (point)) 'claude-board-queue))

(defun claude-board-queue--item-or-error ()
  (or (claude-board-queue-item-at) (user-error "Not on a queue entry")))

(defun claude-board-queue--goto (id)
  "Put point on the line of entry ID, when it is shown."
  (when-let* ((hit (save-excursion
                     (goto-char (point-min))
                     (text-property-search-forward
                      'claude-board-queue id
                      (lambda (want entry) (eql want (plist-get entry :id)))))))
    (goto-char (prop-match-beginning hit))))

(defun claude-board-queue--apply (id function)
  "Call FUNCTION, read the file again, redraw and keep point on entry ID."
  (funcall function)
  (claude-board-queue--read)
  (run-hooks 'claude-board-queue-changed-hook)
  (claude-board-queue--goto id))

(defun claude-board-queue--move (where)
  (let* ((entry (claude-board-queue--item-or-error))
         (id (plist-get entry :id)))
    (unless (equal (plist-get entry :state) "NEXT") (user-error "Only NEXT entries are ordered"))
    (claude-board-queue--apply id (lambda () (claude-tracker-move (claude-board-queue--file) id where)))))

(defun claude-board-queue-move-up () "Move the NEXT entry at point up." (interactive) (claude-board-queue--move "up"))
(defun claude-board-queue-move-down () "Move the NEXT entry at point down." (interactive) (claude-board-queue--move "down"))

(defun claude-board-queue-brief-file (id)
  (expand-file-name (format "%s.md" id) claude-board-queue-brief-dir))

(defun claude-board-queue--prepare (entry)
  "Make ENTRY a prepared agent and return its brief file.
The file is a template from the entry when new; :AGENT: and :BRIEF: are set."
  (let* ((file (claude-board-queue--file))
         (id (plist-get entry :id))
         (brief (claude-board-queue-brief-file id)))
    (unless (file-exists-p brief)
      (make-directory (file-name-directory brief) t)
      (let ((body (string-trim (or (plist-get (claude-tracker-show file id) :body) ""))))
        (with-temp-file brief
          (insert (format "task: %d\n\n# %s\n\nRepo: %s\n\n%s\n\n" id (plist-get entry :title)
                          (plist-get entry :repo) body)))))
    (unless (stringp (plist-get entry :agent))
      (claude-tracker-set file id "AGENT" claude-board-queue-default-agent))
    (claude-tracker-set file id "BRIEF" brief)
    brief))

(defun claude-board-queue-prepare ()
  "Open the brief of the queued agent at point for editing in the stage.
The brief is made from the entry when new, the agent type and brief set to
defaults."
  (interactive)
  (let* ((entry (claude-board-queue--item-or-error)) (id (plist-get entry :id)))
    (unless (equal (plist-get entry :state) "NEXT") (user-error "Only queued agents"))
    (let ((brief (claude-board-queue--prepare entry)))
      (claude-board-queue--apply id #'ignore)
      (neomoon-layout-detail-open (find-file-noselect brief)))))

(defalias 'claude-board-queue-promote #'claude-board-queue-prepare)

(defun claude-board-queue-go ()
  "Mark the queued agent at point go now: top of the queue, alarmed at once."
  (interactive)
  (let ((entry (claude-board-queue--item-or-error)))
    (unless (equal (plist-get entry :state) "NEXT") (user-error "Only queued agents"))
    (claude-board-queue--apply (plist-get entry :id)
                               (lambda () (claude-tracker-go (claude-board-queue--file) (plist-get entry :id))))))

(defun claude-board-queue-drop ()
  "Drop the entry at point, after a confirm."
  (interactive)
  (let* ((entry (claude-board-queue--item-or-error)) (id (plist-get entry :id)))
    (when (yes-or-no-p (format "Drop #%d %s? " id (plist-get entry :title)))
      (claude-board-queue--apply id (lambda () (claude-tracker-state (claude-board-queue--file) id "DROP"))))))

(defun claude-board-queue-open ()
  "Open the entry at point in tracker.org, in the stage."
  (interactive)
  (let* ((id (plist-get (claude-board-queue--item-or-error) :id))
         (buffer (find-file-noselect (claude-board-queue--file))))
    (neomoon-layout-detail-open buffer)
    (with-current-buffer buffer
      (when-let* ((pos (org-find-property "ID" (number-to-string id))))
        (widen) (goto-char pos) (org-fold-show-entry)))))

(dolist (binding '(("RET" . claude-board-queue-open)
                   ("M-<up>" . claude-board-queue-move-up) ("M-<down>" . claude-board-queue-move-down)
                   ("M-k" . claude-board-queue-move-up) ("M-j" . claude-board-queue-move-down)
                   ("P" . claude-board-queue-prepare) ("S" . claude-board-queue-go)
                   ("x" . claude-board-queue-drop)))
  (define-key claude-board-queue-map (kbd (car binding)) (cdr binding)))

(provide 'claude-board-queue)
;;; claude-board-queue.el ends here
