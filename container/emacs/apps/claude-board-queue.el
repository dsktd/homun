;;; claude-board-queue.el --- The board's work queue: NEXT, DONE TODAY -*- coding: utf-8; lexical-binding: t -*-

;; SPDX-License-Identifier: Unlicense

;;; Commentary:

;; A queued item is a prepared agent: a tracker entry in state NEXT with :AGENT: (type), :BRIEF:
;; (the brief or the path of its file, ~/claude/briefs/ID.md) and optional :MODEL:.  The board's
;; table shows them as the rows of running agents (same columns and wisp colour), greyed, with the
;; status `queued N', under a QUEUED divider, in their ORDER property (`tracker next' reads the
;; same order: the first is launched by the manager when a slot frees).  Below the table:
;;   DONE TODAY        entries closed today, folded
;; The entries are read when the tracker file changes (file-notify, then an idle timer), never at a
;; redraw.  On a queue line or queued row: M-k / M-j (also M-<up> / M-<down>) move a queued agent,
;; P opens a queued agent's brief in the stage (made from the entry when new), S marks a
;; queued agent go-now (top, flagged: the governor alarms at once), x drops, r reopens a done or
;; dropped entry, RET opens the entry in tracker.org, TAB folds the section.

;;; Code:

(require 'cl-lib)
(require 'filenotify)
(require 'seq)
(require 'subr-x)
(require 'claude-tracker)
(require 'claude-agent)
(require 'neomoon-sched)

(declare-function claude-task-detail-file "claude-task-detail")
(declare-function claude-board--refresh "claude-board")
(declare-function claude-board--task-cell "claude-board")
(declare-function neomoon-layout-detail-open "neomoon-layout")

(defface claude-board-queue-heading '((t :inherit (header-line bold) :extend t))
  "The heading line of a section of the queue." :group 'claude)

(defvar claude-board-queue--entries nil "The tracker entries as last read, a list of plists.")
(defvar claude-board-queue--watch nil "The file-notify descriptor on the tracker file's directory.")
(defvar claude-board-queue--open nil "The folded sections that are open: `done'.")
(defvar claude-board-queue-delay 0.5 "Idle seconds after a change of the tracker file before it is read.")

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
  "Read the file and redraw the boards when it brought news."
  (when (claude-board-queue--read)
    (dolist (buffer (buffer-list))
      (when (eq (buffer-local-value 'major-mode buffer) 'claude-board-mode)
        (claude-board--refresh buffer)))))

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

;;;; Sections

(defun claude-board-queue--state (entry) (plist-get entry :state))

(defun claude-board-queue--today-p (entry)
  (let ((closed (plist-get entry :closed)))
    (and (stringp closed) (string-prefix-p (format-time-string "[%Y-%m-%d") closed))))

(defun claude-board-queue-sections (entries &optional shown)
  "ENTRIES as ((SECTION . ITEMS)...): next and done.
Only the sections in SHOWN (default both) are computed."
  (let* ((shown (or shown '(next)))
         (in (lambda (state) (seq-filter (lambda (e) (equal (claude-board-queue--state e) state)) entries))))
    (delq nil
          (list (and (memq 'next shown)
                     (cons 'next (sort (funcall in "NEXT") #'claude-tracker--queue-before-p)))
                (and (memq 'done shown)
                     (cons 'done (seq-filter #'claude-board-queue--today-p
                                             (append (funcall in "DONE") (funcall in "DROP")))))))))

(defconst claude-board-queue--titles
  '((next . "NEXT") (done . "DONE TODAY")))

(defvar claude-board-queue-map (make-sparse-keymap) "Keys of a queue line.")

(defun claude-board-queue--item (entry)
  "One line for ENTRY; it carries the entry."
  (let ((line (format "  #%-4d %s%s\n"
                      (plist-get entry :id)
                      (plist-get entry :title)
                      (propertize (format "  %s" (plist-get entry :repo)) 'face 'shadow))))
    (propertize line 'claude-board-queue entry 'keymap claude-board-queue-map)))

;;;; Queued agents: the NEXT entries as greyed rows of the board's table

(defvar claude-board-queue-default-agent "implementer" "The agent type a prepared entry gets.")
(defvar claude-board-queue-brief-dir "~/claude/briefs/" "Where an entry's brief file lives: ID.md.")

(defun claude-board-queue--task (entry rank)
  "The board row (a task plist of kind `queued') of NEXT ENTRY at place RANK."
  (let ((agent (plist-get entry :agent)) (model (plist-get entry :model)))
    (list :kind 'queued :id (format "queued-%s" (plist-get entry :id)) :entry entry :rank rank
          :desc (format "#%d %s" (plist-get entry :id) (plist-get entry :title))
          :type (if (stringp agent) agent claude-board-queue-default-agent)
          :model (and (stringp model) model) :where (plist-get entry :repo) :depth 1
          :go (eq (plist-get entry :go) t))))

(defun claude-board-queue-rows ()
  "A divider and one row per NEXT entry, for the board's `board-queued-rows'."
  (when-let* ((next (alist-get 'next (claude-board-queue-sections claude-board-queue--entries '(next)))))
    (let ((rank 0))
      (cons (list :kind 'container :running t :desc (format "QUEUED (%d)" (length next)))
            (mapcar (lambda (entry) (claude-board-queue--task entry (cl-incf rank))) next)))))

(defun claude-board-queue-row-cells (task)
  "The cells of a queued TASK, as a running agent's row has them, dimmed.
The status is `queued N' (`go N' when go-now).  The dot is the board's LED when
the GPU has one."
  (let* ((go (plist-get task :go)) (rank (plist-get task :rank))
         (dot (or (neomoon-apps-first 'board-status-dot (if go 'running 'queued))
                  (propertize (if go "▶" "◌") 'face (if go 'widgetry-status-pending 'shadow))))
         (status (propertize (concat dot " " (if go "go" "queued") (format " %d" rank))
                             'claude-board-narrow (concat dot (format " q%d" rank))))
         (cells (list (claude-board--task-cell task) (plist-get task :type)
                      (claude-agent-model-short (plist-get task :model)) "" "" "" ""
                      (or (plist-get task :where) "") status "")))
    (mapcar (lambda (cell)
              (let ((cell (copy-sequence cell)))
                (add-face-text-property 0 (length cell) 'shadow t cell)
                cell))
            cells)))

(defun claude-board-queue-insert (entries)
  "Insert the sections of ENTRIES at point (NEXT is the table's queued rows)."
  (pcase-dolist (`(,section . ,items) (and entries (claude-board-queue-sections entries)))
    (when (and items (not (eq section 'next)))
      (let ((open (memq section claude-board-queue--open)))
        (insert (propertize (format "%s %s (%d)\n" (if open "▾" "▸")
                                    (alist-get section claude-board-queue--titles) (length items))
                            'face 'claude-board-queue-heading
                            'claude-board-queue-section section 'keymap claude-board-queue-map))
        (when open
          (dolist (entry items)
            (insert (claude-board-queue--item entry))))))))

;;;; Commands

(defun claude-board-queue-item-at ()
  "The tracker entry of the queue line at point, or nil."
  (let ((at (if (and (eolp) (not (bolp))) (1- (point)) (point))))
    (or (get-text-property at 'claude-board-queue)
        (let ((task (get-text-property at 'claude-board-task)))
          (and (eq (plist-get task :kind) 'queued) (plist-get task :entry))))))

(defun claude-board-queue-section-at ()
  (get-text-property (point) 'claude-board-queue-section))

(defun claude-board-queue--item-or-error ()
  (or (claude-board-queue-item-at) (user-error "Not on a queue entry")))

(defun claude-board-queue--goto (id)
  "Put point on the line of entry ID, when it is shown."
  (let ((pos (or (text-property-any (point-min) (point-max) 'claude-board-queue
                                    (seq-find (lambda (e) (eql (plist-get e :id) id))
                                              claude-board-queue--entries))
                 (when-let* ((hit (save-excursion
                                    (goto-char (point-min))
                                    (text-property-search-forward
                                     'claude-board-task id
                                     (lambda (want task)
                                       (and (eq (plist-get task :kind) 'queued)
                                            (eql want (plist-get (plist-get task :entry) :id))))))))
                   (prop-match-beginning hit)))))
    (when pos (goto-char pos))))

(defun claude-board-queue--apply (id function)
  "Call FUNCTION, read the file again, redraw and keep point on entry ID."
  (funcall function)
  (claude-board-queue--read)
  (claude-board--refresh (current-buffer))
  (claude-board-queue--goto id))

(defun claude-board-queue--move (where)
  (let* ((entry (claude-board-queue--item-or-error))
         (id (plist-get entry :id)))
    (unless (equal (plist-get entry :state) "NEXT") (user-error "Only NEXT entries are ordered"))
    (claude-board-queue--apply id (lambda () (claude-tracker-move (claude-board-queue--file) id where)))))

(defun claude-board-queue-move-up () "Move the NEXT entry at point up." (interactive) (claude-board-queue--move "up"))
(defun claude-board-queue-move-down () "Move the NEXT entry at point down." (interactive) (claude-board-queue--move "down"))

(defun claude-board-queue--set (entry state)
  (let ((id (plist-get entry :id)))
    (claude-board-queue--apply id (lambda () (claude-tracker-state (claude-board-queue--file) id state)))))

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
  (let ((entry (claude-board-queue--item-or-error)))
    (when (yes-or-no-p (format "Drop #%d %s? " (plist-get entry :id) (plist-get entry :title)))
      (claude-board-queue--set entry "DROP"))))

(defun claude-board-queue-reopen ()
  "A done or dropped entry back to TODO."
  (interactive)
  (let ((entry (claude-board-queue--item-or-error)))
    (unless (member (plist-get entry :state) '("DONE" "DROP")) (user-error "Only done or dropped entries"))
    (claude-board-queue--set entry "TODO")))

(defun claude-board-queue-open ()
  "Open the entry at point in tracker.org, in the stage."
  (interactive)
  (let* ((id (plist-get (claude-board-queue--item-or-error) :id))
         (buffer (find-file-noselect (claude-board-queue--file))))
    (neomoon-layout-detail-open buffer)
    (with-current-buffer buffer
      (when-let* ((pos (org-find-property "ID" (number-to-string id))))
        (widen) (goto-char pos) (org-fold-show-entry)))))

(defun claude-board-queue-toggle-section ()
  "Fold or unfold the section heading at point."
  (interactive)
  (let ((section (claude-board-queue-section-at)))
    (unless (eq section 'done) (user-error "That section does not fold"))
    (setq claude-board-queue--open (if (memq section claude-board-queue--open)
                                       (remq section claude-board-queue--open)
                                     (cons section claude-board-queue--open)))
    (claude-board--refresh (current-buffer))))

(defun claude-board-queue-signature ()
  "What the queue node shows, to skip a redraw that would change nothing."
  (list claude-board-queue--entries claude-board-queue--open))

;;;; Board hook points (see neomoon-app-board-queue.el)

(defun claude-board-queue-head-node ()
  "The NOW heading above the board's table."
  (list 'now nil (lambda () (insert (propertize "NOW\n" 'face 'claude-board-queue-heading)))))

(defun claude-board-queue-tail-node ()
  "The queue sections below the table."
  (list 'queue (claude-board-queue-signature)
        (let ((entries claude-board-queue--entries))
          (lambda () (claude-board-queue-insert entries)))))

(defun claude-board-queue-line-open ()
  "Open the queue entry at point; non-nil when point is on one."
  (when (claude-board-queue-item-at) (claude-board-queue-open) t))

(defun claude-board-queue-line-stop ()
  "Drop the queue entry at point; non-nil when point is on one."
  (when (claude-board-queue-item-at) (claude-board-queue-drop) t))

(defun claude-board-queue-line-go ()
  "Go-now the queued agent at point; nil elsewhere."
  (when (claude-board-queue-item-at) (claude-board-queue-go) t))

(defun claude-board-queue-line-fold ()
  "Fold the section heading at point; non-nil when point is on one."
  (when (claude-board-queue-section-at) (claude-board-queue-toggle-section) t))

(dolist (binding '(("RET" . claude-board-queue-open) ("TAB" . claude-board-queue-toggle-section)
                   ("M-<up>" . claude-board-queue-move-up) ("M-<down>" . claude-board-queue-move-down)
                   ("M-k" . claude-board-queue-move-up) ("M-j" . claude-board-queue-move-down)
                   ("P" . claude-board-queue-prepare) ("S" . claude-board-queue-go)
                   ("x" . claude-board-queue-drop) ("r" . claude-board-queue-reopen)))
  (define-key claude-board-queue-map (kbd (car binding)) (cdr binding)))

(provide 'claude-board-queue)
;;; claude-board-queue.el ends here
