;;; nm-inbox.el --- One list of what waits on the user, and its pill -*- lexical-binding: t -*-

;; Everything that waits on the user is one list (P12: calm, so one place
;; and one pill instead of a nag from each source): the permissions that
;; are `asked' in every followed session, the questions in the documents
;; "questions" and the review entries in "reviews" that are not done (both
;; from `nm-source').  The view `inbox' draws them in that order, each with
;; its buttons (P11); it only reads the replica (P1).
;;
;; Acting is not optimistic: a button runs the owner's own CLI (`neom
;; review', `claude-question') through `nm-proc' and the entry changes when
;; the source reads its file again.  A review decision also tells the
;; manager, as a `say' op `[decided ENTRY/DECISION=OPTION]', once the CLI
;; recorded it; the op is a pending record that survives a restart, so the
;; manager is told even if the link is down at that moment.  A CLI that
;; fails is reported where the user looks (P4) and nothing is said.
;; Alarms are not a source yet.
;;
;; A device (no `cli' capability, `nm-can') has no files and no CLI: its reviews are
;; the items of the document "inbox" its owner serves, a decision is only
;; the `say' op (the manager records it), shown as chosen from ui/decided
;; until the owner's entry says so, and a permission request of a session
;; in a terminal is a card without buttons.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'nm-view)
(require 'nm-theme)
(require 'nm-op)
(require 'nm-proc)
(require 'nm-paths)
(require 'nm-transport)
(require 'nm-widget)
(require 'nm-approve)

(require 'nm-board)

(defcustom nm-inbox-manager "manager"
  "The role a review decision is told to."
  :type 'string :group 'nm)

(defun nm-inbox--served (source)
  "The items of the served document \"inbox\" whose source is SOURCE."
  (cl-loop for (_ . e) in (nm-get "inbox" 'items)
           when (equal (alist-get 'source e) source) collect e))

(defvar nm-inbox--busy (make-hash-table :test #'equal)
  "The actions under way, so a second press of the same one does nothing.")

(defun nm-inbox--perms ()
  "The asked permissions of every followed role, as (ROLE . PERMISSION)."
  (cl-loop for role in nm-board-roles
           append (cl-loop for p in (nm-get (concat "session/" role) 'permissions)
                           when (equal (alist-get 'state p) "asked") collect (cons role p))))

(defun nm-inbox-items ()
  "What waits: permissions, then questions, then unfinished reviews.
Each is (KEY . DATA), the node of the view."
  (append
   (cl-loop for (role . p) in (nm-inbox--perms)
            collect (let ((id (alist-get 'id p)))
                      (cons (format "perm/%s/%s" role id)
                            (list 'perm role id (alist-get 'tool p)
                                  (nm-approve--summary (alist-get 'input p))
                                  (nm-approve--answers role id) (alist-get 'ask p)))))
   (cl-loop for p in (and (not (nm-can 'cli)) (nm-inbox--served "permission"))
            collect (cons (concat "asked/" (alist-get 'id p))
                          (list 'asked (alist-get 'tool p) (or (alist-get 'summary p) ""))))
   (cl-loop for q in (nm-get "questions") collect (cons (concat "question/" (alist-get 'id q)) (list 'question q)))
   (cl-loop for e in (sort (copy-sequence (if (nm-can 'cli) (nm-get "reviews") (nm-inbox--served "review")))
                           (lambda (a b) (string> (or (alist-get 'date a) "") (or (alist-get 'date b) ""))))
            unless (equal (alist-get 'status e) "done")
            collect (cons (concat "review/" (alist-get 'id e))
                          (list 'review e (and (not (nm-can 'cli)) (nm-get "ui/decided")))))))

(defun nm-inbox-count ()
  "How many things wait on the user."
  (length (nm-inbox-items)))

;;;; Acting

(defvar nm-inbox-runner #'nm-proc-run
  "Runs a command line: called with ARGV and a callback of (CODE OUTPUT).")

(defun nm-inbox--cli (key argv done)
  "Run the command ARGV for the action KEY.
DONE is called when it succeeds; a failure is reported, and KEY is free again."
  (unless (gethash key nm-inbox--busy)
    (puthash key t nm-inbox--busy)
    (funcall nm-inbox-runner argv
             (lambda (code out)
               (remhash key nm-inbox--busy)
               (if (eql code 0) (funcall done)
                 (display-warning 'nm-inbox (format "%s failed (%s): %s" (car (last argv 3)) code (string-trim out))
                                  :error))))))

(defun nm-inbox--review-cli (&rest args)
  "The command line of the review CLI with ARGS."
  (append (list "nu" (nm-launcher-file "bin/neom-review")) args))

(defun nm-inbox-decide (id decision option)
  "Record OPTION for DECISION of review ID, then tell the manager.
A device only tells the manager, and remembers the choice in ui/decided."
  (let ((tell (lambda () (nm-op-say nm-inbox-manager (format "[decided %s/%s=%s]" id decision option)))))
    (if (nm-can 'cli)
        (nm-inbox--cli (list 'decide id decision) (nm-inbox--review-cli "decide" id decision option) tell)
      (nm-ui-set "decided" (cons (cons (concat id "/" decision) option) (nm-get "ui/decided")))
      (funcall tell))))

(defun nm-inbox-review-status (id status)
  "Set review ID to STATUS, `read' or `done'."
  (nm-inbox--cli (list 'status id status) (nm-inbox--review-cli "set" id status) #'ignore))

(defun nm-inbox-answer (id &optional option text)
  "Answer question ID with the choice OPTION and/or TEXT."
  (nm-inbox--cli (list 'answer id)
                 (append (list "python3" (nm-launcher-file "container/claude-question") "answer" id)
                         (and option (list "--choice" option)) (and text (list "--text" text)))
                 #'ignore))

;;;; Drawing

(defun nm-inbox--review (e &optional decided)
  "The card of the review entry E.
DECIDED is the device's own choices, an alist of \"ID/DECISION\" to option."
  (let* ((id (alist-get 'id e)) (unread (equal (alist-get 'status e) "unread")))
    (concat
     (propertize (if unread "● " "○ ") 'face (if unread 'nm-pending 'nm-time))
     (propertize (format "%s  " (alist-get 'kind e)) 'face 'nm-time)
     (propertize (or (alist-get 'title e) "") 'face 'nm-title) "\n"
     (mapconcat (lambda (l) (concat "  " l "\n")) (split-string (or (alist-get 'summary e) "") "\n") "")
     (mapconcat
      (lambda (d)
        (let* ((did (alist-get 'id d))
               (chosen (or (alist-get 'chosen d) (cdr (assoc (concat id "/" did) decided)))))
          (concat "  " (propertize (or (alist-get 'question d) "") 'face 'nm-note) "\n  "
                  (mapconcat (lambda (o)
                               (nm-widget-button o (cond ((equal o chosen) 'chip-on) (chosen 'disabled)
                                                         ((equal o (alist-get 'recommended d)) 'primary)
                                                         (t 'secondary))
                                                 (and (not chosen) (lambda () (nm-inbox-decide id did o)))))
                             (alist-get 'options d) " ")
                  "\n")))
      (alist-get 'decisions e) "")
     (and (nm-can 'cli)
          (concat "  "
                  (and unread (concat (nm-widget-button "Mark read" 'secondary (lambda () (nm-inbox-review-status id "read"))) " "))
                  (nm-widget-button "Done" 'secondary (lambda () (nm-inbox-review-status id "done")))
                  "\n"))
     "\n")))

(defun nm-inbox--question (q)
  "The card of the question Q."
  (let ((id (alist-get 'id q)))
    (concat (propertize (format "Question · %s\n" (or (alist-get 'asker q) "")) 'face 'nm-title)
            "  " (replace-regexp-in-string "\n" "\n  " (or (alist-get 'text q) "")) "\n  "
            (mapconcat (lambda (o) (nm-widget-button o 'secondary (lambda () (nm-inbox-answer id o))))
                       (alist-get 'options q) " ")
            (and (eq t (alist-get 'free_text q))
                 (concat " " (nm-widget-button "Reply…" 'secondary
                                               (lambda () (nm-inbox-answer id nil (read-string "Reply: "))))))
            "\n\n")))

(defun nm-inbox--draw (data _arg)
  "The card DATA."
  (pcase data
    ('(none) (propertize "Nothing waits for you.\n" 'face 'nm-time))
    (`(perm ,role . ,rest) (nm-approve--draw (cons 'perm rest) role))
    (`(asked ,tool ,summary)
     (concat (propertize (format "Permission · %s" (or tool "tool")) 'face 'nm-title) "\n  " summary "\n"
             (propertize "  waits in the session's terminal\n\n" 'face 'nm-time)))
    (`(question ,q) (nm-inbox--question q))
    (`(review ,e ,decided) (nm-inbox--review e decided))))

(defun nm-inbox--nodes (_arg)
  "The cards, or the line that says nothing waits."
  (or (nm-inbox-items) (list (cons "none" '(none)))))

(nm-defview inbox
  :reads (lambda (_) (append '(("reviews") ("questions") ("ui/ops") ("inbox") ("ui/decided"))
                             (mapcar (lambda (r) (list (concat "session/" r))) nm-board-roles)))
  :nodes #'nm-inbox--nodes
  :draw #'nm-inbox--draw)

(defun nm-inbox-open ()
  "Show the inbox: its tab where the shape has one, else a window."
  (interactive)
  (or (nm-region-show 'inbox) (pop-to-buffer (nm-view-open 'inbox))))

(defun nm-inbox-pill ()
  "\"N for you\" while something waits, else nothing (P12)."
  (let ((n (nm-inbox-count)))
    (if (zerop n) ""
      (propertize (nm-region-tap (format " %d for you " n) #'nm-inbox-open 'nm-pending)
                  'help-echo "mouse-1: the inbox"))))

(defun nm-inbox-start ()
  "Put the pill on the strip; it reads the replica when drawn."
  (nm-region-default 'inbox (lambda () (nm-view-open 'inbox)))
  (nm-region-strip-add #'nm-inbox-pill))

(provide 'nm-inbox)
;;; nm-inbox.el ends here
