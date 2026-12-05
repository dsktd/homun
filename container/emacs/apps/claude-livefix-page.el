;;; claude-livefix-page.el --- Timeline of the live fixer's triggers, with undo -*- lexical-binding: t -*-

;; The page `*livefix*' reads the service's directory (`claude-livefix-directory':
;; state.json, status.json, requests/, patches/, context/) and lists one row per error the
;; fixer handled, newest first: time, error id, model, patch and outcome, under a header with the
;; burst and daily limits.  Keys on a row: u undoes its patch (the `patch undo' API), RET opens
;; its request (else its patch file), t files a tracker editor_bug issue, g
;; refreshes.  The meters are text bars, so the page reads the same on any display.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'claude-livefix)

(declare-function claude-tracker-add "claude-tracker")
(declare-function neomoon-events-emit "neomoon-events")

(defvar neomoon-work-queue-keys)
(defun claude-livefix-page-repo ()
  "The tracker repo the issues are filed under (first queue key of Work)."
  (require 'neomoon-work)
  (car neomoon-work-queue-keys))

(defun claude-livefix-page--json (file)
  "FILE parsed as an alist, or nil when it is missing or broken."
  (ignore-errors
    (with-temp-buffer
      (insert-file-contents (expand-file-name file claude-livefix-directory))
      (json-parse-buffer :object-type 'alist :array-type 'list))))

(defun claude-livefix-page--request-error (id)
  "The error line of the request file of ID, or nil."
  (let ((file (expand-file-name (concat "requests/" id ".md") claude-livefix-directory)))
    (when (file-readable-p file)
      (with-temp-buffer
        (insert-file-contents file)
        (when (re-search-forward "^- error: \\(.*\\)$" nil t) (match-string 1))))))

(defun claude-livefix-page-rows (&optional state)
  "The timeline rows from STATE (the ledger), newest first; plists."
  (let* ((state (or state (claude-livefix-page--json "state.json")))
         (patches (alist-get 'patches state))
         (done (alist-get 'done state))
         (ids (delete-dups (append (mapcar (lambda (p) (alist-get 'id p)) patches)
                                   (mapcar (lambda (c) (symbol-name (car c))) done))))
         (rows
          (mapcar
           (lambda (id)
             (let* ((p (cl-find id patches :key (lambda (x) (alist-get 'id x)) :test #'equal))
                    (ctx (claude-livefix-page--json (concat "context/" id ".json")))
                    (out (alist-get 'outcome ctx)))
               (list :id id
                     :ts (or (alist-get 'ts p) (alist-get 'ts ctx) 0)
                     :error (or (claude-livefix-page--request-error id) (alist-get 'file p) "")
                     :model (or (alist-get 'model p) "")
                     :patch (or (alist-get 'patch p) (alist-get 'patch out) "")
                     :outcome (or (alist-get 'state out)
                                  (alist-get (intern id) done)
                                  "pending")
                     :undone (and (alist-get 'undone p) t))))
           ids)))
    (sort rows (lambda (a b) (> (plist-get a :ts) (plist-get b :ts))))))

(defun claude-livefix-page--bar (n max width)
  "A text bar of WIDTH cells, N out of MAX."
  (let ((fill (if (> max 0) (min width (round (* width (/ (float n) max)))) 0)))
    (concat "[" (make-string fill ?█) (make-string (- width fill) ?░) "]")))

(defun claude-livefix-page--limits (state status)
  "The header lines: mode, burst window, daily cap and the limit state."
  (let* ((now (float-time))
         (recent (cl-count-if (lambda (p) (< (- now (alist-get 'ts p 0)) claude-livefix-burst-window))
                              (alist-get 'patches state)))
         (calls (claude-livefix-calls-today))
         (lim (alist-get 'state status "ok")))
    (list (format "mode %s   limit %s%s" claude-livefix lim
                  (if (equal lim "ok") ""
                    (format " (%d skipped, until %s)" (alist-get 'skipped status 0)
                            (format-time-string "%H:%M" (alist-get 'until status 0)))))
          (format "burst %s %d/%d in %d min" (claude-livefix-page--bar recent claude-livefix-burst 10)
                  recent claude-livefix-burst (/ claude-livefix-burst-window 60))
          (format "daily %s %d/%d" (claude-livefix-page--bar calls claude-livefix-daily-cap 10)
                  calls claude-livefix-daily-cap))))

(defvar-keymap claude-livefix-page-mode-map
  :doc "Keys of the livefix page."
  "g" #'claude-livefix-page-refresh
  "u" #'claude-livefix-page-undo
  "t" #'claude-livefix-page-file-issue
  "RET" #'claude-livefix-page-open)

(define-derived-mode claude-livefix-page-mode special-mode "Livefix"
  "Timeline of the live fixer.  \\{claude-livefix-page-mode-map}")

(defun claude-livefix-page-render ()
  "Draw the page into the current buffer."
  (let ((inhibit-read-only t)
        (state (claude-livefix-page--json "state.json"))
        (status (claude-livefix-page--json "status.json")))
    (erase-buffer)
    (dolist (l (claude-livefix-page--limits state status))
      (insert (propertize l 'face 'bold) "\n"))
    (insert "\n" (propertize "time   id      model   outcome     error" 'face 'shadow) "\n")
    (dolist (r (claude-livefix-page-rows state))
      (let ((start (point)))
        (insert (format "%s %-7s %-7s %-11s %s%s\n"
                        (if (> (plist-get r :ts) 0) (format-time-string "%H:%M" (plist-get r :ts)) "--:--")
                        (plist-get r :id) (plist-get r :model)
                        (if (plist-get r :undone) "undone" (plist-get r :outcome))
                        (truncate-string-to-width (plist-get r :error) 70 nil nil "…")
                        (if (string-empty-p (plist-get r :patch)) ""
                            (concat "  " (file-name-nondirectory (plist-get r :patch))))))
        (put-text-property start (point) 'claude-livefix-row r)))
    (goto-char (point-min))))

(defun claude-livefix-page-refresh ()
  "Read the service's files again."
  (interactive)
  (claude-livefix-page-render))

(defun claude-livefix-page--row ()
  (or (get-text-property (line-beginning-position) 'claude-livefix-row)
      (user-error "No row here")))

(defun claude-livefix-page-undo ()
  "Undo the patch of the row at point."
  (interactive)
  (let ((id (plist-get (claude-livefix-page--row) :id)))
    (when (yes-or-no-p (format "Undo live patch %s? " id))
      (message "%s" (claude-livefix-undo id))
      (when (fboundp 'neomoon-events-emit) (neomoon-events-emit "hotfix" "patch.rollback" id))
      (claude-livefix-page-refresh))))

(defun claude-livefix-page-open ()
  "Open the request of the row at point, else its patch file."
  (interactive)
  (let* ((r (claude-livefix-page--row))
         (req (expand-file-name (concat "requests/" (plist-get r :id) ".md") claude-livefix-directory))
         (file (cond ((file-readable-p req) req)
                     ((file-readable-p (plist-get r :patch)) (plist-get r :patch)))))
    (find-file-other-window (or file (user-error "No request or patch file for %s" (plist-get r :id))))))

(defun claude-livefix-page-file-issue ()
  "File a tracker issue tagged editor_bug for the row at point."
  (interactive)
  (let* ((r (claude-livefix-page--row))
         (id (claude-tracker-add
              (neomoon-root-file "context/tracker.org") (claude-livefix-page-repo)
              (format "Livefix %s: %s" (plist-get r :id)
                      (truncate-string-to-width (plist-get r :error) 80))
              (format "Outcome: %s. Model: %s. Patch: %s" (plist-get r :outcome)
                      (plist-get r :model) (plist-get r :patch))
              nil ["editor_bug"])))
    (message "Filed tracker issue #%s" id)))

;;;###autoload
(defun claude-livefix-page ()
  "Show the live fixer's timeline."
  (interactive)
  (with-current-buffer (get-buffer-create "*livefix*")
    (claude-livefix-page-mode)
    (claude-livefix-page-render)
    (pop-to-buffer (current-buffer))))

(provide 'claude-livefix-page)
;;; claude-livefix-page.el ends here
