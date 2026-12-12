;;; neomoon-tracker-page.el --- Tracker page: list, filter, open, change state -*- lexical-binding: t -*-

;; A tabulated list of the tracker (context/tracker.org) for the user to steer without a
;; Claude in the loop.  Keys: g refresh, f state filter, r repo filter, t tag filter,
;; c clear filters, RET open the entry in tracker.org, s set the state.

;;; Code:

(require 'org)
(require 'tabulated-list)
(require 'claude-tracker)
(require 'seq)

(defvar neomoon-tools-tracker-file)

(defvar neomoon-tracker-page-state "open" "State filter: open, closed, all or a keyword.")
(defvar neomoon-tracker-page-repo nil "Repo filter, or nil.")
(defvar neomoon-tracker-page-tag nil "Tag filter, or nil.")

(defun neomoon-tracker-page--file ()
  (if (boundp 'neomoon-tools-tracker-file) neomoon-tools-tracker-file
    (expand-file-name "context/tracker.org" "~/claude")))

(defun neomoon-tracker-page--row (entry)
  "The `tabulated-list-entries' item of tracker ENTRY."
  (let ((state (plist-get entry :state))
        (priority (plist-get entry :priority)))
    (list (plist-get entry :id)
          (vector (number-to-string (plist-get entry :id))
                  (if (stringp state) state "")
                  (if (stringp priority) priority "")
                  (or (plist-get entry :repo) "")
                  (string-join (append (plist-get entry :tags) nil) ",")
                  (or (plist-get entry :title) "")))))

(defun neomoon-tracker-page--entries ()
  (mapcar #'neomoon-tracker-page--row
          (append (claude-tracker-list (neomoon-tracker-page--file)
                                       neomoon-tracker-page-state
                                       neomoon-tracker-page-tag
                                       neomoon-tracker-page-repo)
                  nil)))

(defun neomoon-tracker-page--header ()
  (format "Tracker: state %s%s%s" neomoon-tracker-page-state
          (if neomoon-tracker-page-repo (format ", repo %s" neomoon-tracker-page-repo) "")
          (if neomoon-tracker-page-tag (format ", tag %s" neomoon-tracker-page-tag) "")))

(defun neomoon-tracker-page-refresh ()
  "Reread the tracker and redraw."
  (interactive)
  (setq tabulated-list-entries (neomoon-tracker-page--entries)
        header-line-format (neomoon-tracker-page--header))
  (tabulated-list-print t))

(defun neomoon-tracker-page-filter-state (state)
  "Show only entries in STATE (open, closed, all or a keyword)."
  (interactive (list (completing-read "State: " '("open" "closed" "all" "TODO" "NEXT" "DOING" "WAIT" "DONE" "DROP"))))
  (setq neomoon-tracker-page-state state)
  (neomoon-tracker-page-refresh))

(defun neomoon-tracker-page-filter-repo (repo)
  "Show only REPO (empty: every repo)."
  (interactive (list (read-string "Repo (empty for all): ")))
  (setq neomoon-tracker-page-repo (unless (string-empty-p repo) repo))
  (neomoon-tracker-page-refresh))

(defun neomoon-tracker-page-filter-tag (tag)
  "Show only entries with TAG (empty: every tag)."
  (interactive (list (read-string "Tag (empty for all): ")))
  (setq neomoon-tracker-page-tag (unless (string-empty-p tag) tag))
  (neomoon-tracker-page-refresh))

(defun neomoon-tracker-page-clear ()
  "Back to the open entries of every repo and tag."
  (interactive)
  (setq neomoon-tracker-page-state "open" neomoon-tracker-page-repo nil neomoon-tracker-page-tag nil)
  (neomoon-tracker-page-refresh))

(defun neomoon-tracker-page-open ()
  "Open the entry at point in tracker.org."
  (interactive)
  (let ((id (tabulated-list-get-id)))
    (unless id (user-error "No entry here"))
    (find-file (neomoon-tracker-page--file))
    (widen)
    (goto-char (or (org-find-property "ID" (number-to-string id))
                   (user-error "No entry with id %s" id)))
    (org-reveal)))

(defun neomoon-tracker-page-set-state (state)
  "Set the entry at point to STATE."
  (interactive (list (completing-read "State: " '("TODO" "NEXT" "DOING" "WAIT" "DONE" "DROP") nil t)))
  (let ((id (tabulated-list-get-id)))
    (unless id (user-error "No entry here"))
    (claude-tracker-state (neomoon-tracker-page--file) id state)
    (neomoon-tracker-page-refresh)))

(defvar-keymap neomoon-tracker-page-mode-map
  :parent tabulated-list-mode-map
  "g" #'neomoon-tracker-page-refresh
  "f" #'neomoon-tracker-page-filter-state
  "r" #'neomoon-tracker-page-filter-repo
  "t" #'neomoon-tracker-page-filter-tag
  "c" #'neomoon-tracker-page-clear
  "s" #'neomoon-tracker-page-set-state
  "RET" #'neomoon-tracker-page-open)

(define-derived-mode neomoon-tracker-page-mode tabulated-list-mode "Tracker"
  "The tracker as a list."
  (setq tabulated-list-format [("ID" 5 (lambda (a b) (< (car a) (car b))))
                               ("State" 6 t) ("P" 2 t) ("Repo" 12 t) ("Tags" 18 nil) ("Title" 0 nil)]
        tabulated-list-sort-key '("ID" . t))
  (tabulated-list-init-header))

;;;###autoload
(defun neomoon-tracker-page ()
  "Open the tracker page."
  (interactive)
  (with-current-buffer (get-buffer-create "*neomoon: tracker*")
    (neomoon-tracker-page-mode)
    (neomoon-tracker-page-refresh)
    (pop-to-buffer (current-buffer))))

(provide 'neomoon-tracker-page)
;;; neomoon-tracker-page.el ends here
