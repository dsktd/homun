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
;;   "tracker"  every tracker entry (id, state, title, tags, milestone), context/tracker.org
;;   "trains"  the schedule (trains, plan, gates), manager/trains.json
;;   "usage"  the plan's five-hour and seven-day use, usage-db/forecast.json
;;   "reviews"  the review inbox, reviews/reviews.jsonl, one entry a line
;;   "questions"  what waits for an answer, ask/pending/*.json, oldest first
;;
;; Task records are what the daemon's `task' verb writes; the queue is read
;; from the Org file by pattern, since Org itself is not loaded.

;;; Code:

(require 'subr-x)
(require 'filenotify)
(require 'color)
(require 'nm-paths)
(require 'nm-theme)
(require 'nm-sched)
(require 'nm-state)
(require 'nm-shim)
(require 'nm-transport)

(defvar nm-source--defs nil "The sources, each (NAME PATH-FUNCTION READER), newest first.")
(defconst nm-source-docs
  '(("tasks" :what "task records" :from "session docs (docs service)" :relay t)
    ("inbox" :what "unfinished reviews, open permission requests" :from "session docs" :relay t)
    ("queue" :what "the tracker's NEXT entries" :from "session docs" :relay t)
    ("doctor" :what "the doctor's last answer" :from "session docs" :relay t)
    ("look" :what "the desktop's theme, faces and font" :from "app nm-look" :relay t)
    ("resolved" :what "signatures of warnings that are handled" :from "app nm-warnings" :relay t)
    ("stage" :what "the stage's scenes and topics" :from "nm-stage, mirrored" :relay t)
    ("role-colours" :what "the roles' own colours, as the registry has them" :from "role registry (session docs)" :relay t)
    ("reviews" :what "the review inbox" :from "reviews.jsonl")
    ("questions" :what "what waits for an answer" :from "ask/pending")
    ("roles" :what "the roles' display names" :from "role registry, agent.json")
    ("usage" :what "the plan's use" :from "usage-db forecast")
    ("tracker" :what "every tracker entry, for the trains' items" :from "context/tracker.org")
    ("trains" :what "the restart schedule: trains, plan, gates" :from "manager/trains.json"))
  "Every document this client holds besides the sessions': what it is, who
produces it, and whether the gateway relays it.  A `:relay t' document is
followed through the transport where there is one that relays (a remote
client); the gateway's `docRe' lists the same names and `bin/neomoon-next-check'
holds the two equal (one `(\"name\" ... :relay t)' per line).  The others are
files, read here by their source.")

(defun nm-source-relayed-docs ()
  "The documents followed through the transport instead of read from files."
  (and (nm-can 'relay)
       (cl-loop for (name . props) in nm-source-docs
                when (plist-get props :relay) collect name)))

(defun nm-source-relayed-p (name)
  "Non-nil when the document NAME comes through the transport, not from a file."
  (member name (nm-source-relayed-docs)))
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
    (while (re-search-forward "^ *:\\(ID\\|ORDER\\|AGENT\\|MODEL\\|OWNER\\|GO\\):[ \t]*\\(.*\\)$" end t)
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

(defun nm-source--trains (file)
  "The schedule FILE: {\"trains\": [...], \"plan\": {...}, \"gates\": [...]}.
The document keeps those three keys; the items of a train come from the
tracker and the tasks (`nm-board--train-items')."
  (let* ((doc (nm-source--json file)) (trains (alist-get 'trains doc)))
    (unless (listp trains) (error "trains is not a list"))
    `((trains . ,(append trains nil)) (plan . ,(alist-get 'plan doc))
      (gates . ,(append (alist-get 'gates doc) nil)))))

(defun nm-source--tracker (file)
  "Every entry of the tracker FILE as an alist: id, state, title, tags, milestone."
  (with-temp-buffer
    (insert-file-contents file)
    (let (entries)
      (while (re-search-forward "^\\*\\* +\\([A-Z]+\\) +\\(?:\\[#.\\] +\\)?\\(.*?\\)\\(?: +\\(:[[:alnum:]_@:]+:\\)\\)?$" nil t)
        (let* ((state (match-string 1)) (title (match-string 2))
               (tags (and (match-string 3) (split-string (match-string 3) ":" t)))
               (end (save-excursion (or (and (re-search-forward "^\\*" nil t) (match-beginning 0)) (point-max))))
               (prop (lambda (k) (save-excursion
                                   (and (re-search-forward (format "^ *:%s:[ \t]*\\(.*?\\)[ \t]*$" k) end t)
                                        (match-string 1))))))
          (push `((id . ,(funcall prop "ID")) (state . ,state) (title . ,title) (tags . ,tags)
                  (milestone . ,(funcall prop "MILESTONE")))
                entries)))
      (nreverse entries))))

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
(nm-source-define "trains" (lambda () (nm-service-file "manager/trains.json")) #'nm-source--trains)
(nm-source-define "tracker" (lambda () (nm-root-file "context/tracker.org")) #'nm-source--tracker)
(nm-source-define "roles" #'nm-source--roles-file #'nm-source--roles)
(nm-source-define "usage"(lambda () (nm-service-file "usage-db/forecast.json")) #'nm-source--usage)

(defun nm-source--roles-file ()
  "The role registry: the entrypoint's merged copy, else the launcher's."
  (or (seq-find (lambda (f) (and f (file-readable-p f)))
                (list (getenv "ROLES_FILE") "/dev/shm/homun/roles.json"))
      (nm-launcher-file "container/roles.json")))

(defun nm-source--roles (file)
  "The display names in the registry FILE as ((KEY . NAME)...).
The manager's name is the host's agent.json when it has one."
  (let* ((names (cl-loop for (key . role) in (nm-source--json file)
                         for name = (alist-get 'name role)
                         when (and (stringp name) (not (string-empty-p name)))
                         collect (cons key name)))
         (agent (nm-service-file "identities/agent.json"))
         (mine (and (file-readable-p agent)
                    (alist-get 'name (nm-source--json agent)))))
    (if (and (stringp mine) (not (string-empty-p mine)))
        (cons (cons 'manager mine) names)
      names)))

(defun nm-source--role-colours (file)
  "The role colours of the registry FILE as {colours: {KEY: \"#RRGGBB\"}}.
The registry's own colours, as `session docs' relays them; `nm-role-colour'
fits one to the palette."
  `((colours . ,(cl-loop for (key . role) in (nm-source--json file)
                         for rgb = (append (alist-get 'colour role) nil)
                         when (= (length rgb) 3)
                         collect (cons key (apply #'format "#%02x%02x%02x" rgb))))))

(nm-source-define "role-colours" #'nm-source--roles-file #'nm-source--role-colours)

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
A document of `nm-source-docs' that is relayed is followed through the
shim instead, where the transport relays."
  (nm-source-stop)
  (dolist (doc (nm-source-relayed-docs)) (nm-shim-connect doc nil doc))
  (pcase-dolist (`(,name . ,_) (reverse nm-source--defs))
    (unless (nm-source-relayed-p name) (nm-source-watch name))))

(defun nm-source-stop ()
  "Drop every watch and the link of every relayed document."
  (mapc #'nm-shim-disconnect (nm-source-relayed-docs))
  (pcase-dolist (`(,_ . ,watch) nm-source--watches) (file-notify-rm-watch watch))
  (setq nm-source--watches nil))

(defun nm-source-fetch (key socket)
  "Ask the owner at SOCKET once for the document KEY; non-nil when it came.
For a document that is read on demand and not followed (P9): the link is
closed again, whatever came, and an owner that does not answer within two
seconds leaves no document."
  (let ((tries 0))
    (nm-state-drop key)
    (nm-shim-connect key socket key)
    (unwind-protect
        (while (and (not (nm-state-meta key)) (< (cl-incf tries) 40))
          (accept-process-output nil 0.05))
      (nm-shim-disconnect key)
      (nm-state-drop (concat "ui/shim/" key)))
    (and (nm-state-meta key) t)))

(provide 'nm-source)
;;; nm-source.el ends here
