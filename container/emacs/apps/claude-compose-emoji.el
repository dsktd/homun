;;; claude-compose-emoji.el --- Emoji picker in the compose boxes: type :sal -*- coding: utf-8; lexical-binding: t -*-

;; A completion-at-point function for `:' plus two or more characters, only at the start of a line or
;; after whitespace or an opening bracket (so "19:30", "note:" and URLs never trigger).  Candidates come
;; from Emacs's own emoji names (`emoji--names') and a small alias table; the glyph is the annotation.
;; The last `claude-compose-emoji-recent-size' emoji picked rank first and persist in the state dir.
;; Typing the trigger opens the completion (vertico, corfu or the plain completion buffer); RET or TAB replaces
;; the `:query' with the glyph.  Used by the desktop compose box and the phone's.

(require 'neomoon-paths)
(require 'neomoon-data)
(require 'subr-x)
(require 'seq)
(require 'cl-lib)

(defvar emoji--names)

(defgroup claude-compose-emoji nil "Emoji picker in the compose boxes." :group 'tools)

(defcustom claude-compose-emoji-enabled t
  "Non-nil: typing `:' and two letters in a compose box offers emoji."
  :type 'boolean)

(defcustom claude-compose-emoji-recent-size 30 "How many recently used emoji rank first."
  :type 'integer)

(defvar claude-compose-emoji-recent-file
  (expand-file-name "state/emoji-recent" (bound-and-true-p claude-service-dir))
  "Where the recently used emoji are kept, as one Lisp list of names.")

(defconst claude-compose-emoji-aliases
  '(("salute" . "🫡") ("o7" . "🫡") ("+1" . "👍") ("thumbsup" . "👍") ("tada" . "🎉")
    ("eyes" . "👀") ("fire" . "🔥") ("check" . "✅"))
  "Common short codes and their emoji.")

(defvar claude-compose-emoji--table nil "Name (underscored) to glyph, built on first use.")
(defvar claude-compose-emoji--recent 'unread
  "Recent names, newest first; `unread' before the file is read.")

(defun claude-compose-emoji--names ()
  "The name to glyph table: aliases and Emacs's emoji names.
Skin-tone variants are left out."
  (or claude-compose-emoji--table
      (let ((table (make-hash-table :test 'equal)))
        (when (require 'emoji nil t)
          (ignore-errors (emoji--init))
          (when (hash-table-p (bound-and-true-p emoji--names))
            (maphash (lambda (glyph name)
                       (unless (string-match-p "skin tone" name)
                         (puthash (string-replace " " "_" name) glyph table)))
                     emoji--names)))
        (dolist (alias claude-compose-emoji-aliases) (puthash (car alias) (cdr alias) table))
        (setq claude-compose-emoji--table table))))

(defun claude-compose-emoji--recent ()
  "The recent names, read from the file on first use."
  (when (eq claude-compose-emoji--recent 'unread)
    (setq claude-compose-emoji--recent
          (seq-filter #'stringp (neomoon-data-read-eld claude-compose-emoji-recent-file))))
  claude-compose-emoji--recent)

(defun claude-compose-emoji--remember (name)
  "Put NAME first among the recent emoji and save the list."
  (setq claude-compose-emoji--recent
        (seq-take (cons name (delete name (claude-compose-emoji--recent)))
                  claude-compose-emoji-recent-size))
  (neomoon-data-write-eld claude-compose-emoji-recent-file claude-compose-emoji--recent))

(defun claude-compose-emoji--bounds ()
  "The `:' position and the end of its query at point.
Nil when it must not trigger."
  (save-excursion
    (let ((end (point)))
      (skip-chars-backward "[:alnum:]_+-")
      (when (and (eq (char-before) ?:)
                 (>= (- end (point)) 2)
                 (or (= (1- (point)) (line-beginning-position))
                     (memq (char-before (1- (point))) '(?\s ?\t ?\( ?\[ ?\{))))
        (cons (1- (point)) end)))))

(defun claude-compose-emoji--sort (names)
  "NAMES with the recent ones first, the rest alphabetical."
  (let ((recent (claude-compose-emoji--recent)))
    (sort (copy-sequence names)
          (lambda (a b)
            (let ((ra (seq-position recent a)) (rb (seq-position recent b)))
              (cond ((and ra rb) (< ra rb)) (ra t) (rb nil) (t (string< a b))))))))

(defun claude-compose-emoji-capf ()
  "Completion at point for `:name'.
Offers emoji, replacing the `:query' with the glyph."
  (when claude-compose-emoji-enabled
    (when-let* ((bounds (claude-compose-emoji--bounds))
                (table (claude-compose-emoji--names)))
      (let ((start (1+ (car bounds))))
        (list start (cdr bounds)
              (lambda (string pred action)
                (if (eq action 'metadata)
                    '(metadata (category . emoji)
                               (display-sort-function . claude-compose-emoji--sort)
                               (cycle-sort-function . claude-compose-emoji--sort))
                  (complete-with-action action table string pred)))
              :annotation-function
              (lambda (name) (when-let* ((glyph (gethash name table))) (concat " " glyph)))
              :exclusive 'no
              :exit-function
              (lambda (name status)
                (when (memq status '(finished sole exact))
                  (when-let* ((glyph (gethash name table)))
                    (delete-region (1- start) (point))
                    (insert glyph)
                    (claude-compose-emoji--remember name)))))))))

(defun claude-compose-emoji--typed ()
  "After a typed character: complete the `:query' at point (vertico, corfu or the
plain completion buffer, whatever `completion-in-region' is)."
  (when (and claude-compose-emoji-enabled (claude-compose-emoji--bounds)
             (not (bound-and-true-p completion-in-region-mode)))
    (completion-at-point)))

(define-minor-mode claude-compose-emoji-mode
  "Offer emoji for `:query' in this buffer."
  :lighter nil
  (if claude-compose-emoji-mode
      (progn (add-hook 'completion-at-point-functions #'claude-compose-emoji-capf nil t)
             (add-hook 'post-self-insert-hook #'claude-compose-emoji--typed nil t))
    (remove-hook 'completion-at-point-functions #'claude-compose-emoji-capf t)
    (remove-hook 'post-self-insert-hook #'claude-compose-emoji--typed t)))

(provide 'claude-compose-emoji)
;;; claude-compose-emoji.el ends here
