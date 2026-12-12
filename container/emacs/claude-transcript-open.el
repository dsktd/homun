;;; claude-transcript-open.el --- Open a file on the stage from the transcript -*- lexical-binding: t -*-

;; This is free and unencumbered software released into the public domain.

;;; Commentary:

;; `file:' links and the `homun:open' pill show a file in the stage window, the
;; one the follow view's RET uses (`claude-follow--visit-buffer'), else in
;; another window.
;;
;;   [Draft](homun:open?path=%2Fhome%2Fme%2Fclaude%2Fnotes.md&watch=1)
;;
;; With watch=1 the buffer reverts by itself as the file changes (auto-revert,
;; no tail), point staying where it is.  Model text must not open arbitrary
;; files: the pill only opens paths under `neomoon-root'.  The phone has no
;; local files of the workspace, so the pill is inert there.

;;; Code:

(require 'autorevert)
(require 'neomoon-paths)
(require 'neomoon-layout)
(require 'neomoon-apps)

(defvar claude-transcript-phone)

(defun claude-transcript-open-show (buffer)
  "Show BUFFER on the stage and select it, else in another window.
An app may show a buffer as another (`open-view': a Markdown reading view)."
  (setq buffer (or (neomoon-apps-first 'open-view buffer) buffer))
  (unless (and (neomoon-layout-window 'stage) (neomoon-apps-first 'open-stage buffer))
    (pop-to-buffer buffer '((display-buffer-use-some-window
                             display-buffer-pop-up-window)
                            (inhibit-same-window . t)))))

(defun claude-transcript-open-watching-p (path)
  "Non-nil when the buffer of PATH reverts by itself."
  (when-let* ((buffer (get-file-buffer (expand-file-name path))))
    (buffer-local-value 'auto-revert-mode buffer)))

(defun claude-transcript-open-path (path watch)
  "Open PATH on the stage, watching it for changes when WATCH; return its buffer.
Refuses a path outside `neomoon-root', and does nothing on the phone."
  (when (bound-and-true-p claude-transcript-phone)
    (user-error "Opening files is not available on the phone"))
  (let ((file (file-truename (expand-file-name path))))
    (unless (file-in-directory-p file (file-truename neomoon-root))
      (user-error "Refusing to open %s: it is outside %s" path neomoon-root))
    (let ((buffer (find-file-noselect file)))
      (with-current-buffer buffer
        (if watch
            (progn (setq-local auto-revert-verbose nil) (auto-revert-mode 1) (auto-revert-tail-mode -1))
          (auto-revert-mode -1)))
      (claude-transcript-open-show buffer)
      buffer)))

(provide 'claude-transcript-open)
;;; claude-transcript-open.el ends here
