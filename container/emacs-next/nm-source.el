;;; nm-source.el --- Sources that are files: tasks, the tracker queue, usage -*- lexical-binding: t -*-

;; With `nm-shim', the only writer of the replica, and the only reader of
;; files (P1): a view never opens one.  A source is a name, a path and a
;; reader; its result is the document of that name, read once at start and
;; again when a file notification says the path changed, one watch each and
;; no poll (P9).  A burst of notifications is one read (`nm-defer' with the
;; source's name).  A reader that fails leaves the old document and reports
;; (P4).  Paths hang off `nm-root' at the moment of the read (P6).
;;
;;   "tasks"  the task store, tasks/records/*.json, oldest first
;;   "queue"  the NEXT entries of the tracker, context/tracker.org, in order
;;   "usage"  the plan's five-hour and seven-day use, usage-db/forecast.json
;;   "reviews"  the review inbox, reviews/reviews.jsonl, one entry a line
;;   "questions"  what waits for an answer, ask/pending/*.json, oldest first
;;
;; Task records are what the daemon's `task' verb writes; the queue is read
;; from the Org file by pattern, since Org itself is not loaded.

;;; Code:

(require 'subr-x)
(require 'filenotify)
(require 'nm-paths)
(require 'nm-sched)
(require 'nm-state)
(require 'nm-shim)

(defvar nm-source--defs nil "The sources, each (NAME PATH-FUNCTION READER), newest first.")
(defvar nm-source-relayed nil
  "Documents followed through the shim's transport instead of read from a file.
A remote client names them: there the task store is what its relay sends.")
(defvar nm-source--watches nil "The watch descriptors, each (NAME . DESCRIPTOR).")

(defun nm-source-define (name path reader)
  "Define the source NAME.
PATH returns its file or directory; READER turns that into the document."
  (setf (alist-get name nm-source--defs nil nil #'equal) (list path reader)))

(defun nm-source--json (file)
  "The JSON FILE as the replica holds it."
  (with-temp-buffer (insert-file-contents file) (nm-shim--decode (buffer-string))))

(defun nm-source-text (file)
  "The text of FILE, for an app that shows or edits a file it does not watch."
  (with-temp-buffer (insert-file-contents file) (buffer-string)))

(defvar read-eval)

(defun nm-source-forms (file)
  "The top-level forms of the Lisp FILE, read as data and never evaluated.
The reload reads requires and the patch check reads definitions with it."
  (with-temp-buffer
    (insert-file-contents file)
    (let ((read-eval nil) forms)
      (condition-case nil
          (while t (push (read (current-buffer)) forms))
        (end-of-file nil))
      (nreverse forms))))

(defun nm-source--tasks (dir)
  "The records of the task store DIR, oldest first.
A record that does not parse is reported."
  (let (records)
    (dolist (file (directory-files dir t "\\.json\\'"))
      (condition-case err (push (nm-source--json file) records)
        (error (display-warning 'nm-source (format "task %s: %s" (file-name-nondirectory file)
                                                   (error-message-string err))))))
    (sort records (lambda (a b) (< (or (alist-get 'started a) 0) (or (alist-get 'started b) 0))))))

(defun nm-source--entry (title repo)
  "The queue entry TITLE under REPO, whose heading was just matched."
  (let ((end (save-excursion (or (and (re-search-forward "^\\*" nil t) (match-beginning 0)) (point-max))))
        props)
    (while (re-search-forward "^ *:\\(ID\\|ORDER\\|AGENT\\|MODEL\\|GO\\):[ \t]*\\(.*\\)$" end t)
      (push (cons (intern (downcase (match-string 1))) (string-trim (match-string 2))) props))
    `((title . ,title) (repo . ,repo) ,@(mapcar (lambda (p) (if (eq (car p) 'go) '(go . t) p)) props))))

(defun nm-source--queue (file)
  "The NEXT entries of the Org FILE, by ORDER (none: last), then id."
  (with-temp-buffer
    (insert-file-contents file)
    (let (entries)
      (while (re-search-forward "^\\*\\* NEXT +\\(?:\\[#.\\] +\\)?\\(.*?\\)\\(?: +:[[:alnum:]_@:]+:\\)?$" nil t)
        (let ((title (match-string 1))
              (repo (save-excursion (goto-char (match-beginning 0))
                                    (and (re-search-backward "^\\* +\\(.*\\)$" nil t) (match-string 1)))))
          (push (nm-source--entry title repo) entries)))
      (let ((key (lambda (e) (cons (string-to-number (or (alist-get 'order e) "1000000"))
                                   (string-to-number (or (alist-get 'id e) "0"))))))
        (sort (nreverse entries) (lambda (a b) (let ((x (funcall key a)) (y (funcall key b)))
                                                 (or (< (car x) (car y)) (and (= (car x) (car y)) (< (cdr x) (cdr y)))))))))))

(defun nm-source--usage (file)
  "The use of the plan in FILE, without the series the forecast carries."
  (let ((doc (nm-source--json file)))
    (mapcar (lambda (k) (assq k doc)) '(now mode five_hour seven_day))))

(defun nm-source--reviews (file)
  "The entries of the review FILE, one JSON object a line, as written.
A line that does not parse is reported."
  (let (entries)
    (with-temp-buffer
      (insert-file-contents file)
      (dolist (line (split-string (buffer-string) "\n" t "[ \t]+"))
        (condition-case err (push (nm-shim--decode line) entries)
          (error (display-warning 'nm-source (format "review line: %s" (error-message-string err)))))))
    (nreverse entries)))

(defun nm-source--questions (dir)
  "The questions of the directory DIR (pending/*.json), oldest first."
  (let (qs)
    (dolist (file (directory-files dir t "\\`[^.].*\\.json\\'"))
      (condition-case err (push (nm-source--json file) qs)
        (error (display-warning 'nm-source (format "question %s: %s" (file-name-nondirectory file)
                                                   (error-message-string err))))))
    (sort qs (lambda (a b) (< (or (alist-get 'created a) 0) (or (alist-get 'created b) 0))))))

(nm-source-define "reviews" (lambda () (nm-service-file "reviews/reviews.jsonl")) #'nm-source--reviews)
(nm-source-define "questions" (lambda () (nm-service-file "ask/pending")) #'nm-source--questions)
(nm-source-define "tasks" (lambda () (nm-service-file "tasks/records")) #'nm-source--tasks)
(nm-source-define "queue" (lambda () (nm-root-file "context/tracker.org")) #'nm-source--queue)
(nm-source-define "usage" (lambda () (nm-service-file "usage-db/forecast.json")) #'nm-source--usage)

(defun nm-source-read (name)
  "Read the source NAME into its document.
A path that does not exist gives an empty one."
  (pcase-let ((`(,path ,reader) (alist-get name nm-source--defs nil nil #'equal)))
    (let ((path (funcall path)))
      (condition-case err
          (nm-state-load name (and (file-exists-p path) (funcall reader path)))
        (error (display-warning 'nm-source (format "%s: %s" name (error-message-string err))))))
    (nm-state-flush)))

(defun nm-source-watch (name)
  "Read the source NAME, then watch its directory, in place of an old watch.
An app calls it for a source it defined after the start, or whose directory
appeared since (a mount added later)."
  (let ((old (assoc name nm-source--watches)))
    (when old
      (file-notify-rm-watch (cdr old))
      (setq nm-source--watches (delq old nm-source--watches))))
  (nm-source-read name)
  (let* ((path (funcall (car (alist-get name nm-source--defs nil nil #'equal))))
         (dir (if (file-directory-p path) path (file-name-directory path))))
    (when (file-directory-p dir)
      (push (cons name (file-notify-add-watch
                        dir '(change) (lambda (_) (nm-defer (lambda () (nm-source-read name)) 0.05 (concat "source " name)))))
            nm-source--watches))))

(defun nm-source-start ()
  "Read every source, then watch each one's directory for changes.
A document of `nm-source-relayed' is followed through the shim instead."
  (nm-source-stop)
  (dolist (doc nm-source-relayed) (nm-shim-connect doc nil nil doc))
  (pcase-dolist (`(,name . ,_) (reverse nm-source--defs))
    (unless (member name nm-source-relayed) (nm-source-watch name))))

(defun nm-source-stop ()
  "Drop every watch and the link of every relayed document."
  (mapc #'nm-shim-disconnect nm-source-relayed)
  (pcase-dolist (`(,_ . ,watch) nm-source--watches) (file-notify-rm-watch watch))
  (setq nm-source--watches nil))

(provide 'nm-source)
;;; nm-source.el ends here
