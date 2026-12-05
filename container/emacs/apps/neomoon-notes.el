;;; neomoon-notes.el --- Capture a note into context/notes.org, with no AI -*- lexical-binding: t -*-
;; SPDX-License-Identifier: Unlicense

;; SPC n n opens a small multi-line popup (a child frame with the shared popup look, see
;; `neomoon-popup'; a plain window on the phone or a terminal).  C-c C-c files what was typed as
;; the newest entry of `neomoon-notes-file' (plain Org: `* YYYY-MM-DD HH:MM first line' and the
;; rest as its body, at the top of the file) and C-c C-k throws it away.  Nothing is sent
;; anywhere: the manager reads new entries only when asked.  `neomoon-notes-add' is the one
;; writer; the Scribe (`neomoon-scribe') uses it too.

;;; Code:

(require 'subr-x)
(require 'neomoon-paths)
(require 'neomoon-popup)

(defcustom neomoon-notes-file (neomoon-root-file "context/notes.org")
  "The Org file notes are filed in, newest first." :type 'file :group 'neomoon-popup)
(defcustom neomoon-notes-width 56 "Columns of the capture popup." :type 'integer :group 'neomoon-popup)
(defcustom neomoon-notes-height 10 "Lines of the capture popup." :type 'integer :group 'neomoon-popup)

(defun neomoon-notes--escape (body)
  "BODY with a leading star on any line protected, so it is not read as a heading."
  (replace-regexp-in-string "^\\(\\*+ \\)" ",\\1" body))

(defun neomoon-notes-add (title &optional body)
  "File a note with heading TITLE and text BODY at the top of `neomoon-notes-file'.
Create the file when missing.  Return the heading line."
  (let* ((title (string-trim (replace-regexp-in-string "[\n\r]+" " " title)))
         (body (string-trim-right (or body "")))
         (heading (format "* %s %s" (format-time-string "%Y-%m-%d %H:%M") title)))
    (when (string-empty-p title) (user-error "A note needs a first line"))
    (make-directory (file-name-directory neomoon-notes-file) t)
    (with-temp-buffer
      (when (file-exists-p neomoon-notes-file) (insert-file-contents neomoon-notes-file))
      (goto-char (point-min))
      (while (and (not (eobp)) (looking-at "#\\+")) (forward-line 1))
      (unless (or (bobp) (bolp)) (insert "\n"))
      (insert heading "\n" (if (string-empty-p body) "" (concat (neomoon-notes--escape body) "\n")))
      (let ((coding-system-for-write 'utf-8-unix))
        (write-region nil nil neomoon-notes-file nil 'silent)))
    heading))

;;;; The popup

(defvar neomoon-notes--frame nil "The capture popup's child frame, or nil.")
(defvar neomoon-notes--from nil "The window selected when the popup opened.")

(defvar neomoon-notes-mode-map
  (let ((m (make-sparse-keymap)))
    (define-key m (kbd "C-c C-c") #'neomoon-notes-submit)
    (define-key m (kbd "C-c C-k") #'neomoon-notes-cancel)
    m))

(define-derived-mode neomoon-notes-mode text-mode "Note"
  "Capture buffer: C-c C-c files the note, C-c C-k cancels."
  (setq-local header-line-format " New note: C-c C-c files, C-c C-k cancels"))

(declare-function evil-local-set-key "evil-core")
(declare-function evil-insert-state "evil-states")
(declare-function evil-local-mode "evil")

(defun neomoon-notes--evil ()
  "With evil on: insert state, and the two keys in every state."
  (when (bound-and-true-p evil-mode)
    (evil-local-mode 1)
    (dolist (state '(insert normal motion emacs))
      (evil-local-set-key state (kbd "C-c C-c") #'neomoon-notes-submit)
      (evil-local-set-key state (kbd "C-c C-k") #'neomoon-notes-cancel))
    (evil-insert-state)))

(defun neomoon-notes--popup-p ()
  "Non-nil where a child frame fits: a graphic frame that is not the phone."
  (and (display-graphic-p) (not (bound-and-true-p claude-transcript-phone))))

(defun neomoon-notes--close ()
  "Close the popup and give focus back."
  (let ((frame neomoon-notes--frame) (from neomoon-notes--from)
        (buf (get-buffer " *neomoon-note*")))
    (setq neomoon-notes--frame nil neomoon-notes--from nil)
    (cond ((frame-live-p frame) (delete-frame frame))
          ((and buf (get-buffer-window buf)) (quit-window nil (get-buffer-window buf))))
    (when buf (kill-buffer buf))
    (when (window-live-p from)
      (select-frame-set-input-focus (window-frame from))
      (select-window from))))

(defun neomoon-notes-cancel ()
  "Throw the note away."
  (interactive)
  (neomoon-notes--close)
  (message "Note discarded"))

(defun neomoon-notes-submit ()
  "File the note in this buffer and close the popup."
  (interactive)
  (let* ((lines (split-string (string-trim (buffer-string)) "\n"))
         (heading (neomoon-notes-add (car lines) (string-join (cdr lines) "\n"))))
    (neomoon-notes--close)
    (message "Filed: %s" heading)))

(defun neomoon-notes--make-frame ()
  "A child frame with the shared popup look."
  (let ((colour (lambda (name fallback)
                  (or (and (fboundp 'neomoon-facelift-colour) (neomoon-facelift-colour name)) fallback))))
    (make-frame `((parent-frame . ,(selected-frame)) (width . ,neomoon-notes-width)
                  (height . ,neomoon-notes-height) (minibuffer . nil) (undecorated . t)
                  (no-other-frame . t) (internal-border-width . 10) (child-frame-border-width . 1)
                  (alpha-background . 92) (menu-bar-lines . 0) (tool-bar-lines . 0)
                  (tab-bar-lines . 0) (vertical-scroll-bars . nil)
                  (background-color . ,(funcall colour 'surf "#1f2228"))
                  (border-color . ,(funcall colour 'line "#2c3038"))
                  ,@(neomoon-popup-parameters)))))

;;;###autoload
(defun neomoon-notes-capture ()
  "Open the capture popup (a window on the phone or a terminal)."
  (interactive)
  (neomoon-notes--close)
  (setq neomoon-notes--from (selected-window))
  (let ((buf (get-buffer-create " *neomoon-note*")))
    (with-current-buffer buf
      (neomoon-notes-mode)
      (erase-buffer)
      (neomoon-notes--evil))
    (if (neomoon-notes--popup-p)
        (let* ((frame (setq neomoon-notes--frame (neomoon-notes--make-frame)))
               (win (frame-root-window frame))
               (parent (frame-parent frame)))
          (set-window-buffer win buf)
          (set-window-dedicated-p win t)
          (set-frame-position frame (max 8 (/ (- (frame-pixel-width parent) (frame-pixel-width frame)) 2))
                              (max 8 (/ (frame-pixel-height parent) 5)))
          (select-frame-set-input-focus frame)
          (select-window win))
      (select-window (display-buffer-at-bottom buf '((window-height . 10)))))))

(provide 'neomoon-notes)
;;; neomoon-notes.el ends here
