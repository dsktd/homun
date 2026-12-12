;;; neomoon-next.el --- Next: all waiting work, the tracker's NEXT entries of every owner -*- lexical-binding: t -*-

;; SPDX-License-Identifier: Unlicense

;;; Commentary:

;; The view picker's "Next": all waiting work, one line per NEXT entry of the tracker, in
;; queue order, whoever owns it: id, the owner (the entry's OWNER, else the manager, in the
;; role's colour), the agent type and model when set, the title (cut at the window's edge).
;; The mechanic's items are such entries (OWNER mechanic, `claude-mechanic-request queue').
;; It reads only the queue's cache (claude-board-queue.el, read when tracker.org changes) and
;; the links store (claude-links.el): an entry an agent runs on (`task: ID' in its brief) or
;; in state DOING leaves it, and its agent row shows on the Bench.  Just before such a line
;; goes, `neomoon-next-taken-functions' runs with the id and the line's place on screen.
;; Redrawn only when either store changes.  The queue's keys work on a line: M-k / M-j and
;; M-<up> / M-<down> move, S go-now, x drop (asks), P brief, RET opens the entry in
;; tracker.org.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'claude-board-queue)
(require 'claude)
(require 'neomoon-layout)

(declare-function claude-links-rows "claude-links")
(declare-function neomoon-tools-role-colour "neomoon-tools")
(defvar claude-links-changed-hook)

(defvar neomoon-next-taken-functions nil
  "Called with (ID POS) just before the line of entry ID leaves Next
because an agent took it.  POS is the line's start as frame pixels (X . Y), or
nil when no window shows it.")

(defconst neomoon-next-buffer-name "*Next*")

(defvar-local neomoon-next--shown nil "The ids the last draw showed.")

(defun neomoon-next--taken-ids ()
  "Ids (numbers) of the tracker items an agent runs on, from the links store."
  (let (ids)
    (when (fboundp 'claude-links-rows)
      (maphash (lambda (_ row)
                 (when-let* (((equal (alist-get 'kind row) "tracker"))
                             ((equal (alist-get 'status row) "running"))
                             (task (alist-get 'task row))
                             (id (if (numberp task) task (string-to-number (format "%s" task))))
                             ((> id 0)))
                   (push id ids)))
               (or (ignore-errors (claude-links-rows)) (make-hash-table))))
    ids))

(defun neomoon-next-entries (entries taken)
  "The NEXT entries of ENTRIES whose id is not in TAKEN, in queue order."
  (seq-remove (lambda (e) (memq (plist-get e :id) taken)) (claude-board-queue-next entries)))

(defun neomoon-next-owner (entry)
  "The role ENTRY is waiting for: the first word of its OWNER, else the manager."
  (let ((owner (plist-get entry :owner)))
    (or (and (stringp owner) (car (split-string owner))) "manager")))

(defun neomoon-next--line (entry)
  "One line of ENTRY, carrying it for the queue's keys."
  (let* ((agent (plist-get entry :agent)) (model (plist-get entry :model))
         (owner (neomoon-next-owner entry))
         (colour (and (fboundp 'neomoon-tools-role-colour) (neomoon-tools-role-colour owner))))
    (propertize
     (concat (propertize (format "#%-4d " (plist-get entry :id)) 'face 'shadow)
             (propertize (format "%-9s" owner) 'face (if colour `(:foreground ,colour) 'shadow))
             (if (eq (plist-get entry :go) t) (propertize "go " 'face 'warning) "")
             (string-join (delq nil (list (and (stringp agent) agent) (and (stringp model) model))) " ")
             (if (or (stringp agent) (stringp model)) " · " "")
             (or (plist-get entry :title) "")
             "\n")
     'claude-board-queue entry 'keymap claude-board-queue-map)))

(defun neomoon-next--line-pixel (id)
  "Frame pixels (X . Y) of the line of ID in a window showing this buffer, or nil."
  (when-let* ((pos (save-excursion (claude-board-queue--goto id) (and (claude-board-queue-item-at) (point))))
              (window (get-buffer-window (current-buffer) t))
              ((pos-visible-in-window-p pos window)))
    (window-absolute-pixel-position pos window)))

(defun neomoon-next-draw ()
  "Redraw the Next buffer, when it exists.  Lines an agent took run
`neomoon-next-taken-functions' first."
  (when-let* ((buffer (get-buffer neomoon-next-buffer-name)))
    (with-current-buffer buffer
      (let* ((taken (neomoon-next--taken-ids))
             (doing (mapcar (lambda (e) (plist-get e :id))
                            (seq-filter (lambda (e) (equal (plist-get e :state) "DOING"))
                                        claude-board-queue--entries)))
             (entries (neomoon-next-entries claude-board-queue--entries taken))
             (ids (mapcar (lambda (e) (plist-get e :id)) entries)))
        (unless (equal ids neomoon-next--shown)
          (dolist (id neomoon-next--shown)
            (when (and (not (memq id ids)) (or (memq id taken) (memq id doing)))
              (run-hook-with-args 'neomoon-next-taken-functions id (neomoon-next--line-pixel id)))))
        (let ((inhibit-read-only t)
              (at (plist-get (claude-board-queue-item-at) :id)))
          (erase-buffer)
          (if entries
              (mapc (lambda (e) (insert (neomoon-next--line e))) entries)
            (insert (propertize "Nothing waiting: no NEXT entries in the tracker.\n" 'face 'shadow)))
          (goto-char (point-min))
          (when at (claude-board-queue--goto at)))
        (setq neomoon-next--shown ids)))))

(define-derived-mode neomoon-next-mode special-mode "Next"
  "All waiting work: the NEXT entries no agent has taken, with their owner.
\\<claude-board-queue-map>\\[claude-board-queue-move-up]/\\[claude-board-queue-move-down] move, \\[claude-board-queue-go] go now, \\[claude-board-queue-drop] drop, \\[claude-board-queue-prepare] brief, \\[claude-board-queue-open] open in tracker.org."
  (setq-local truncate-lines t
              revert-buffer-function (lambda (&rest _) (neomoon-next-draw))
              header-line-format (claude-header "Next" "? help · M-k/M-j move · RET open")))

(defun neomoon-next-buffer ()
  "The Next buffer, drawn from the queue's cache."
  (let ((buffer (get-buffer-create neomoon-next-buffer-name)))
    (with-current-buffer buffer
      (unless (derived-mode-p 'neomoon-next-mode)
        (neomoon-next-mode)
        (add-hook 'claude-board-queue-changed-hook #'neomoon-next-draw)
        (add-hook 'claude-links-changed-hook #'neomoon-next-draw)
        (claude-board-queue-watch)
        (neomoon-next-draw)))
    buffer))

;;;###autoload
(defun neomoon-next ()
  "Show Next, all waiting work."
  (interactive)
  (pop-to-buffer (neomoon-next-buffer)))

;;;; App hook points (neomoon-app-next.el)

(defun neomoon-next-picker-entry ()
  "The view picker's entry (point `picker-views')."
  (list "Next" "📥" #'neomoon-next-buffer
        (lambda (b) (equal (buffer-name b) neomoon-next-buffer-name)) "Views"))

(provide 'neomoon-next)
;;; neomoon-next.el ends here
