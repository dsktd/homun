;;; nm-queue.el --- Act on the tracker queue from its board rows; DONE TODAY -*- lexical-binding: t -*-

;; The board already lists the tracker's NEXT entries as queued rows, from
;; the document "queue" (P1, P7).  This app is what a user does with one:
;;
;;   M-k, M-<up>     move it up        S   go now (top, flagged)
;;   M-j, M-<down>   move it down      x   drop it, after a confirm
;;   B               open its brief, briefs/ID.md, made from the entry when new
;;
;; RET stays the board's: it focuses the entry's detail.  Every action is
;; the tracker's own CLI through `nm-proc' and nothing is drawn ahead of
;; it: the row moves when the tracker file changes and the source reads it
;; again (P9).  A command that fails says so (P4).  The keys come through
;; the board's point `nm-board-row-functions'.
;;
;; DONE TODAY is the view `queue-done' (`nm-queue-done' shows it in the
;; stage region): the entries closed today, from the document "queue-done",
;; a source of this app over the same tracker file.  r, or the Reopen
;; button, puts one back to TODO; RET visits it in the tracker file.  The
;; day is read when the view is drawn, so past midnight it shows
;; yesterday's until the file changes or g draws it again.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'nm-paths)
(require 'nm-state)
(require 'nm-view)
(require 'nm-theme)
(require 'nm-proc)
(require 'nm-source)
(require 'nm-region)
(require 'nm-widget)
(require 'nm-board)
(require 'nm-apps)
(require 'nm-detail)

(defcustom nm-queue-tracker "tracker" "The tracker's command."
  :type 'string :group 'nm)
(defcustom nm-queue-agent "implementer" "The agent type a new brief sets."
  :type 'string :group 'nm)

(defvar nm-queue-runner #'nm-proc-run
  "Runs a command line: called with ARGV and a callback of (CODE OUTPUT).")

(defun nm-queue--tracker (args &optional done)
  "Run the tracker with ARGS; call DONE with its output when it succeeds.
A failure is reported where the user looks (P4).  A remote client has
the queue read only."
  (if (not (nm-can 'cli)) (user-error "The queue is read only on a remote client")
   (funcall nm-queue-runner (cons nm-queue-tracker args)
           (lambda (code out)
             (if (eql code 0) (when done (funcall done out))
               (display-warning 'nm-queue (format "tracker %s failed (%s): %s" (string-join args " ")
                                                  code (string-trim out))
                                :error))))))

(defun nm-queue--entry (id)
  "The queued entry ID of the document \"queue\", or nil."
  (seq-find (lambda (e) (equal (alist-get 'id e) id)) (nm-detail-queue)))

;;;; The brief

(defun nm-queue-brief-file (id)
  "The brief file of entry ID."
  (nm-root-file (format "briefs/%s.md" id)))

(defun nm-queue--write-brief (id shown)
  "Write the brief of entry ID from SHOWN, the JSON of `tracker show'."
  (let* ((entry (nm-queue--entry id))
         (body (condition-case nil
                   (alist-get 'body (json-parse-string shown :object-type 'alist :null-object nil))
                 (error nil)))
         (file (nm-queue-brief-file id)) (coding-system-for-write 'utf-8-unix))
    (make-directory (file-name-directory file) t)
    (write-region (format "task: %s\n\n# %s\n\nRepo: %s\n\n%s\n" id (alist-get 'title entry)
                          (alist-get 'repo entry) (string-trim (if (stringp body) body "")))
                  nil file nil 'silent)))

(defun nm-queue-brief (id)
  "Open the brief of the queued entry ID.
A new one is made from the entry and named in its BRIEF property, with the
default agent type when the entry has none."
  (let ((file (nm-queue-brief-file id))
        (open (lambda () (pop-to-buffer (find-file-noselect (nm-queue-brief-file id))))))
    (if (file-exists-p file) (funcall open)
      (nm-queue--tracker
       (list "show" id)
       (lambda (shown)
         (nm-queue--write-brief id shown)
         (unless (alist-get 'agent (nm-queue--entry id))
           (nm-queue--tracker (list "set" id "AGENT" nm-queue-agent)))
         (nm-queue--tracker (list "set" id "BRIEF" file) (lambda (_) (funcall open))))))))

;;;; Keys on a queued row

(defun nm-queue-key (key row)
  "Take KEY on the queued ROW of the board; non-nil when taken."
  (let ((id (and (eq (plist-get row :kind) 'queued) (cdr (plist-get row :target))))
        (label (plist-get row :label)))
    (when id
      (pcase key
        ((or "M-k" "M-<up>") (nm-queue--tracker (list "move" id "up")) t)
        ((or "M-j" "M-<down>") (nm-queue--tracker (list "move" id "down")) t)
        ("S" (nm-queue--tracker (list "go" id)) (message "Go now: %s" label) t)
        ("B" (nm-queue-brief id) t)
        ("x" (when (y-or-n-p (format "Drop %s? " label))
               (nm-queue--tracker (list "state" id "drop")))
             t)))))

(dolist (key '("M-k" "M-<up>" "M-j" "M-<down>" "S" "B" "x"))
  (keymap-set (nm-view-keymap 'board) key #'nm-board-row-key))

;;;; DONE TODAY

(defun nm-queue--closed (file)
  "The DONE and DROP entries of the Org FILE closed today or yesterday.
Each has id, title, repo, state and closed, the day as YYYY-MM-DD."
  (let ((days (list (format-time-string "%Y-%m-%d")
                    (format-time-string "%Y-%m-%d" (time-subtract nil 86400))))
        repo entries)
    (with-temp-buffer
      (insert (nm-source-text file))
      (goto-char (point-min))
      (while (re-search-forward
              "^\\(?:\\* +\\(.*\\)\\|\\*\\* \\(DONE\\|DROP\\) +\\(?:\\[#.\\] +\\)?\\(.*?\\)\\(?: +:[[:alnum:]_@:]+:\\)?\\)$"
              nil t)
        (if (match-string 1) (setq repo (match-string 1))
          (let ((state (match-string 2)) (title (match-string 3))
                (end (save-excursion (or (and (re-search-forward "^\\*" nil t) (match-beginning 0))
                                         (point-max)))))
            (when (and (save-excursion
                         (re-search-forward "^ *CLOSED: \\[\\([0-9-]+\\)" end t))
                       (member (match-string 1) days))
              (let ((day (match-string 1)))
                (when (save-excursion (re-search-forward "^ *:ID:[ \t]*\\(.*\\)$" end t))
                  (push `((id . ,(string-trim (match-string 1))) (title . ,title) (repo . ,repo)
                          (state . ,state) (closed . ,day))
                        entries))))))))
    (nreverse entries)))

(defun nm-queue-today ()
  "The entries of \"queue-done\" closed today."
  (let ((today (format-time-string "%Y-%m-%d")))
    (seq-filter (lambda (e) (equal (alist-get 'closed e) today)) (nm-get "queue-done"))))

(defun nm-queue-reopen (id)
  "Put the closed entry ID back to TODO."
  (nm-queue--tracker (list "state" id "todo") (lambda (_) (message "Reopened #%s" id))))

(defun nm-queue--nodes (_arg)
  "The heading, then a node per entry closed today."
  (let ((done (nm-queue-today)))
    (cons (cons "head" (list 'head (length done)))
          (mapcar (lambda (e) (cons (alist-get 'id e) (list 'entry e))) done))))

(defun nm-queue--draw (data _arg)
  "The line of the node DATA."
  (pcase data
    (`(head ,n) (propertize (format "DONE TODAY (%d)\n" n) 'face 'nm-title))
    (`(entry ,e)
     (let ((id (alist-get 'id e)))
       (concat (if (equal (alist-get 'state e) "DROP") (propertize "✗ " 'face 'nm-error) "✓ ")
               (format "#%s %s" id (alist-get 'title e))
               (propertize (format "  %s  " (or (alist-get 'repo e) "")) 'face 'nm-time)
               (nm-widget-button "Reopen" 'secondary (lambda () (nm-queue-reopen id)))
               "\n")))))

(defun nm-queue--id-at ()
  "The id of the closed entry at point; a `user-error' elsewhere."
  (let ((key (nm-view-key-at)))
    (if (or (null key) (equal key "head")) (user-error "Not on a closed entry") key)))

(defun nm-queue-reopen-at ()
  "Put the closed entry at point back to TODO."
  (interactive)
  (nm-queue-reopen (nm-queue--id-at)))

(defun nm-queue-visit ()
  "Visit the closed entry at point in the tracker file."
  (interactive)
  (nm-queue-visit-entry (nm-queue--id-at)))

(defun nm-queue-visit-entry (id)
  "Visit the entry ID in the tracker file."
  (let ()
    (pop-to-buffer (find-file-noselect (nm-root-file "context/tracker.org")))
    (widen)
    (goto-char (point-min))
    (if (re-search-forward (format "^ *:ID:[ \t]*%s[ \t]*$" (regexp-quote id)) nil t)
        (re-search-backward "^\\*\\* " nil t)
      (message "#%s is not in the tracker file" id))))

(nm-defview queue-done
  :reads '(("queue-done"))
  :nodes #'nm-queue--nodes
  :draw #'nm-queue--draw
  :keys (define-keymap "r" #'nm-queue-reopen-at "RET" #'nm-queue-visit "g" #'nm-view-render))

(defun nm-queue-done ()
  "Show DONE TODAY, the entries closed today, in the stage region."
  (interactive)
  (nm-region-pin 'stage 'queue-done))

(defun nm-queue-start ()
  "Read the closed entries and follow the tracker file."
  (nm-source-watch "queue-done"))

(nm-app nm-queue
  :commands ((nm-queue-done "d" "view" stage))
  :sources (("queue-done" (lambda () (nm-root-file "context/tracker.org")) nm-queue--closed))
  :points ((nm-board-row-functions . nm-queue-key) (nm-start-hook . nm-queue-start)))

(provide 'nm-queue)
;;; nm-queue.el ends here
