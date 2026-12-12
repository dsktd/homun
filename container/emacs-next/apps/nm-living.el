;;; nm-living.el --- Edit one of your messages and send the word changes -*- lexical-binding: t -*-

;; The old tree's living draft, on a small buffer instead of an editable
;; transcript.  `nm-living-edit' on one of your messages in a transcript
;; (SPC e, or M-x) opens a buffer holding its words.  C-c C-c sends the
;; session one message of word changes, `{-old-}{+new+}' with two words of
;; context, through the compose send path (an op, P4: a refusal is drawn on
;; its row); C-c C-k throws the edit away.  Nothing is sent when the words
;; did not change.  Revisions are not recorded and the transcript is not
;; redrawn in place: the owner's session holds the message as it was said.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'nm-state)
(require 'nm-op)
(require 'nm-apps)
(require 'nm-rewind)

(defvar-local nm-living--role nil "The role whose message this buffer edits.")
(defvar-local nm-living--id nil "The id of the message this buffer edits.")
(defvar-local nm-living--old nil "The words of the message before the edit.")

(defun nm-living-diff (old new)
  "The word diff of OLD to NEW: a list of (OP . WORD), OP eq, del or ins."
  (let* ((a (vconcat (split-string old "[ \t\n]+" t)))
         (b (vconcat (split-string new "[ \t\n]+" t)))
         (n (length a)) (m (length b))
         (tab (make-vector (1+ n) nil)) out (i 0) (j 0))
    (dotimes (k (1+ n)) (aset tab k (make-vector (1+ m) 0)))
    (cl-loop for x from (1- n) downto 0 do
             (cl-loop for y from (1- m) downto 0 do
                      (aset (aref tab x) y
                            (if (equal (aref a x) (aref b y))
                                (1+ (aref (aref tab (1+ x)) (1+ y)))
                              (max (aref (aref tab (1+ x)) y) (aref (aref tab x) (1+ y)))))))
    (while (or (< i n) (< j m))
      (cond ((and (< i n) (< j m) (equal (aref a i) (aref b j)))
             (push (cons 'eq (aref a i)) out) (cl-incf i) (cl-incf j))
            ((and (< i n) (or (= j m) (>= (aref (aref tab (1+ i)) j) (aref (aref tab i) (1+ j)))))
             (push (cons 'del (aref a i)) out) (cl-incf i))
            (t (push (cons 'ins (aref b j)) out) (cl-incf j))))
    (nreverse out)))

(defun nm-living-diff-compact (old new &optional context)
  "OLD to NEW as `{-old-}{+new+}' marks, CONTEXT (default 2) words round them.
Skipped words show as an ellipsis."
  (let* ((context (or context 2)) (ops (nm-living-diff old new)) (len (length ops))
         (keep (make-vector len nil)) out run-del run-ins skipped)
    (dotimes (k len)
      (unless (eq (car (nth k ops)) 'eq)
        (cl-loop for x from (max 0 (- k context)) to (min (1- len) (+ k context))
                 do (aset keep x t))))
    (let ((flush (lambda ()
                   (when (or run-del run-ins)
                     (push (concat (and run-del (format "{-%s-}" (string-join (nreverse run-del) " ")))
                                   (and run-ins (format "{+%s+}" (string-join (nreverse run-ins) " "))))
                           out))
                   (setq run-del nil run-ins nil))))
      (dotimes (k len)
        (pcase (nth k ops)
          (`(del . ,w) (push w run-del))
          (`(ins . ,w) (push w run-ins))
          (`(eq . ,w)
           (funcall flush)
           (if (aref keep k)
               (progn (when skipped (push "…" out) (setq skipped nil)) (push w out))
             (setq skipped t)))))
      (funcall flush)
      (when (and skipped out) (push "…" out)))
    (string-join (nreverse out) " ")))

(defun nm-living-message (id old new)
  "The message that tells the session message ID went from OLD to NEW."
  (format "The user edited the document, 1 entry:\nuser %s: %s\nTreat this as the current document."
          id (nm-living-diff-compact old new)))

(defvar-keymap nm-living-mode-map
  "C-c C-c" #'nm-living-commit "C-c C-k" #'nm-living-discard)

(define-derived-mode nm-living-mode text-mode "Living"
  "Edit a message of yours: C-c C-c sends the word changes, C-c C-k drops them.")

(defun nm-living-edit ()
  "Edit the words of your message at point in a buffer of its own."
  (interactive)
  (pcase-let ((`(,role . ,block) (or (nm-rewind--at) (user-error "Not on one of your messages"))))
    (let ((buf (get-buffer-create (format "*nm:edit %s %s*" role (alist-get 'id block))))
          (text (string-trim (or (alist-get 'text block) ""))))
      (with-current-buffer buf
        (nm-living-mode)
        (erase-buffer) (insert text) (goto-char (point-min))
        (setq nm-living--role role nm-living--id (alist-get 'id block) nm-living--old text
              header-line-format "C-c C-c sends the word changes, C-c C-k drops them"))
      (pop-to-buffer buf))))

(defun nm-living-commit ()
  "Send the word changes of this message to its session, and close the buffer."
  (interactive)
  (let ((new (string-trim (buffer-string))))
    (when (string-empty-p new) (user-error "A message cannot be empty"))
    (if (equal (split-string new) (split-string nm-living--old))
        (message "Nothing changed")
      (nm-op-say nm-living--role (nm-living-message nm-living--id nm-living--old new))
      (message "Edit sent"))
    (quit-window t)))

(defun nm-living-discard ()
  "Drop the edit and close the buffer."
  (interactive)
  (quit-window t)
  (message "Edit discarded"))

(nm-app nm-living :commands ((nm-living-edit "e" "talk")))

(provide 'nm-living)
;;; nm-living.el ends here
