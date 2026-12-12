;;; nm-history.el --- Recent files and minibuffer history, saved while it runs -*- lexical-binding: t -*-

;; The container ends without a clean `kill-emacs', so the hooks that save
;; `recentf' and `savehist' never run: save both again a while after each
;; save (`nm-defer', not a timer of its own).

;;; Code:

(require 'recentf)
(require 'savehist)
(require 'nm-sched)

(defconst nm-history-interval 30 "Seconds between two saves of the history.")

(defun nm-history-save ()
  "Save the recent files and the minibuffer history, then queue the next save."
  (let ((inhibit-message t))
    (when recentf-mode (recentf-save-list))
    (when savehist-mode (savehist-autosave)))
  (nm-defer #'nm-history-save nm-history-interval 'history-save))

(defun nm-history-start ()
  "Turn `recentf-mode' and `savehist-mode' on and start saving them."
  (recentf-mode 1)
  (savehist-mode 1)
  (nm-defer #'nm-history-save nm-history-interval 'history-save))

(provide 'nm-history)
;;; nm-history.el ends here
