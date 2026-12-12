;;; neomoon-review.el --- The review inbox: finished results to read -*- lexical-binding: t -*-

;; The manager and agents file one entry per finished result with `neom review add'
;; (bin/neom-review); the file is JSON lines, one entry per line:
;; {id date kind title summary links images decisions status project}.
;; This file reads it (model), draws it (the page, desktop and phone) and
;; acts on it: a status change or a decision runs the same CLI, then a
;; decision sends the manager "[decided ENTRY/DECISION=OPTION]".  On the phone the
;; glance carries the entries (`neomoon-review-glance') and the daemon runs
;; the CLI for the API entries `review set' and `review decide'.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'seq)
(require 'subr-x)
(require 'neomoon-paths)
(require 'neomoon-store)
(require 'neomoon-button)

(declare-function neomoon-proc-sync "neomoon-proc")
(declare-function claude-header "claude")
(declare-function claude-transcript--widget-send "claude-transcript-widgets")

(defvar neomoon-review-file (neomoon-service-file "reviews/reviews.jsonl")
  "The entries, one JSON object a line (written by `neom review').")

(defconst neomoon-review-buffer "*neomoon reviews*")

;;;; Model

(defun neomoon-review--listify (x)
  "X with every vector turned into a list."
  (cond ((vectorp x) (mapcar #'neomoon-review--listify (append x nil)))
        ((eq x :null) nil)
        ((and (consp x) (keywordp (car x)))
         (cl-loop for (k v) on x by #'cddr append (list k (neomoon-review--listify v))))
        ((consp x) (mapcar #'neomoon-review--listify x))
        (t x)))

(defun neomoon-review--parse ()
  "The entries of the JSON lines in this buffer as plists."
  (delq nil (mapcar (lambda (line) (ignore-errors (json-parse-string line :object-type 'plist
                                                                     :array-type 'list :null-object nil)))
                    (split-string (buffer-string) "\n" t))))

(defun neomoon-review-read (&optional file)
  "The entries of FILE (default `neomoon-review-file') as plists."
  (let ((file (or file neomoon-review-file)))
    ;; Parsed again only when the file changed; the entries are shared, never modified
    (neomoon-store-file file #'neomoon-review--parse)))

(defun neomoon-review-sort (entries)
  "ENTRIES with the unread first, each group newest first."
  (let ((rank (lambda (e) (if (equal (plist-get e :status) "unread") 0 1))))
    (sort (copy-sequence entries)
          (lambda (a b)
            (let ((ra (funcall rank a)) (rb (funcall rank b)))
              (or (< ra rb)
                  (and (= ra rb) (string> (or (plist-get a :date) "")
                                          (or (plist-get b :date) "")))))))))

(defun neomoon-review-unread (entries)
  "The number of unread ENTRIES."
  (cl-count "unread" entries :key (lambda (e) (plist-get e :status)) :test #'equal))

(defun neomoon-review-decided-message (id decision option)
  "The message telling the manager the choice of OPTION for DECISION of ID."
  (format "[decided %s/%s=%s]" id decision option))

(defun neomoon-review-apply (entries id op &rest args)
  "ENTRIES with OP applied to the entry ID.
OP is `status' with the new STATUS, or `decide' with DECISION and OPTION.
A decision also marks an unread entry read, as the CLI does."
  (mapcar
   (lambda (e)
     (if (not (equal (plist-get e :id) id))
         e
       (pcase op
         ('status (plist-put (copy-sequence e) :status (car args)))
         ('decide
          (let ((e (copy-sequence e)))
            (plist-put e :decisions
                       (mapcar (lambda (d)
                                 (if (equal (plist-get d :id) (car args))
                                     (plist-put (copy-sequence d) :chosen (cadr args))
                                   d))
                               (plist-get e :decisions)))
            (when (equal (plist-get e :status) "unread") (plist-put e :status "read"))
            e))
         (_ e))))
   entries))

(defvar neomoon-review--glance nil "(ENTRIES LIMIT . VECTOR) of the last `neomoon-review-glance'.")

(defun neomoon-review-glance (&optional entries limit)
  "ENTRIES (default: the file's) sorted, at most LIMIT (default 12), as a vector
the glance can serialize: what the phone draws.  The same entries (the file
unchanged) give the same vector again, unbuilt."
  (let ((entries (or entries (neomoon-review-read))))
    (if (and neomoon-review--glance (eq (car neomoon-review--glance) entries)
             (eql (cadr neomoon-review--glance) limit))
        (cddr neomoon-review--glance)
      (cddr (setq neomoon-review--glance
                  (cons entries (cons limit (neomoon-review--glance-build entries limit))))))))

(defun neomoon-review--glance-build (entries limit)
  (let ((entries (neomoon-review-sort entries)))
    (vconcat
     (mapcar (lambda (e)
               (list :id (plist-get e :id) :date (plist-get e :date) :kind (plist-get e :kind)
                     :title (plist-get e :title) :summary (or (plist-get e :summary) "")
                     :status (plist-get e :status) :project (or (plist-get e :project) "")
                     :links (vconcat (plist-get e :links))
                     :decisions
                     (vconcat (mapcar (lambda (d)
                                        (list :id (plist-get d :id) :question (plist-get d :question)
                                              :options (vconcat (plist-get d :options))
                                              :recommended (or (plist-get d :recommended) :null)
                                              :chosen (or (plist-get d :chosen) :null)))
                                      (plist-get e :decisions)))))
             (seq-take entries (or limit 12))))))

(defun neomoon-review-from-glance (glance)
  "The entries a GLANCE plist carries, as `neomoon-review-read' gives them."
  (neomoon-review--listify (append (plist-get glance :reviews) nil)))

(defun neomoon-review-for-you-item (&optional entries)
  "One for-you item saying how many ENTRIES are unread, or nil.
Without ENTRIES the count is the file's, parsed again only when it changed."
  (let ((n (if entries (neomoon-review-unread entries)
             (neomoon-review-unread (neomoon-review-read)))))
    (when (> n 0)
      (list :id "reviews" :kind "review"
            :title (format "%d unread review%s" n (if (= n 1) "" "s"))))))

;;;; Acting

(defun neomoon-review-cli (&rest args)
  "Run `neom-review ARGS' here; signal an error with its message when it fails."
  (require 'neomoon-proc)
  (let ((r (neomoon-proc-sync "nu" (cons (expand-file-name "../../bin/neom-review"
                                                   (file-name-directory (locate-library "neomoon-review"))) args))))
    (unless (eql 0 (car r)) (error "neom review: %s" (string-trim (cdr r))))
    (string-trim (cdr r))))

(defvar neomoon-review-backend-function #'neomoon-review--local
  "Called with OP (`status' or `decide'), the entry id and the rest, and a
function of no arguments to call when done.  The phone sets its own.")

(defvar neomoon-review-redraw-function #'neomoon-review-redraw
  "Called to draw the page again after an action.")

(defun neomoon-review--local (op id args done)
  "Run OP (see `neomoon-review-backend-function') through the CLI, then call DONE."
  (condition-case err
      (progn (pcase op
               ('status (neomoon-review-cli "set" id (car args)))
               ('decide (neomoon-review-cli "decide" id (car args) (cadr args))))
             (funcall done))
    (error (message "%s" (error-message-string err)))))

(defun neomoon-review-set-status (id status)
  "Set the status of entry ID to STATUS (\"read\" or \"done\")."
  (funcall neomoon-review-backend-function 'status id (list status)
           neomoon-review-redraw-function))

(defun neomoon-review-decide (id decision option)
  "Record OPTION for DECISION of entry ID, then tell the manager."
  (funcall neomoon-review-backend-function 'decide id (list decision option)
           (lambda ()
             (require 'claude-transcript-widgets)
             (claude-transcript--widget-send
              (neomoon-review-decided-message id decision option)
              neomoon-review-redraw-function
              (lambda () (message "Decision recorded, it was not sent"))))))

(defun neomoon-review-open-link (link)
  "Open LINK: a URL in the browser, a path in Emacs (fetched, on a remote client)."
  (funcall (cond ((string-match-p "\\`[a-z]+://" link) #'browse-url) ((bound-and-true-p claude-remote-url) 'claude-remote-view-file) (t #'find-file)) link))

;;;; Drawing

(defun neomoon-review--button (label role action phone)
  (insert (neomoon-button label role action phone) " "))

(defun neomoon-review-insert-entry (e phone)
  "Insert entry E; PHONE pads its buttons to thumb size and skips images."
  (let ((id (plist-get e :id)) (unread (equal (plist-get e :status) "unread")))
    (insert "\n" (propertize (if unread "●" "○") 'face (if unread 'warning 'shadow)) " "
            (propertize (format "%s" (plist-get e :kind)) 'face 'shadow) "  "
            (propertize (or (plist-get e :title) "") 'face 'bold) "\n"
            (propertize (format "  %s%s%s" (substring (or (plist-get e :date) "") 0
                                                       (min 10 (length (or (plist-get e :date) ""))))
                                (if (string-empty-p (or (plist-get e :project) "")) "" (concat " · " (plist-get e :project)))
                                (if (equal (plist-get e :status) "done") " · done" ""))
                        'face 'shadow)
            "\n")
    (dolist (line (split-string (or (plist-get e :summary) "") "\n"))
      (insert "  " line "\n"))
    (when (plist-get e :links)
      (insert "  ")
      (dolist (l (plist-get e :links))
        (neomoon-review--button (file-name-nondirectory (directory-file-name l)) 'link
                                (let ((l l)) (lambda () (neomoon-review-open-link l))) phone))
      (insert "\n"))
    (when (and (not phone) (display-graphic-p))
      (dolist (img (plist-get e :images))
        (when (and (file-readable-p img) (image-type-available-p 'png))
          (ignore-errors
            (insert "  " (propertize " " 'display (create-image img nil nil :max-width 240 :max-height 160)) "\n")))))
    (dolist (d (plist-get e :decisions))
      (let ((chosen (plist-get d :chosen)) (did (plist-get d :id)))
        (insert "  " (propertize (plist-get d :question) 'face 'italic) "\n  ")
        (dolist (o (plist-get d :options))
          (neomoon-review--button
           o (cond ((equal o chosen) 'chip-selected)
                   (chosen 'disabled)
                   ((equal o (plist-get d :recommended)) 'primary)
                   (t 'secondary))
           (and (not chosen) (let ((o o)) (lambda () (neomoon-review-decide id did o))))
           phone))
        (insert "\n")))
    (insert "  ")
    (when unread
      (neomoon-review--button "Mark read" 'secondary (lambda () (neomoon-review-set-status id "read")) phone))
    (unless (equal (plist-get e :status) "done")
      (neomoon-review--button "Done" 'secondary (lambda () (neomoon-review-set-status id "done")) phone))
    (insert "\n")))

(defun neomoon-review-insert (entries &optional phone)
  "Insert ENTRIES, unread first, with a count line; PHONE for the touch layout."
  (let ((entries (neomoon-review-sort entries)))
    (insert (propertize (format "%d unread of %d" (neomoon-review-unread entries) (length entries))
                        'face 'shadow) "\n")
    (if entries
        (dolist (e entries) (neomoon-review-insert-entry e phone))
      (insert (propertize "\n  Nothing to review.\n" 'face 'shadow)))))

;;;; The desktop page

(defvar neomoon-review-mode-map (make-sparse-keymap))

(define-derived-mode neomoon-review-mode special-mode "Reviews"
  "The review inbox: finished results with their decisions.
\\{neomoon-review-mode-map}"
  (setq truncate-lines nil)
  (setq-local revert-buffer-function (lambda (&rest _) (neomoon-review-redraw)))
  (when (fboundp 'claude-header) (claude-header "Reviews" "gr redraw · q quit")))

(defun neomoon-review-redraw ()
  "Draw the page again."
  (interactive)
  (when-let* ((buffer (get-buffer neomoon-review-buffer)))
    (with-current-buffer buffer
      (let ((inhibit-read-only t) (point (point)))
        (erase-buffer)
        (neomoon-review-insert (neomoon-review-read))
        (goto-char (min point (point-max)))))))

;;;###autoload
(defun neomoon-review ()
  "Show the review inbox."
  (interactive)
  (with-current-buffer (get-buffer-create neomoon-review-buffer)
    (unless (derived-mode-p 'neomoon-review-mode) (neomoon-review-mode)))
  (neomoon-review-redraw)
  (pop-to-buffer neomoon-review-buffer))

(provide 'neomoon-review)
;;; neomoon-review.el ends here
