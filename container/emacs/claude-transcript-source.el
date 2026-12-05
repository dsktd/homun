;;; claude-transcript-source.el --- the raw source of a transcript message -*- lexical-binding: t -*-
;; gS on a message opens `*source: <uuid8>*' in the stage region: the text exactly as stored in
;; the session file.  t switches to the whole JSON record, pretty-printed; q closes it.
(require 'json)
(require 'subr-x)
(require 'neomoon-apps)
(declare-function neomoon-layout-pop "neomoon-layout")
(declare-function evil-set-initial-state "evil-core")
(declare-function evil-define-key* "evil-core")
(declare-function claude-header "claude")
(defvar claude-transcript--file)
(defvar neomoon-label-state)

(defvar-local claude-transcript-source--entry nil "The record shown, an alist.")
(defvar-local claude-transcript-source--full nil "Non-nil while the whole record shows.")
(defvar-local claude-transcript-source--origin nil "The window to go back to on q.")

(defun claude-transcript-source--text (entry)
  "The message text of ENTRY exactly as stored, blocks joined by a blank line."
  (let ((content (alist-get 'content (alist-get 'message entry))))
    (if (stringp content) content
      (string-join
       (delq nil (mapcar (lambda (block)
                           (or (alist-get 'text block) (alist-get 'thinking block)
                               (and (alist-get 'type block)
                                    (json-encode block))))
                         (append content nil)))
       "\n\n"))))

(defun claude-transcript-source--draw ()
  "Fill the buffer with the text or the whole record."
  (let ((inhibit-read-only t) (entry claude-transcript-source--entry))
    (erase-buffer)
    (insert (if claude-transcript-source--full
                (with-temp-buffer
                  (insert (json-encode entry))
                  (json-pretty-print-buffer)
                  (buffer-string))
              (claude-transcript-source--text entry))
            "\n")
    (goto-char (point-min))
    ;; No header line: the buffer name is the message, the form shown is its label state
    (when (fboundp 'claude-header)
      (claude-header "Source" "t message text or whole JSON record · q close"))
    (setq-local neomoon-label-state
                (list (propertize (if claude-transcript-source--full " · whole JSON record" " · message text")
                                  'face 'shadow)))))

(defun claude-transcript-source-toggle ()
  "Switch between the message text and the whole JSON record."
  (interactive)
  (setq claude-transcript-source--full (not claude-transcript-source--full))
  (claude-transcript-source--draw))

(defun claude-transcript-source-quit ()
  "Close the source buffer and go back to where it was opened."
  (interactive)
  (let ((origin claude-transcript-source--origin))
    (kill-buffer (current-buffer))
    (when (window-live-p origin) (select-window origin))))

(defvar claude-transcript-source-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map "t" #'claude-transcript-source-toggle)
    (define-key map "q" #'claude-transcript-source-quit)
    map))

(define-derived-mode claude-transcript-source-mode special-mode "Source"
  "The raw source of one transcript message.")
(with-eval-after-load 'evil
  (evil-set-initial-state 'claude-transcript-source-mode 'motion)
  (evil-define-key* 'motion claude-transcript-source-mode-map
    (kbd "t") #'claude-transcript-source-toggle (kbd "q") #'claude-transcript-source-quit))

;;;###autoload
(defun claude-transcript-view-source ()
  "Show the raw source of the message at point, read from the session file."
  (interactive)
  (let* ((uuid (or (neomoon-apps-first 'source-uuid) (user-error "No message here")))
         (entry (or (neomoon-apps-first 'source-entry claude-transcript--file uuid)
                    (user-error "Not in the session file: %s" uuid)))
         (origin (selected-window))
         (buffer (get-buffer-create (format "*source: %s*" (substring uuid 0 (min 8 (length uuid)))))))
    (with-current-buffer buffer
      (claude-transcript-source-mode)
      (setq claude-transcript-source--entry entry claude-transcript-source--full nil
            claude-transcript-source--origin origin)
      (claude-transcript-source--draw))
    (unless (and (fboundp 'neomoon-layout-pop) (neomoon-layout-pop buffer))
      (pop-to-buffer buffer))))

(provide 'claude-transcript-source)
;;; claude-transcript-source.el ends here
