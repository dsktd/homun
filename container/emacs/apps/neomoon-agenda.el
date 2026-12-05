;;; neomoon-agenda.el --- The Agenda page of the stage: the tracker and the session todos -*- lexical-binding: t -*-

;; A real org-agenda todo list (`org-agenda-redo', t sets the state, RET jumps) over the
;; tracker org and the main session's todo file, grouped by org-super-agenda: Waiting
;; on you (WAIT or naming the user, `neomoon-agenda-user'), Now ([#A], :next:), Doing,
;; then Later folded to its count.  One line per item, trimmed to the window, no category or tags; a count
;; per group on top; a click opens the item.
;;
;; An agenda build is slow, so it runs when the tab is shown after a change and when
;; one of the org files changes (file-notify, debounced, only while the page is
;; visible), never on a timer.  Without org-super-agenda the list is ungrouped.

;;; Code:

(require 'homun-obsolete)
(require 'neomoon-sched)
(require 'cl-lib)
(require 'org)
(require 'org-agenda)
(require 'filenotify)
(require 'neomoon-work)
(require 'neomoon-view)

(defvar neomoon-stage-tab)
(declare-function org-super-agenda-mode "org-super-agenda")
(declare-function claude-todos-file "claude-todos")
(declare-function neomoon-stage--tab-show "neomoon-stage-store")
(declare-function neomoon-stage--empty-page "neomoon-stage-store")
(declare-function evil-define-key* "evil-core")

(defconst neomoon-agenda-buffer "*stage agenda*")
(defvar neomoon-agenda--built nil "The files the page was built from, nil when it must be built again.")
(defvar neomoon-agenda--watches nil "Alist of directory to its notify descriptor.")

(defun neomoon-agenda-files ()
  "The org files of the page: the tracker and the main session's todos."
  (seq-filter #'file-readable-p
              (mapcar #'expand-file-name
                      (list neomoon-work-tracker-file
                            (or (ignore-errors (require 'claude-todos) (claude-todos-file)) "")))))

(defcustom neomoon-agenda-user "you"
  "How the tracker and the todos name the user.
The group \"Waiting on NAME\" holds the WAIT items and those naming NAME as a
whole word.  Set it to the user's own name in the host's configuration, never
here."
  :type 'string :group 'tools)

(defconst neomoon-agenda-later "Later" "The group shown only as its count.")

(defun neomoon-agenda-groups (width)
  "The org-super-agenda groups, each item trimmed to WIDTH columns.
Everything not waiting, now or doing is Later (:later:, :burn: and the rest)."
  (let ((trim (lambda (s) (truncate-string-to-width s width nil nil "…"))))
    (mapcar (lambda (g) (append g (list :transformer `(funcall ,trim it))))
            `((:name ,(concat "Waiting on " neomoon-agenda-user) :todo "WAIT"
                     :regexp ,(format "\\b%s\\b" (regexp-quote neomoon-agenda-user)))
              (:name "Now" :priority "A" :tag "next" :todo "NEXT")
              (:name "Doing" :todo "DOING")
              (:name ,neomoon-agenda-later :anything t)))))

(defun neomoon-agenda--fold ()
  "Count each group's items, fold the Later group to its count, put the counts on
top."
  (let ((inhibit-read-only t) counts)
    (goto-char (point-min))
    (while (not (eobp))
      (cond ((get-text-property (point) 'org-super-agenda-header)
             (push (cons (string-trim (buffer-substring-no-properties (pos-bol) (pos-eol))) 0) counts))
            ((and counts (get-text-property (point) 'org-marker))
             (cl-incf (cdar counts))
             (when (equal (caar counts) neomoon-agenda-later)
               (put-text-property (pos-bol) (min (point-max) (1+ (pos-eol))) 'invisible t))))
      (forward-line 1))
    (setq counts (nreverse counts))
    (goto-char (point-min))
    (insert (propertize (mapconcat (lambda (c) (format "%s %d" (car c) (cdr c))) counts "  ·  ")
                        'face 'shadow)
            "\n")
    counts))

(defun neomoon-agenda--draw ()
  "Build the page again: the agenda, or one line saying why there is none."
  (if (neomoon-agenda-files) (neomoon-agenda--build)
    (setq neomoon-agenda--built nil)
    (with-current-buffer (neomoon-stage--empty-page neomoon-agenda-buffer "no tracker or todo file to read")
      (setq neomoon-stage-tab "agenda")
      (neomoon-agenda-mode 1))))

(defun neomoon-agenda--build ()
  "Build the agenda buffer again, keeping point and window starts on their lines."
  (let* ((files (neomoon-agenda-files))
         (buf (get-buffer neomoon-agenda-buffer))
         (super (require 'org-super-agenda nil t))
         (width (- (window-body-width (or (and (fboundp 'neomoon-layout-window) (neomoon-layout-window 'stage))
                                          (selected-window)))
                   4))
         (org-agenda-buffer-name neomoon-agenda-buffer)
         ;; alltodo names its buffer by this, not by `org-agenda-buffer-name'.
         (org-agenda-buffer-tmp-name neomoon-agenda-buffer)
         (org-agenda-window-setup 'current-window)
         (org-agenda-sticky nil)
         (org-agenda-custom-commands
          `(("A" "Agenda" alltodo ""
             ((org-agenda-overriding-header "")
              (org-agenda-files ',files)
              (org-agenda-prefix-format '((todo . " ")))
              (org-agenda-remove-tags t)
              (org-super-agenda-header-separator "")
              ,@(and super `((org-super-agenda-groups ',(neomoon-agenda-groups width)))))))))
    (dolist (f files)
      (when-let* ((b (find-buffer-visiting f)))
        (unless (buffer-modified-p b) (with-current-buffer b (revert-buffer t t t)))))
    (when super (org-super-agenda-mode 1))
    (with-current-buffer (or buf (current-buffer))
      (let ((neomoon-view-id-function #'neomoon-view-line-text-id))
        (neomoon-view-call-keeping-point
         (lambda ()
           (save-window-excursion (org-agenda nil "A"))
           (with-current-buffer neomoon-agenda-buffer
             (setq neomoon-stage-tab "agenda")
             (neomoon-agenda-mode 1)
             (setq truncate-lines t)
             (when super (neomoon-agenda--fold)))))))
    (setq neomoon-agenda--built files)
    (neomoon-agenda--watch files)))

(defun neomoon-agenda-refresh ()
  "Read the org files and build the agenda again."
  (interactive)
  (neomoon-agenda--draw))

(defun neomoon-agenda--changed ()
  (setq neomoon-agenda--built nil)
  (when-let* ((buf (get-buffer neomoon-agenda-buffer)))
    (when (get-buffer-window buf t) (neomoon-agenda--draw))))

(defun neomoon-agenda--watch (files)
  "Watch the directories of FILES; a change to one marks the page stale."
  (let ((dirs (delete-dups (mapcar #'file-name-directory files))))
    (dolist (w (cl-remove-if (lambda (w) (member (car w) dirs)) neomoon-agenda--watches))
      (file-notify-rm-watch (cdr w))
      (setq neomoon-agenda--watches (delq w neomoon-agenda--watches)))
    (dolist (dir dirs)
      (unless (assoc dir neomoon-agenda--watches)
        (when-let* ((d (ignore-errors
                         (file-notify-add-watch
                          dir '(change)
                          (lambda (event)
                            (when (member (nth 2 event) (neomoon-agenda-files))
                              (neomoon-sched-cancel 'agenda-changed)
                              (neomoon-sched-after-idle
                               0.5 #'neomoon-agenda--changed 'agenda-changed)))))))
          (push (cons dir d) neomoon-agenda--watches))))))

;;;###autoload
(defun neomoon-agenda-page ()
  "The Agenda page buffer, built when new or after a change to its files."
  (unless (and neomoon-agenda--built (equal neomoon-agenda--built (neomoon-agenda-files))
               (buffer-live-p (get-buffer neomoon-agenda-buffer)))
    (neomoon-agenda--draw))
  (get-buffer neomoon-agenda-buffer))

(defun neomoon-agenda-open ()
  "Show the Agenda tab."
  (interactive)
  (neomoon-stage--tab-show (neomoon-agenda-page)))

(autoload 'neomoon-menu-agenda "neomoon-menu" nil t)

(defvar-keymap neomoon-agenda-mode-map
  "g" #'neomoon-agenda-refresh
  "?" #'neomoon-menu-agenda
  "<mouse-1>" #'org-agenda-goto-mouse)
(require 'widgetry-click)
(widgetry-click-bind neomoon-agenda-mode-map)

(define-minor-mode neomoon-agenda-mode
  "Refresh and menu keys of the stage's Agenda page."
  :keymap neomoon-agenda-mode-map)

(with-eval-after-load 'evil
  (evil-define-key* '(normal motion) neomoon-agenda-mode-map
    (kbd "g") #'neomoon-agenda-refresh (kbd "?") #'neomoon-menu-agenda))

(provide 'neomoon-agenda)
;;; neomoon-agenda.el ends here
