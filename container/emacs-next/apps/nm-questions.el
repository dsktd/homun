;;; nm-questions.el --- Answer the pending questions from the keyboard -*- lexical-binding: t -*-

;; The inbox already lists every pending question of the document
;; "questions" as a card with a button per choice (P11, P12).  This app is
;; the keyboard's way through them: `nm-questions' takes the oldest one
;; (or, with several, asks which), shows its text and what it blocks, and
;; reads the answer in the minibuffer: one of its choices, several when
;; the question allows that, or free text when it takes that.  The answer
;; goes through the owner's CLI (`claude-question answer', by `nm-proc'),
;; and the question leaves the list when the source reads its directory
;; again; a CLI that fails says so (P4).  With `nm-questions-chain' the
;; next pending question follows until none is left or one is quit.
;;
;; The old app's Org question files (conditions, notes, a reply thread
;; with the manager) are not ported: the API entries that opened them were
;; never called in the measured week (design/neomoon-next/CORE.md).

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'nm-paths)
(require 'nm-state)
(require 'nm-theme)
(require 'nm-proc)
(require 'nm-apps)

(defcustom nm-questions-chain t
  "Non-nil: after an answer, ask the next pending question."
  :type 'boolean :group 'nm)

(defvar nm-questions-runner #'nm-proc-run
  "Runs a command line: called with ARGV and a callback of (CODE OUTPUT).")

(defvar nm-questions--sent nil "The ids answered whose file has not gone yet.")

(defun nm-questions-pending ()
  "The questions that wait, oldest first, without those just answered."
  (seq-remove (lambda (q) (member (alist-get 'id q) nm-questions--sent)) (nm-get "questions")))

(defun nm-questions--line (q)
  "The one line that offers the question Q for choosing."
  (format "%s  %s: %s" (alist-get 'id q) (or (alist-get 'asker q) "?")
          (truncate-string-to-width
           (replace-regexp-in-string "[ \t\n]+" " " (or (alist-get 'text q) "")) 70 nil nil "…")))

(defun nm-questions--prompt (q)
  "The minibuffer prompt of the question Q: its text and what it blocks."
  (let ((blocks (alist-get 'blocks q)))
    (concat (propertize (format "%s asks" (or (alist-get 'asker q) "?")) 'face 'nm-title)
            (if (and (stringp blocks) (not (string-empty-p blocks))) (format " (blocks: %s)" blocks) "")
            "\n" (string-trim (or (alist-get 'text q) "")) "\n")))

(defun nm-questions-read (q)
  "Ask the user the question Q; (CHOICES . TEXT), either may be empty.
A choice outside its options is free text when Q takes that."
  (let* ((options (alist-get 'options q)) (free (eq t (alist-get 'free_text q)))
         (prompt (nm-questions--prompt q)))
    (cond ((null options) (cons nil (read-string (concat prompt "Reply: "))))
          ((eq t (alist-get 'multiple q))
           (cons (completing-read-multiple (concat prompt "Choices (comma separated): ") options nil t)
                 (if free (read-string "Note (empty for none): ") "")))
          (t (let ((pick (completing-read (concat prompt (if free "Choice or reply: " "Choice: "))
                                          options nil (not free))))
               (if (member pick options) (cons (list pick) "") (cons nil pick)))))))

(defun nm-questions-answer (id choices text)
  "Answer question ID with CHOICES, a list, and TEXT.
The question stays out of `nm-questions-pending' once the CLI took it."
  (when (and (null choices) (string-empty-p (or text "")))
    (user-error "An answer needs a choice or some text"))
  (funcall nm-questions-runner
           (append (list "python3" (nm-launcher-file "container/claude-question") "answer" id)
                   (mapcan (lambda (c) (list "--choice" c)) choices)
                   (and text (not (string-empty-p text)) (list "--text" text)))
           (lambda (code out)
             (if (eql code 0)
                 (progn (push id nm-questions--sent)
                        (message "Answered %s" id)
                        (when nm-questions-chain (nm-questions--next)))
               (display-warning 'nm-questions (format "answer %s failed (%s): %s" id code (string-trim out))
                                :error)))))

(defun nm-questions--next ()
  "Ask the next pending question, when one waits."
  (when (nm-questions-pending) (nm-questions)))

(defun nm-questions (&optional id)
  "Answer a pending question: the one with ID, the only one, or one chosen."
  (interactive)
  (let* ((pending (or (nm-questions-pending) (user-error "No question waits for an answer")))
         (q (cond (id (or (seq-find (lambda (q) (equal (alist-get 'id q) id)) pending)
                          (user-error "No pending question %s" id)))
                  ((null (cdr pending)) (car pending))
                  (t (let ((lines (mapcar (lambda (q) (cons (nm-questions--line q) q)) pending)))
                       (cdr (assoc (completing-read
                                    (format "%d questions wait: " (length pending))
                                    (lambda (string pred action)
                                      (if (eq action 'metadata)
                                          '(metadata (display-sort-function . identity))
                                        (complete-with-action action lines string pred)))
                                    nil t)
                                   lines))))))
         (answer (nm-questions-read q)))
    (nm-questions-answer (alist-get 'id q) (car answer) (cdr answer))))

(nm-app nm-questions :commands ((nm-questions "q" "talk")))

(provide 'nm-questions)
;;; nm-questions.el ends here
