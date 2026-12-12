;;; nm-plan.el --- Plan view: the plan document beside the transcript -*- lexical-binding: t -*-

;; `nm-plan-mode' puts a plan document (an Org buffer with a `#+PLAN:'
;; line) in the main region and the transcript in the stage region, so
;; you chat beside the plan.  Turning it off puts them back.  It is a
;; temporary view: a function of `nm-region-buffer-functions' answers for
;; those two regions while it is on, nothing is pinned or saved.  Showing
;; a `#+PLAN:' buffer turns it on by itself, once; turning it off keeps it
;; off until that buffer is out of every window.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'nm-apps)
(require 'nm-region)
(require 'nm-sched)

(defvar nm-plan--doc nil "The plan document shown while the mode is on.")
(defvar nm-plan--declined nil "The plan document the user turned off.")

(defun nm-plan-doc-p (buffer)
  "Non-nil when BUFFER is an Org buffer with a `#+PLAN:' line."
  (and (buffer-live-p buffer)
       (with-current-buffer buffer
         (and (derived-mode-p 'org-mode)
              (save-excursion
                (save-restriction
                  (widen) (goto-char (point-min))
                  (let ((case-fold-search t))
                    (re-search-forward "^#\\+PLAN:[ \t]*\\(?:[^ \t\n]\\)" nil t))))))))

(defun nm-plan--find ()
  "The plan document to show: one in a window first, else any."
  (let ((docs (seq-filter #'nm-plan-doc-p (buffer-list))))
    (or (seq-find #'get-buffer-window docs) (car docs))))

(defun nm-plan--buffer (region)
  "The buffer REGION shows in the plan view, or nil."
  (when (buffer-live-p nm-plan--doc)
    (pcase region
      ('main nm-plan--doc)
      ('stage (let ((nm-plan--doc nil)) (nm-region--buffer 'main))))))

(defun nm-plan--shown ()
  "A plan document shown in a window outside the plan view, or nil."
  (seq-some (lambda (w) (and (nm-plan-doc-p (window-buffer w)) (window-buffer w)))
            (window-list nil 'no-minibuf)))

(define-minor-mode nm-plan-mode
  "Plan view: the plan document in main, the transcript beside it in stage."
  :global t :lighter nil :group 'nm
  (cond
   (nm-plan-mode
    (let ((doc (nm-plan--find)))
      (unless doc (setq nm-plan-mode nil) (user-error "No plan document is open"))
      (setq nm-plan--doc doc nm-plan--declined nil)
      (add-hook 'nm-region-buffer-functions #'nm-plan--buffer)))
   (t (setq nm-plan--declined nm-plan--doc nm-plan--doc nil)
      (remove-hook 'nm-region-buffer-functions #'nm-plan--buffer)))
  (nm-region-update)
  (when nm-plan-mode (when-let* ((w (nm-region-window 'main))) (select-window w))))

(defun nm-plan-toggle ()
  "Toggle the plan view."
  (interactive)
  (nm-plan-mode (if nm-plan-mode -1 1)))

(defun nm-plan--sync ()
  "Turn the plan view on for a plan document that is shown; reset a refusal."
  (let ((shown (nm-plan--shown)))
    (cond ((and (not shown) (not (buffer-live-p nm-plan--doc))) (setq nm-plan--declined nil))
          ((and shown (not nm-plan-mode) (not (eq shown nm-plan--declined)))
           (condition-case nil (nm-plan-mode 1) (user-error nil))))
    (when (and nm-plan-mode (not (buffer-live-p nm-plan--doc))) (nm-plan-mode -1))))

(defun nm-plan--changed (&rest _)
  "Queue a sync once windows show other buffers."
  (nm-defer #'nm-plan--sync nil 'nm-plan-sync))

(add-hook 'window-buffer-change-functions #'nm-plan--changed)

(nm-app nm-plan :commands ((nm-plan-toggle "p" "view")))

(provide 'nm-plan)
;;; nm-plan.el ends here
