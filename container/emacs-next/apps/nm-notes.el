;;; nm-notes.el --- Capture a note into context/notes.org, with no AI -*- lexical-binding: t -*-

;; `nm-notes-capture' opens a small window at the bottom of the frame.
;; C-c C-c files what was typed as the newest entry of context/notes.org
;; (plain Org: `* YYYY-MM-DD HH:MM first line' and the rest as its body,
;; at the top of the file, below its #+ lines) and C-c C-k throws it away.
;; Nothing is sent anywhere: the manager reads new entries only when asked
;; (P4: the user's words go where they said).  `nm-notes-add' is the one
;; writer.  The file is read through `nm-source-text' (P1) and a file that
;; cannot be read is left alone.  The old child-frame popup is not ported:
;; a window is what every shape of the frame can show (P11).

;;; Code:

(require 'subr-x)
(require 'nm-paths)
(require 'nm-apps)
(require 'nm-source)

(declare-function evil-insert-state "evil-states")

(defun nm-notes-file ()
  "The Org file notes are filed in, newest first."
  (nm-root-file "context/notes.org"))

(defun nm-notes-add (title &optional body)
  "File a note with heading TITLE and text BODY at the top of the notes file.
Create the file when missing.  Return the heading line."
  (let* ((title (string-trim (replace-regexp-in-string "[\n\r]+" " " title)))
         (body (string-trim-right (or body "")))
         (heading (format "* %s %s" (format-time-string "%Y-%m-%d %H:%M") title))
         (file (nm-notes-file))
         (old (if (file-exists-p file) (nm-source-text file) ""))
         (at (progn (string-match "\\`\\(?:#\\+.*\n?\\)*" old) (match-end 0)))
         (coding-system-for-write 'utf-8-unix))
    (when (string-empty-p title) (user-error "A note needs a first line"))
    (make-directory (file-name-directory file) t)
    (write-region
     (concat (substring old 0 at)
             (if (string-match-p "[^\n]\\'" (substring old 0 at)) "\n" "")
             heading "\n"
             ;; a leading star in the body would read as a heading
             (if (string-empty-p body) ""
               (concat (replace-regexp-in-string "^\\(\\*+ \\)" ",\\1" body) "\n"))
             (substring old at))
     nil file nil 'silent)
    heading))

(defvar-keymap nm-notes-mode-map
  "C-c C-c" #'nm-notes-submit "C-c C-k" #'nm-notes-cancel)

(define-derived-mode nm-notes-mode text-mode "Note"
  "Capture buffer: C-c C-c files the note, C-c C-k cancels."
  (setq-local header-line-format " New note: C-c C-c files, C-c C-k cancels"))

(defun nm-notes-cancel ()
  "Throw the note away."
  (interactive)
  (quit-window t)
  (message "Note discarded"))

(defun nm-notes-submit ()
  "File the note in this buffer and close its window.
A note that cannot be filed stays in the buffer (P4)."
  (interactive)
  (let* ((lines (split-string (string-trim (buffer-string)) "\n"))
         (heading (nm-notes-add (car lines) (string-join (cdr lines) "\n"))))
    (quit-window t)
    (message "Filed: %s" heading)))

(defun nm-notes-capture ()
  "Open the capture window: an empty note at the bottom of the frame."
  (interactive)
  (let ((buf (get-buffer-create "*nm:note*")))
    (with-current-buffer buf (nm-notes-mode) (erase-buffer))
    (pop-to-buffer buf '(display-buffer-at-bottom (window-height . 10)))
    (when (bound-and-true-p evil-local-mode) (evil-insert-state))))

(nm-app nm-notes :commands ((nm-notes-capture "n" "talk")))

(provide 'nm-notes)
;;; nm-notes.el ends here
