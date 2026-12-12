;;; neomoon-yours.el --- Yours: what waits on the user, an Org file, read only, kept current -*- lexical-binding: t -*-

;; The view picker's "Yours": what waits on the user (tests, merges, decisions), the
;; agents' Org file `neomoon-yours-file' (context/queues.org) in Org mode, read only
;; (`view-mode'), reverted when the file changes (`auto-revert-mode'), folded to
;; its first two heading levels (the projects and their entries).  Built-ins
;; only, no renderer of its own.

;;; Code:

(require 'neomoon-paths)
(require 'neomoon-layout)
(require 'autorevert)
(require 'view)
(require 'neomoon-yours-fx)

(declare-function org-content "org")

(defcustom neomoon-yours-file (neomoon-root-file "context/queues.org")
  "The Org file the Yours view shows."
  :type 'file :group 'neomoon-layout)

;; View mode's q leaves view mode (the file turns editable) and quits the window, which
;; may close the area: in this buffer q does nothing.
(declare-function org-back-to-heading "org")
(declare-function org-cut-subtree "org")
(declare-function claude-role-name "claude-identity")
(declare-function org-outline-level "org")

(defun neomoon-yours-done ()
  "Mark the entry at point done: remove it from the file and save.
A project heading (level 1) is never removed."
  (interactive)
  (save-excursion
    (org-back-to-heading t)
    (unless (> (org-outline-level) 1) (user-error "Not an entry"))
    (let* ((inhibit-read-only t)
           (pos (point))
           (entry (assoc (neomoon-yours--key-plain) (neomoon-yours-fx-entries)))
           (title (string-trim (buffer-substring (line-beginning-position) (line-end-position)))))
      (org-cut-subtree)
      (save-buffer)
      (neomoon-yours-fx-emit 'done (current-buffer) pos entry)
      (message "Done: %s" title))))

(declare-function org-get-heading "org")
(declare-function org-end-of-subtree "org")
(declare-function org-up-heading-safe "org")
(declare-function org-fold-show-subtree "org-fold")
(declare-function org-fold-hide-subtree "org-fold")
(defvar-local neomoon-yours--open nil
  "Keys (project/entry title) of the entries opened, kept across reverts.")

(defun neomoon-yours--key ()
  "The key of the entry at point: its project and its title."
  (save-excursion
    (org-back-to-heading t)
    (let ((title (org-get-heading nil nil nil nil)))
      (org-up-heading-safe)
      (concat (org-get-heading nil nil nil nil) "/" title))))

(defun neomoon-yours--key-plain ()
  "The key of the entry at point, without its TODO keyword.
As `neomoon-yours-fx-entries' has it."
  (save-excursion
    (org-back-to-heading t)
    (let ((title (org-get-heading t t t t)))
      (org-up-heading-safe)
      (concat (org-get-heading t t t t) "/" title))))

(defun neomoon-yours--has-body-p ()
  "Non-nil when the entry at point has text or subheadings under its heading."
  (save-excursion
    (org-back-to-heading t)
    (end-of-line)
    (let ((end (save-excursion (org-end-of-subtree t t) (point))))
      (string-match-p "[^ \t\n]" (buffer-substring (point) end)))))

(defun neomoon-yours-toggle ()
  "TAB: open or close the description of the entry at point."
  (interactive)
  (unless (ignore-errors (org-back-to-heading t) (= (org-outline-level) 2))
    (user-error "Not an entry"))
  (let ((key (neomoon-yours--key)))
    (cond
     ((not (neomoon-yours--has-body-p)) (message "No description"))
     ((member key neomoon-yours--open)
      (setq neomoon-yours--open (delete key neomoon-yours--open))
      (org-fold-hide-subtree))
     (t (push key neomoon-yours--open)
        (org-fold-show-subtree)))))

(defun neomoon-yours--reopen ()
  "Open again the entries the user opened."
  (save-excursion
    (dolist (key neomoon-yours--open)
      (goto-char (point-min))
      (while (re-search-forward "^\\*\\* " nil t)
        (when (and (equal key (neomoon-yours--key)) (neomoon-yours--has-body-p))
          (org-fold-show-subtree))))))

;; A TEST entry's body holds [[queuetest:][▶ Start test]]: a button that asks the manager to start
;; what the test needs; the manager then says what to do.
(declare-function claude-transcript--widget-send "claude-transcript-widgets")
(declare-function org-link-set-parameters "ol")
(declare-function org-get-todo-state "org")

(defun neomoon-yours-test-message ()
  "The message asking the manager to start the test of the entry at point."
  (format "[queues/test %s]" (neomoon-yours--key-plain)))

(defun neomoon-yours-start-test (&rest _)
  "Ask the manager to start what the test of the entry at point needs."
  (interactive)
  (let ((text (neomoon-yours-test-message)))
    (unless (fboundp 'claude-transcript--widget-send)
      (require 'claude-transcript-widgets))
    (claude-transcript--widget-send
     text (lambda (&rest _) (message "Asked %s to start the test" (claude-role-name "manager")))
     (lambda (&rest _) (message "Could not ask for the test")))))

(defun neomoon-yours-test-at-point ()
  "s: start the test of the TEST entry at point."
  (interactive)
  (unless (ignore-errors (save-excursion (org-back-to-heading t)
                                         (and (= (org-outline-level) 2)
                                              (equal (org-get-todo-state) "TEST"))))
    (user-error "Not a TEST entry"))
  (neomoon-yours-start-test))

(require 'ol)
(require 'neomoon-button nil t)
(org-link-set-parameters "queuetest" :follow #'neomoon-yours-start-test
                         :face 'neomoon-button-primary)

(defvar-keymap neomoon-yours-mode-map "q" #'ignore "d" #'neomoon-yours-done)
(define-minor-mode neomoon-yours-mode
  "Keys of the Yours buffer.
q is harmless; d marks the entry at point done, which removes it; s asks
the manager to start the test of a TEST entry."
  :keymap neomoon-yours-mode-map)
(declare-function evil-make-overriding-map "evil-core")
(declare-function evil-normalize-keymaps "evil-core")
(with-eval-after-load 'evil
  (evil-make-overriding-map neomoon-yours-mode-map nil))
;; `defvar-keymap' keeps an existing map, so a reload must bind new keys itself
(keymap-set neomoon-yours-mode-map "d" #'neomoon-yours-done)
(keymap-set neomoon-yours-mode-map "s" #'neomoon-yours-test-at-point)
(keymap-set neomoon-yours-mode-map "TAB" #'neomoon-yours-toggle)
(keymap-set neomoon-yours-mode-map "<tab>" #'neomoon-yours-toggle)

(declare-function claude-header "claude")
(declare-function org-indent-mode "org-indent")

(defun neomoon-yours--style ()
  "Style the buffer like Next, once per mode set-up: no stars, plain lines,
a project in bold, labelled through `claude-header'."
  (unless (local-variable-p 'org-hide-leading-stars)
    (setq-local org-hide-leading-stars t
                header-line-format (when (require 'claude nil t)
                                     (claude-header "Yours" "TAB open · d done · s start test")))
    (org-indent-mode 1)
    (face-remap-add-relative 'org-level-1 :inherit 'bold :height 1.0 :foreground 'unspecified)
    (face-remap-add-relative 'org-level-2 :inherit 'default :height 1.0 :foreground 'unspecified)))

(defun neomoon-yours--tidy ()
  "Narrow to the first heading (the #+ lines stay hidden) and fold to two levels."
  (neomoon-yours--style)
  (widen)
  (goto-char (point-min))
  (when (re-search-forward "^\\*" nil t)
    (narrow-to-region (line-beginning-position) (point-max)))
  (org-content 2)
  (neomoon-yours--reopen)
  (goto-char (point-min)))

(defun neomoon-yours-buffer ()
  "The buffer of `neomoon-yours-file': Org, read only, auto-reverted, folded."
  (let ((buffer (find-file-noselect neomoon-yours-file)))
    (with-current-buffer buffer
      (unless (derived-mode-p 'org-mode) (org-mode))
      (unless auto-revert-mode (auto-revert-mode 1))
      (add-hook 'after-revert-hook #'neomoon-yours--tidy nil t)
      (neomoon-yours-fx-setup)
      (unless (buffer-narrowed-p) (neomoon-yours--tidy))
      (unless view-mode (view-mode 1))
      (neomoon-yours-mode 1)
      (when (fboundp 'evil-normalize-keymaps) (evil-normalize-keymaps)))
    buffer))

(defun neomoon-yours--p (buffer)
  "Non-nil when BUFFER visits `neomoon-yours-file'."
  (when-let* ((file (buffer-file-name buffer)))
    (file-equal-p file neomoon-yours-file)))

(defun neomoon-yours--ensure-mode ()
  "Turn `neomoon-yours-mode' on in a buffer visiting `neomoon-yours-file'.
Run after a find-file or a mode change (a revert's `normal-mode' resets
the buffer-local mode), so \`d' works however the buffer was visited."
  (when (and (not neomoon-yours-mode) (neomoon-yours--p (current-buffer)))
    (neomoon-yours-mode 1)
    (when (fboundp 'evil-normalize-keymaps) (evil-normalize-keymaps))))
(add-hook 'find-file-hook #'neomoon-yours--ensure-mode)
(add-hook 'after-change-major-mode-hook #'neomoon-yours--ensure-mode)

(defun neomoon-yours-picker-entry ()
  "The view picker's entry (point `picker-views')."
  (list "Yours" "🚦" #'neomoon-yours-buffer #'neomoon-yours--p "Views"))

(provide 'neomoon-yours)
;;; neomoon-yours.el ends here
