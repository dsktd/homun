;;; neomoon-doc.el --- A rich-document view of Org files -*- lexical-binding: t -*-

;; `neomoon-doc-mode' makes an Org plan read like a formatted document: proportional text, graded
;; headings, a centred column and no markup noise.  Code, tables and meta lines stay monospace.
;; All of it is buffer-local; turning the mode off restores the buffer.

;;; Code:

(require 'face-remap)
(require 'cl-lib)
(require 'seq)
(require 'org)

(declare-function org-modern-mode "org-modern")
(defvar org-modern-mode)

(defgroup neomoon-doc nil "Rich-document view of Org files." :group 'org)

(defcustom neomoon-doc-width 80 "Columns of the centred text column." :type 'integer)

(defcustom neomoon-doc-directory "~/claude/design/"
  "Org files under this directory get `neomoon-doc-mode' when opened."
  :type 'directory)

(defconst neomoon-doc--heading-scales '(1.6 1.4 1.25 1.15 1.1 1.05 1.0 1.0)
  "Height scale of `org-level-1' to `org-level-8'.")

(defconst neomoon-doc--fixed-faces
  '(org-code org-verbatim org-block org-block-begin-line org-block-end-line org-table
    org-formula org-meta-line org-checkbox org-date org-special-keyword org-drawer)
  "Faces kept monospace.")

;; The user's own typing gets `neomoon-doc-user-text' as an overlay (never saved).
(defface neomoon-doc-user-text
  '((((background dark)) :foreground "#9ecbff")
    (t :foreground "#0b5cad"))
  "Text the user typed in a document, apart from the document's own text."
  :group 'neomoon-doc)

(defvar neomoon-doc-inhibit-user-text nil
  "Non-nil while an agent's edit runs: its text is not the user's.")

(defvar-local neomoon-doc--cookies nil "Face-remap cookies of this buffer.")
(defvar-local neomoon-doc--modern nil "Non-nil when this mode turned `org-modern-mode' on.")

(defun neomoon-doc--margins (&rest _)
  "Centre the column of `neomoon-doc-width' in each window showing this buffer."
  (dolist (win (get-buffer-window-list nil nil t))
    (let ((m (max 0 (/ (- (window-total-width win) neomoon-doc-width) 2))))
      (set-window-margins win m m))))

(defun neomoon-doc--track (beg end len)
  "Mark BEG..END as the user's when a user command inserted it.
LEN is the length replaced; reverts, undo and agent edits do not count."
  (when (and this-command (> end beg) (= len 0)
             (not neomoon-doc-inhibit-user-text) (not undo-in-progress)
             (not revert-buffer-in-progress))
    (let ((ov (seq-find (lambda (o) (and (overlay-get o 'neomoon-doc-user)
                                         (= (overlay-end o) beg)))
                        (overlays-at (max (point-min) (1- beg))))))
      (if ov
          (move-overlay ov (overlay-start ov) end)
        (setq ov (make-overlay beg end nil nil nil))
        (overlay-put ov 'neomoon-doc-user t)
        (overlay-put ov 'face 'neomoon-doc-user-text)
        (overlay-put ov 'evaporate t)))))

(defun neomoon-doc--enable ()
  "Turn the view on in the current buffer."
  (setq neomoon-doc--cookies
        (append
         (cl-loop for scale in neomoon-doc--heading-scales
                  for n from 1
                  collect (face-remap-add-relative (intern (format "org-level-%d" n))
                                                   :height scale :inherit 'variable-pitch))
         (mapcar (lambda (f) (face-remap-add-relative f :inherit 'fixed-pitch))
                 neomoon-doc--fixed-faces)))
  (setq-local org-hide-emphasis-markers t org-link-descriptive t)
  (when (and (fboundp 'org-modern-mode) (not (bound-and-true-p org-modern-mode)))
    (org-modern-mode 1)
    (setq neomoon-doc--modern t))
  (variable-pitch-mode 1)
  (visual-line-mode 1)
  (add-hook 'after-change-functions #'neomoon-doc--track nil t)
  (add-hook 'window-size-change-functions #'neomoon-doc--margins nil t)
  (add-hook 'window-configuration-change-hook #'neomoon-doc--margins nil t)
  (neomoon-doc--margins)
  (when (derived-mode-p 'org-mode) (font-lock-flush)))

(defun neomoon-doc--disable ()
  "Turn the view off in the current buffer."
  (remove-hook 'after-change-functions #'neomoon-doc--track t)
  (dolist (o (overlays-in (point-min) (point-max)))
    (when (overlay-get o 'neomoon-doc-user) (delete-overlay o)))
  (remove-hook 'window-size-change-functions #'neomoon-doc--margins t)
  (remove-hook 'window-configuration-change-hook #'neomoon-doc--margins t)
  (dolist (win (get-buffer-window-list nil nil t)) (set-window-margins win nil nil))
  (mapc #'face-remap-remove-relative neomoon-doc--cookies)
  (setq neomoon-doc--cookies nil)
  (kill-local-variable 'org-hide-emphasis-markers)
  (kill-local-variable 'org-link-descriptive)
  (when neomoon-doc--modern (org-modern-mode -1))
  (setq neomoon-doc--modern nil)
  (variable-pitch-mode -1)
  (visual-line-mode -1)
  (when (derived-mode-p 'org-mode) (font-lock-flush)))

;;;###autoload
(define-minor-mode neomoon-doc-mode
  "Show this Org buffer as a formatted document.
Proportional text, graded headings, a centred column, hidden emphasis
markers and link descriptions; code, tables and meta lines stay monospace."
  :lighter " Doc"
  (if neomoon-doc-mode (neomoon-doc--enable) (neomoon-doc--disable)))

(defun neomoon-doc-plan-p (&optional buffer)
  "Non-nil when BUFFER (default current) has a `#+PLAN:' keyword line.
A value of nil or off (any case) means no."
  (with-current-buffer (or buffer (current-buffer))
    (save-excursion
      (save-restriction
        (widen)
        (goto-char (point-min))
        (let ((case-fold-search t) found)
          (while (and (not found)
                      (re-search-forward "^#\\+PLAN:[ \t]*\\(.*?\\)[ \t]*$" nil t))
            (unless (member (downcase (match-string 1)) '("nil" "off"))
              (setq found t)))
          found)))))

(defun neomoon-doc--maybe ()
  "Turn on `neomoon-doc-mode' for a plan document.
That is an Org file under `neomoon-doc-directory' or with a `#+PLAN:' line."
  (when (and buffer-file-name (derived-mode-p 'org-mode)
             (or (file-in-directory-p buffer-file-name
                                      (expand-file-name neomoon-doc-directory))
                 (neomoon-doc-plan-p)))
    (neomoon-doc-mode 1)
    (when (neomoon-doc-plan-p) (require 'neomoon-plan nil t))))

(add-hook 'org-mode-hook #'neomoon-doc--maybe)

(provide 'neomoon-doc)
;;; neomoon-doc.el ends here
