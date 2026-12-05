;;; neomoon-md-view.el --- Reading view for Markdown files opened on the stage -*- lexical-binding: t -*-

;; This is free and unencumbered software released into the public domain.

;;; Commentary:

;; A `.md' file shown on the stage (a `homun:open' pill, a `file:' link, the
;; dock) opens as a reading view, `*view: NAME*' in `neomoon-md-view-mode': the
;; transcript's Markdown renderer (`claude-transcript--fmt-markdown') draws the
;; file's text, so headings, bold, code, aligned tables, fenced code in its
;; language, mermaid diagrams, links and the optional emphasis hierarchy look as
;; they do in the transcript.  The view is read-only.
;;
;; `e' in the view shows the file's own buffer (markdown-mode, editable) in the
;; same window; `C-c e' there goes back.  When the file buffer reverts (auto-revert
;; of watch=1) or is saved, the view redraws and every window keeps its line.

;;; Code:

(require 'homun-obsolete)

(require 'subr-x)

(defvar claude-transcript--widget-message)
(defvar claude-transcript--widget-lines)
(declare-function claude-transcript-fmt-markdown "claude-transcript")

(defvar-local neomoon-md-view--file-buffer nil
  "The buffer visiting the file this view draws.")

(defvar-local neomoon-md-view--view-buffer nil
  "In a file buffer, the reading view of it.")

(defvar neomoon-md-view-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map special-mode-map)
    (define-key map (kbd "e") #'neomoon-md-view-edit)
    (define-key map (kbd "g") #'neomoon-md-view-refresh)
    map)
  "Keymap of `neomoon-md-view-mode'.")

(define-derived-mode neomoon-md-view-mode special-mode "MD-View"
  "Read-only reading view of a Markdown file.
\\<neomoon-md-view-mode-map>\\[neomoon-md-view-edit] edits the file, \\[neomoon-md-view-refresh] redraws."
  (setq-local truncate-lines nil)
  (visual-line-mode 1)
  (add-hook 'window-configuration-change-hook #'neomoon-md-view--resized nil t)  (add-to-invisibility-spec 'claude-transcript-markup))

(with-eval-after-load 'evil
  (declare-function evil-set-initial-state "evil")
  (evil-set-initial-state 'neomoon-md-view-mode 'motion))

(defvar neomoon-md-edit-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "C-c e") #'neomoon-md-view-show)
    map)
  "Keymap of `neomoon-md-edit-mode'.")

(define-minor-mode neomoon-md-edit-mode
  "In the editable buffer of a Markdown file, `C-c e' returns to its reading view."
  :lighter " View")

(defun neomoon-md-view-file-p (buffer)
  "Non-nil when BUFFER visits a Markdown file."
  (when-let* ((file (buffer-file-name buffer)))
    (string-match-p "\\.\\(?:md\\|markdown\\)\\'" file)))

(defun neomoon-md-view--lines (buffer)
  "An alist of (WINDOW . LINE), and (nil . LINE) for BUFFER's own point."
  (cons (cons nil (with-current-buffer buffer (line-number-at-pos)))
        (mapcar (lambda (window)
                  (cons window (with-current-buffer buffer
                                 (save-excursion (goto-char (window-point window))
                                                 (line-number-at-pos)))))
                (get-buffer-window-list buffer nil t))))

(defvar-local neomoon-md-view--width nil
  "The window width the view was drawn for.")

(defun neomoon-md-view--width (view)
  "The width tables are fitted to in VIEW: its narrowest window's, else nil."
  (when-let* ((windows (get-buffer-window-list view nil t)))
    (apply #'min (mapcar #'window-body-width windows))))

(defun neomoon-md-view--resized ()
  "Redraw the view when its windows' width is not the one it was drawn for.
Tables are fitted to the window, so a view drawn before it was shown, or in
a window since resized, never lets a table row wrap."
  (let ((width (neomoon-md-view--width (current-buffer))))
    (when (and width (not (eql width neomoon-md-view--width)))
      (neomoon-md-view--draw (current-buffer)))))

(defun neomoon-md-view--goto (line)
  "Move point to the start of LINE."
  (goto-char (point-min))
  (forward-line (1- line)))

(defun neomoon-md-view--draw (view)
  "Draw the file of VIEW into it, keeping point and every window's line."
  (require 'claude-transcript)
  (let* ((source (buffer-local-value 'neomoon-md-view--file-buffer view))
         (text (with-current-buffer source
                 (buffer-substring-no-properties (point-min) (point-max))))
         (lines (neomoon-md-view--lines view))
         (inhibit-read-only t)
         (claude-transcript--widget-message nil)
         (claude-transcript--widget-lines 0))
    (with-current-buffer view
      (setq neomoon-md-view--width (neomoon-md-view--width view))
      (erase-buffer)
      (insert (claude-transcript-fmt-markdown text))
      (set-buffer-modified-p nil)
      (neomoon-md-view--goto (cdr (assq nil lines)))
      (dolist (entry lines)
        (when (and (car entry) (window-live-p (car entry)))
          (save-excursion
            (neomoon-md-view--goto (cdr entry))
            (set-window-point (car entry) (point))))))))

(defun neomoon-md-view-refresh ()
  "Redraw the reading view from its file's buffer."
  (interactive)
  (let ((view (if (derived-mode-p 'neomoon-md-view-mode) (current-buffer) neomoon-md-view--view-buffer)))
    (when (buffer-live-p view)
      (neomoon-md-view--draw view))))

(defun neomoon-md-view--source-changed ()
  "Redraw the view of the current file buffer, after a revert or a save."
  (when (buffer-live-p neomoon-md-view--view-buffer)
    (neomoon-md-view--draw neomoon-md-view--view-buffer)))

(defun neomoon-md-view--source-killed ()
  "Kill the view of the current file buffer with it."
  (when (buffer-live-p neomoon-md-view--view-buffer)
    (kill-buffer neomoon-md-view--view-buffer)))

(defun neomoon-md-view-buffer (file-buffer)
  "Return the reading view of FILE-BUFFER, made and drawn when there is none.
FILE-BUFFER itself comes back when it is not a Markdown file."
  (if (not (neomoon-md-view-file-p file-buffer))
      file-buffer
    (let ((view (buffer-local-value 'neomoon-md-view--view-buffer file-buffer)))
      (unless (buffer-live-p view)
        (setq view (generate-new-buffer
                    (format "*view: %s*" (file-name-nondirectory (buffer-file-name file-buffer)))))
        (with-current-buffer view
          (neomoon-md-view-mode)
          (setq neomoon-md-view--file-buffer file-buffer))
        (with-current-buffer file-buffer
          (setq neomoon-md-view--view-buffer view)
          (neomoon-md-edit-mode 1)
          (add-hook 'after-revert-hook #'neomoon-md-view--source-changed nil t)
          (add-hook 'after-save-hook #'neomoon-md-view--source-changed nil t)
          (add-hook 'kill-buffer-hook #'neomoon-md-view--source-killed nil t))
        (neomoon-md-view--draw view))
      view)))

(defun neomoon-md-view--swap (from to)
  "Show TO in the window showing FROM, and select it."
  (let ((window (or (get-buffer-window from) (selected-window))))
    (set-window-buffer window to)
    (select-window window)))

(defun neomoon-md-view-edit ()
  "Edit the file of this reading view in its own buffer."
  (interactive)
  (let ((source neomoon-md-view--file-buffer))
    (unless (buffer-live-p source) (user-error "The file's buffer is gone"))
    (neomoon-md-view--swap (current-buffer) source)))

(defun neomoon-md-view-show ()
  "Return from the editable buffer to its reading view."
  (interactive)
  (let ((view (neomoon-md-view-buffer (current-buffer))))
    (neomoon-md-view--draw view)
    (neomoon-md-view--swap (current-buffer) view)))

(provide 'neomoon-md-view)
;;; neomoon-md-view.el ends here
