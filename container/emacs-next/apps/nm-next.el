;;; nm-next.el --- Next: all waiting work, the tracker's NEXT entries, one line each -*- lexical-binding: t -*-

;; The view `next' (`nm-next' shows it in the stage region): one line per
;; entry of the document "queue" in queue order, whoever owns it: its id, the
;; owner (the entry's OWNER, else the manager) in the role's colour, "go" when
;; flagged, the agent type and model when set, then the title.  An entry an agent took has
;; left the document (the tracker file says DOING), so it leaves the list with
;; no bookkeeping here (P1, P7).  The queue's keys work on a line, taken by
;; `nm-queue' through the same function as on the board: M-k and M-j move,
;; S go now, x drop (asks), B brief.  RET visits the entry in the tracker file.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'nm-state)
(require 'nm-view)
(require 'nm-theme)
(require 'nm-tools)
(require 'nm-region)
(require 'nm-apps)
(require 'nm-board)
(require 'nm-detail)
(require 'nm-queue)

(defun nm-next--nodes (_arg)
  "A node per queued entry, or the empty note."
  (or (mapcar (lambda (e) (cons (alist-get 'id e) e)) (nm-detail-queue))
      (list (cons "empty" nil))))

(defun nm-next--owner (entry)
  "The role ENTRY waits for: the first word of its OWNER, else the manager."
  (or (car (split-string (or (alist-get 'owner entry) ""))) "manager"))

(defun nm-next--draw (entry _arg)
  "The line of ENTRY."
  (if (null entry) (propertize "Nothing waiting: no NEXT entries in the tracker.\n" 'face 'nm-time)
    (let ((set (delq nil (list (alist-get 'agent entry) (alist-get 'model entry)))))
      (concat (propertize (format "#%-4s " (alist-get 'id entry)) 'face 'nm-time)
              (propertize (format "%-9s" (nm-next--owner entry)) 'face `(:foreground ,(nm-role-colour (nm-next--owner entry))))
              (if (alist-get 'go entry) (propertize "go " 'face 'nm-pending) "")
              (if set (concat (string-join set " ") " · ") "")
              (alist-get 'title entry) "\n"))))

(defun nm-next-key (key)
  "Give KEY to `nm-queue-key' for the entry at point."
  (interactive (list (key-description (this-command-keys-vector))))
  (let* ((id (nm-view-key-at)) (entry (and id (nm-queue--entry id))))
    (unless (and entry (nm-queue-key key (list :kind 'queued :target (cons "queue" id)
                                               :label (format "#%s %s" id (alist-get 'title entry)))))
      (user-error "%s does nothing here" key))))

(defun nm-next-visit ()
  "Visit the entry at point in the tracker file."
  (interactive)
  (nm-queue-visit-entry (or (nm-view-key-at) (user-error "Not on an entry"))))

(nm-defview next
  :reads '(("queue"))
  :nodes #'nm-next--nodes
  :draw #'nm-next--draw
  :keys (define-keymap "RET" #'nm-next-visit "g" #'nm-view-render
                       "M-k" #'nm-next-key "M-<up>" #'nm-next-key "M-j" #'nm-next-key
                       "M-<down>" #'nm-next-key "S" #'nm-next-key "B" #'nm-next-key
                       "x" #'nm-next-key))

(defun nm-next ()
  "Show Next in the stage region."
  (interactive)
  (nm-region-pin 'stage 'next))

(nm-app nm-next
  :commands ((nm-next "n" "view" stage)))

(provide 'nm-next)
;;; nm-next.el ends here
