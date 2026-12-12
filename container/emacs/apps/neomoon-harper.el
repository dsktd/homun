;;; neomoon-harper.el --- Spelling and grammar hints from harper-ls -*- lexical-binding: t -*-

;; Harper (`harper-ls', offline) through the built-in eglot, in the compose boxes and in the org and
;; text files you edit (design docs, plans).  Every buffer shares one fixed transient project, so
;; there is one server and eglot never asks for a project.  A buffer starts it lazily, once Emacs is
;; idle (`neomoon-sched'), never in the hook itself.  Diagnostics are flymake underlines, debounced
;; by `flymake-no-changes-timeout'.  Read-only buffers (the transcript), buffers without a file
;; (but the compose boxes), huge ones and a missing `harper-ls' are skipped.

(require 'neomoon-sched)

(declare-function eglot "eglot")
(defvar eglot-autoshutdown)
(defvar flymake-no-changes-timeout)

(defgroup neomoon-harper nil "Spelling and grammar hints from harper-ls." :group 'tools)

(defcustom neomoon-harper-modes '(compose org text)
  "Where harper-ls checks: compose boxes, org files, text files; none is off.
Applies to buffers opened next."
  :type '(set (const compose) (const org) (const text)))

(defcustom neomoon-harper-delay 1.0
  "Seconds without typing before flymake asks Harper for new diagnostics."
  :type 'number)

(defcustom neomoon-harper-max-size 200000
  "Buffers larger than this many characters are not checked."
  :type 'integer)

(defconst neomoon-harper-program '("harper-ls" "--stdio")
  "The server command and its arguments.")

(defun neomoon-harper--project (&optional _dir)
  "The one project every checked buffer belongs to."
  (cons 'transient temporary-file-directory))

(defun neomoon-harper--start (buffer id)
  "Start eglot with Harper in BUFFER, language ID, if it is still worth it."
  (when (and (buffer-live-p buffer)
             (not (with-current-buffer buffer (and (fboundp 'eglot-managed-p) (eglot-managed-p))))
             (executable-find (car neomoon-harper-program))
             (require 'eglot nil t))
    (with-current-buffer buffer
      (when (<= (buffer-size) neomoon-harper-max-size)
        (setq-local project-find-functions (list #'neomoon-harper--project)
                    flymake-no-changes-timeout neomoon-harper-delay
                    eglot-autoshutdown t)
        (condition-case err
            (eglot major-mode (neomoon-harper--project) 'eglot-lsp-server
                   neomoon-harper-program id)
          (error (message "Harper did not start: %s" (error-message-string err))))))))

(defun neomoon-harper--queue (id)
  "Start Harper in the current buffer, language ID, when Emacs is idle."
  (neomoon-sched-after-idle 1 (apply-partially #'neomoon-harper--start (current-buffer) id)
                            (format "harper %s" (buffer-name))))

(defun neomoon-harper-compose-setup ()
  "Check the current compose buffer, when `compose' is in `neomoon-harper-modes'."
  (when (memq 'compose neomoon-harper-modes)
    (neomoon-harper--queue "markdown")))

(defun neomoon-harper-file-setup ()
  "Check the current org or text buffer if its kind is on and it visits a file."
  (let ((kind (if (derived-mode-p 'org-mode) 'org 'text)))
    (when (and (memq kind neomoon-harper-modes)
               buffer-file-name (not buffer-read-only))
      (neomoon-harper--queue (if (eq kind 'org) "org" "plaintext")))))

(add-hook 'org-mode-hook #'neomoon-harper-file-setup)
(add-hook 'text-mode-hook #'neomoon-harper-file-setup)

(provide 'neomoon-harper)
;;; neomoon-harper.el ends here
