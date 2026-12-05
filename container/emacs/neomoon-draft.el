;;; neomoon-draft.el --- Unsent text of a box survives restarts -*- lexical-binding: t -*-

;; Like persistent-scratch (not packaged here, so not used): `neomoon-draft-attach' ties a buffer to a
;; KEY.  Its text is written to a file of that key after a pause (debounced) and on `kill-emacs-hook',
;; never while it is unchanged, atomically; an empty buffer gets its text back at attach.
;; `neomoon-draft-clear' (a successful send) drops the file and keeps the text in a ring of the last
;; `neomoon-draft-ring-size' drafts; `neomoon-draft-recover' brings one back into an empty buffer.

;;; Code:

(require 'homun-obsolete)

(require 'neomoon-paths)
(require 'neomoon-sched)
(require 'neomoon-data)
(require 'subr-x)
(require 'seq)

(defvar neomoon-draft-dir (neomoon-service-file "emacs/state/drafts/")
  "Where drafts are kept: KEY.txt the live one, KEY.ring the cleared ones.")
(defvar neomoon-draft-delay 1.5 "Seconds without a change before the draft is written.")
(defvar neomoon-draft-ring-size 5 "How many cleared drafts are kept per key.")

(defvar-local neomoon-draft--key nil "The key of this buffer's draft, or nil.")
(defvar-local neomoon-draft--saved nil "The text last written, or read, for this buffer.")

(defun neomoon-draft--file (key ext)
  (expand-file-name (concat (replace-regexp-in-string "[^[:alnum:]_.-]" "_" key) ext)
                    neomoon-draft-dir))

(defun neomoon-draft--write (file text)
  "Write TEXT to FILE through a temporary file and a rename."
  (neomoon-data-write-atomic file text))

(defun neomoon-draft--read (file)
  (with-temp-buffer
    (let ((coding-system-for-read 'utf-8-unix)) (insert-file-contents file))
    (buffer-string)))

(defun neomoon-draft--ring (key)
  "The cleared drafts of KEY, newest first."
  (let ((file (neomoon-draft--file key ".ring")))
    (when (file-readable-p file)
      (seq-filter #'stringp (neomoon-data-read-eld file)))))

(defun neomoon-draft--cancel ()
  (neomoon-sched-cancel (cons 'draft (current-buffer))))

(defun neomoon-draft-flush ()
  "Write the draft now unless it is unchanged; an empty one removes the file."
  (when neomoon-draft--key
    (neomoon-draft--cancel)
    (let ((text (buffer-substring-no-properties (point-min) (point-max)))
          (file (neomoon-draft--file neomoon-draft--key ".txt")))
      (unless (equal text neomoon-draft--saved)
        (if (string-empty-p text)
            (when (file-exists-p file) (delete-file file))
          (neomoon-draft--write file text))
        (setq neomoon-draft--saved text)))))

(defun neomoon-draft--changed (&rest _)
  (neomoon-draft--cancel)
  (let ((buffer (current-buffer)))
    (neomoon-sched-after-idle
     neomoon-draft-delay
     (lambda ()
       (when (buffer-live-p buffer)
         (with-current-buffer buffer (neomoon-draft-flush))))
     (cons 'draft buffer))))

(defun neomoon-draft--flush-all ()
  "On `kill-emacs-hook': flush every attached buffer."
  (dolist (buffer (buffer-list))
    (with-current-buffer buffer (neomoon-draft-flush))))

(defun neomoon-draft-attach (key)
  "Keep this buffer's text as the draft KEY; restore it when the buffer is empty."
  (setq neomoon-draft--key key)
  (let ((file (neomoon-draft--file key ".txt")))
    (cond ((/= (point-min) (point-max)) (setq neomoon-draft--saved nil))
          ((file-readable-p file)
           (let ((text (neomoon-draft--read file)))
             (insert text)
             (goto-char (point-max))
             (setq neomoon-draft--saved text)))
          (t (setq neomoon-draft--saved ""))))
  (add-hook 'after-change-functions #'neomoon-draft--changed nil t)
  (add-hook 'kill-buffer-hook #'neomoon-draft-flush nil t)
  (add-hook 'kill-emacs-hook #'neomoon-draft--flush-all))

(defun neomoon-draft-clear ()
  "The text was sent: remember it in the ring and drop the draft file."
  (when neomoon-draft--key
    (neomoon-draft--cancel)
    (let ((text (buffer-substring-no-properties (point-min) (point-max)))
          (file (neomoon-draft--file neomoon-draft--key ".txt")))
      (unless (string-blank-p text)
        (let ((ring (cons text (delete text (neomoon-draft--ring neomoon-draft--key))))
              (print-length nil) (print-level nil) (print-circle nil))
          (neomoon-draft--write (neomoon-draft--file neomoon-draft--key ".ring")
                              (prin1-to-string (seq-take ring neomoon-draft-ring-size)))))
      (when (file-exists-p file) (delete-file file))
      (setq neomoon-draft--saved ""))))

(defun neomoon-draft-recover (&optional n)
  "Put the Nth newest cleared draft (default 1) into the empty box."
  (interactive "p")
  (unless neomoon-draft--key (user-error "No draft here"))
  (unless (string-blank-p (buffer-string)) (user-error "The box has text: not restoring over it"))
  (let ((text (nth (1- (or n 1)) (neomoon-draft--ring neomoon-draft--key))))
    (unless text (user-error "No such cleared draft"))
    (erase-buffer)
    (insert text)))

(provide 'neomoon-draft)
;;; neomoon-draft.el ends here
