;;; claude-phone-card.el --- The phone's pinned status card on Talk -*- lexical-binding: t; -*-

;; This is free and unencumbered software released into the public domain.

;;; Commentary:

;; One line under the strip while Talk is shown: running agents (count and
;; names), the 5h budget, disk free and the link.  A tap on it opens two more
;; lines: what is landing (trains and builds), the weekly budget, the outbox
;; and the glance's age.  All of it comes from the glance the phone already
;; receives; the disk is the glance's `:disk' field.

;;; Code:

(require 'subr-x)
(require 'seq)
(require 'neomoon-button)

(defcustom claude-phone-card-enabled t
  "Non-nil shows the pinned status card at the top of Talk."
  :type 'boolean :group 'claude)

(defvar claude-phone-card--expanded nil "Non-nil while the card shows its detail.")

(defun claude-phone-card--agents (glance)
  "The titles of the running tasks of GLANCE."
  (delq nil (mapcar (lambda (task)
                      (and (equal (plist-get task :state) "running")
                           (not (equal (plist-get task :kind) "cmd"))
                           (plist-get task :title)))
                    (append (plist-get glance :tasks) nil))))

(defun claude-phone-card--pct (value)
  "VALUE as \"N%\", or \"?\"."
  (if (numberp value) (format "%d%%" (round value)) "?"))

(defun claude-phone-card--link (link queued)
  "The link as a word: LINK is `claude-phone-link''s value, QUEUED the outbox."
  (pcase link
    (`(live) (if (> queued 0) (format "link ok, %d queued" queued) "link ok"))
    (`(retry . ,s) (format "link retry %ds" s))
    (_ (if (> queued 0) (format "link down, %d queued" queued) "link down"))))

(defun claude-phone-card-text (glance link queued age expanded)
  "The card for GLANCE as a string of one line, or three when EXPANDED.
LINK and QUEUED describe the phone's link and outbox, AGE is the glance's
age in seconds or nil."
  (let* ((names (claude-phone-card--agents glance))
         (usage (plist-get glance :usage))
         (disk (plist-get glance :disk))
         (agents (if names
                     (format "%d agent%s: %s" (length names)
                             (if (cdr names) "s" "")
                             (truncate-string-to-width
                              (string-join names ", ") 30 nil nil "…"))
                   "no agents"))
         (parts (list agents
                      (and (numberp (plist-get usage :five))
                           (concat "5h " (claude-phone-card--pct (plist-get usage :five))))
                      (if (and (listp disk) (plist-get disk :free_gb))
                          (format "%dG free" (plist-get disk :free_gb))
                        "disk ?")
                      (claude-phone-card--link link queued))))
    (concat (string-join (delq nil parts) " · ")
            (when expanded
              (concat
               "\n  landing: "
               (or (seq-find #'stringp (list (plist-get glance :trains)
                                             (plist-get glance :builds)))
                   "nothing")
               "\n  week " (claude-phone-card--pct (plist-get usage :seven))
               (if (and (listp disk) (plist-get disk :used_pct))
                   (format " · disk %d%% used" (plist-get disk :used_pct)) "")
               (if age (format " · glance %ds old" age) ""))))))

(defun claude-phone-card-toggle ()
  "Open or close the card's detail."
  (interactive)
  (setq claude-phone-card--expanded (not claude-phone-card--expanded))
  (force-mode-line-update t))

(defun claude-phone-card-line (glance link queued age)
  "The card as a tappable string for the header line, or nil without a glance.
GLANCE, LINK, QUEUED and AGE are as for `claude-phone-card-text'."
  (when (and claude-phone-card-enabled glance)
    (let ((text (claude-phone-card-text glance link queued age
                                        claude-phone-card--expanded))
          (map (make-sparse-keymap)))
      (dolist (line '(header-line))
        (define-key map (vector line 'mouse-1) #'claude-phone-card-toggle))
      (propertize text 'keymap map 'mouse-face 'highlight
                  'face 'shadow 'help-echo "Tap for detail"))))

(provide 'claude-phone-card)
;;; claude-phone-card.el ends here
