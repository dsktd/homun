;;; neomoon-version.el --- M-x neomoon-version: which Elisp, image revs and last update -*- lexical-binding: t -*-

(require 'homun-obsolete)
(require 'subr-x)

(defvar neomoon-version)
(declare-function claude-update--rev "claude-update")
(declare-function claude-update--staged-rev "claude-update")

(defun neomoon-version-text ()
  "One line: the loaded Elisp's version and what is known about the image or the
last update.
On the desktop the Elisp comes from the running image (/opt/homun, no .git), so
its rev is the running image's rev; `neomoon-version' is set to it."  (let* ((short (lambda (r) (if r (substring r 0 (min 8 (length r))) "unknown")))
         (running (and (fboundp 'claude-update--rev) (claude-update--rev "running-rev")))
         (staged (and (fboundp 'claude-update--staged-rev) (claude-update--staged-rev))))
    (unless (bound-and-true-p neomoon-version) (setq neomoon-version (and running (funcall short running))))
    (format "homun elisp %s, running image %s, staged image %s" (or neomoon-version "unknown")
            (funcall short running) (if staged (funcall short staged) "none"))))

;;;###autoload
(defun neomoon-version (&optional copy)
  "Show the version text in the echo area and *Messages*; with prefix COPY, kill it
too."
  (interactive "P")
  (let ((text (neomoon-version-text)))
    (message "%s" text)
    (when copy (kill-new text))
    text))

(provide 'neomoon-version)
