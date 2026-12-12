;;; neomoon-describe.el --- A buffer that becomes what you describe -*- lexical-binding: t -*-

;; `neomoon-describe-buffer' (SPC o n) opens a fresh buffer and focuses it.  Write what the
;; buffer should be ("a bar of today's usage", "a checklist for a release"), then C-c C-c:
;; the description goes to the manager's ask service (the one `neomoon-ask' uses) and the
;; buffer becomes its answer.  C-c C-k cancels.
;;
;; The answer is data, never code: a widgetry scene (read by `widgetry-scene-read', never
;; evaluated) or plain text.  A description that needs code gets a proposal as text to review.
;; The description stays in the buffer: g asks again, e edits it.

;;; Code:

(require 'subr-x)
(require 'neomoon-haiku)
(require 'neomoon-ask)

(declare-function widgetry-scene-read "widgetry-scene")
(declare-function widgetry-scene-insert "widgetry-scene")
(declare-function evil-define-key* "evil-core")
(declare-function evil-set-initial-state "evil-core")
(declare-function evil-insert-state "evil-states")

(defconst neomoon-describe-prompt
  "Turn this description of an Emacs buffer into its content.  Answer with only one of:
1. A widgetry scene, one sexp and nothing else: (scene NODE...), each NODE one of
   (bar :label \"L\" :value N :max M) (ring :label \"L\" :value N :max M)
   (spark :label \"L\" :values (N...) :max M) (pulse :label \"L\"), with optional
   :unit \"u\" and :colour accent|ok|warn|error|dim; at most 16 nodes, labels under 40 chars.
2. Otherwise plain text or Org: the content itself, no preamble.
Never answer with code to run.  If it truly needs code, answer with text that starts with
\"PROPOSAL:\" and describes the code for review.

Description:
"
  "What the ask service gets before the description.")

(defvar-local neomoon-describe--text nil "The description this buffer was made from.")
(put 'neomoon-describe--text 'permanent-local t)
(defvar-local neomoon-describe--proc nil "The ask in flight.")

(defun neomoon-describe--ask (question finish)
  "Post QUESTION to the ask service; FINISH gets TEXT and ERROR."
  (let ((neomoon-haiku-socket neomoon-ask-socket) (neomoon-haiku-timeout neomoon-ask-timeout))
    (neomoon-haiku--local `((question . ,question) (model . ,neomoon-ask-model)) finish)))

(defun neomoon-describe--content (answer)
  "ANSWER without a surrounding code fence."
  (let ((s (string-trim answer)))
    (if (string-match "\\````[[:alnum:]-]*\n\\(\\(?:.\\|\n\\)*?\\)\n```\\'" s) (match-string 1 s) s)))

(defun neomoon-describe--render (buffer text error)
  "Draw the answer TEXT, or ERROR, into BUFFER."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (let* ((inhibit-read-only t) (content (and text (neomoon-describe--content text)))
             (nodes (and content (require 'widgetry-scene nil t) (widgetry-scene-read content))))
        (setq neomoon-describe--proc nil)
        (erase-buffer)
        (insert (propertize (concat neomoon-describe--text "\n") 'face 'shadow) "\n")
        (cond (error (insert (propertize (format "Failed: %s\n" error) 'face 'error)))
              (nodes (widgetry-scene-insert nodes))
              (t (insert content "\n")))
        (goto-char (point-min))))))

(defun neomoon-describe--build ()
  "Ask for this buffer's description and show the building state."
  (let ((buffer (current-buffer)) (inhibit-read-only t))
    (neomoon-describe-view-mode)
    (erase-buffer)
    (insert (propertize (concat neomoon-describe--text "\n") 'face 'shadow) "\nBuilding…\n")
    (setq neomoon-describe--proc
          (or (neomoon-describe--ask (concat neomoon-describe-prompt neomoon-describe--text)
                                     (lambda (text error) (neomoon-describe--render buffer text error)))
              (progn (neomoon-describe--render buffer nil "the ask service is not running") nil)))))

(defun neomoon-describe-submit ()
  "Consume the description and turn this buffer into it."
  (interactive)
  (let ((text (string-trim (buffer-string))))
    (when (string-empty-p text) (user-error "Describe the buffer first"))
    (setq neomoon-describe--text text)
    (neomoon-describe--build)))

(defun neomoon-describe-regenerate ()
  "Ask again for this buffer's description."
  (interactive)
  (when (process-live-p neomoon-describe--proc) (user-error "Still building"))
  (neomoon-describe--build))

(defun neomoon-describe-edit ()
  "Edit this buffer's description again."
  (interactive)
  (when (process-live-p neomoon-describe--proc) (delete-process neomoon-describe--proc))
  (let ((text neomoon-describe--text) (inhibit-read-only t))
    (neomoon-describe-mode)
    (erase-buffer)
    (insert text)))

(defun neomoon-describe-cancel ()
  "Cancel: kill this buffer and its ask."
  (interactive)
  (when (process-live-p neomoon-describe--proc) (delete-process neomoon-describe--proc))
  (kill-buffer-and-window))

(defvar-keymap neomoon-describe-mode-map
  "C-c C-c" #'neomoon-describe-submit "C-c C-k" #'neomoon-describe-cancel)

(define-derived-mode neomoon-describe-mode text-mode "Describe"
  "Write what this buffer should be; C-c C-c builds it, C-c C-k cancels."
  (setq header-line-format "Describe this buffer.  C-c C-c build, C-c C-k cancel")
  (visual-line-mode 1))

(defvar-keymap neomoon-describe-view-mode-map
  "g" #'neomoon-describe-regenerate "e" #'neomoon-describe-edit "C-c C-k" #'neomoon-describe-cancel)

(define-derived-mode neomoon-describe-view-mode special-mode "Described"
  "A buffer made from its description; g builds it again, e edits the description."
  (setq header-line-format "g rebuild, e edit the description, q quit")
  (visual-line-mode 1))

(with-eval-after-load 'evil
  (evil-set-initial-state 'neomoon-describe-view-mode 'motion)
  (evil-define-key* 'motion neomoon-describe-view-mode-map
    "g" #'neomoon-describe-regenerate "e" #'neomoon-describe-edit "q" #'quit-window))

;;;###autoload
(defun neomoon-describe-buffer ()
  "Open a new buffer in a new window to describe what it should become."
  (interactive)
  (let ((buffer (generate-new-buffer "*describe*")))
    (select-window (display-buffer buffer '(display-buffer-pop-up-window)))
    (neomoon-describe-mode)
    (when (fboundp 'evil-insert-state) (evil-insert-state))
    buffer))

(provide 'neomoon-describe)
;;; neomoon-describe.el ends here
