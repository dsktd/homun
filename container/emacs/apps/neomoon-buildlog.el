;;; neomoon-buildlog.el --- Major mode for the build logs of the build wrapper -*- lexical-binding: t -*-

;; The build wrapper (container/homun_buildprog.py) writes the output of a build to
;; ~/claude/.services/buildlog/<project>/<stamp>.log and its state to buildlog/progress/<id>.json
;; (whose `log' names the file).  `neomoon-buildlog-mode' is `compilation-mode' for those files:
;; read-only, `next-error' works, ANSI colours are rendered, cargo and rustc errors jump to
;; file:line (against the build's cwd), a burst of "Compiling x" lines folds into one dim line that
;; TAB opens, and a first line names project, command, state and duration from the progress record,
;; with the first error as a jump button.  While the build runs the buffer follows the file (a file
;; watch, a short debounce); point stays where the user left it unless it was at the end.
;; `g' refreshes, `q' quits, `n' and `p' go to the next and previous error.

;;; Code:

(require 'homun-obsolete)
(require 'cl-lib)
(require 'subr-x)
(require 'compile)
(require 'ansi-color)
(require 'filenotify)
(require 'json)
(require 'neomoon-paths)
(require 'neomoon-sched)
(require 'neomoon-clock)

(defvar neomoon-builds-dir)
(defvar neomoon-label-state)
(defvar compilation--parsed)
(declare-function neomoon-builds--parse "neomoon-builds")
(declare-function neomoon-builds--project "neomoon-builds")

(defvar neomoon-buildlog-dir (neomoon-service-file "buildlog")
  "The directory of the build logs, one subdirectory per project.")

(defconst neomoon-buildlog--noise
  (rx bol (* " ") (group (or "Compiling" "Downloaded" "Downloading" "Fresh" "Blocking"
                             "Locking" "Updating" "Adding" "Checking"))
      " ")
  "A line of cargo's per-crate chatter; group 1 is its verb.")

(defconst neomoon-buildlog--frames ["⠋" "⠙" "⠹" "⠸" "⠼" "⠴" "⠦" "⠧" "⠇" "⠏"])

(add-to-list 'compilation-error-regexp-alist-alist
             '(homun-rustc "^ *--> \\(.+?\\):\\([0-9]+\\):\\([0-9]+\\)" 1 2 3))

(defvar-local neomoon-buildlog--record nil "The progress record of this log, a plist.")
(defvar-local neomoon-buildlog--watches nil "The file watch descriptors of this buffer.")

;;; The progress record

(defun neomoon-buildlog--find-record (file)
  "The progress record whose `log' is FILE, a plist, or nil."
  (require 'neomoon-builds)
  (when (file-directory-p neomoon-builds-dir)
    (cl-loop for f in (directory-files neomoon-builds-dir t "\\.json\\'")
             for b = (neomoon-builds--parse f)
             when (and b (stringp (plist-get b :log)) (file-equal-p (plist-get b :log) file))
             return (plist-put b :file f))))

(defun neomoon-buildlog--duration (b)
  (when-let* ((start (plist-get b :started)))
    (neomoon-work-duration (- (if (equal (plist-get b :state) "running") (float-time)
                                (or (plist-get b :updated) (float-time)))
                              start))))

(defun neomoon-buildlog--state (b)
  (pcase (plist-get b :state)
    ("running" (concat (aref neomoon-buildlog--frames
                             (mod (floor (* 10 (float-time))) (length neomoon-buildlog--frames)))
                       " running"))
    ("done" "✓ done")
    (_ "✗ failed")))

(defun neomoon-buildlog--summary (b)
  "The header text for record B: project · command · state · duration."
  (string-join
   (delq nil (list (neomoon-builds--project b) (plist-get b :cmd)
                   (neomoon-buildlog--state b) (neomoon-buildlog--duration b)))
   " · "))

;;; Rendering

(defun neomoon-buildlog--fold-toggle (ov)
  (overlay-put ov 'display (if (overlay-get ov 'display) nil (overlay-get ov 'homun-label))))

(defun neomoon-buildlog-toggle-fold ()
  "Open or close the folded run of noise lines at point."
  (interactive)
  (if-let* ((ov (cl-find-if (lambda (o) (overlay-get o 'homun-label)) (overlays-at (point)))))
      (neomoon-buildlog--fold-toggle ov)
    (user-error "No fold here")))

(defvar neomoon-buildlog--fold-map
  (let ((m (make-sparse-keymap)))
    (define-key m (kbd "TAB") #'neomoon-buildlog-toggle-fold)
    (define-key m [mouse-1] #'neomoon-buildlog-toggle-fold)
    m))

(defun neomoon-buildlog--fold-run (beg end verb n)
  "Fold the N noise lines BEG..END of VERB into one dim line."
  (let* ((label (propertize
                 (pcase verb
                   ("Blocking" (format "⋯ Waiting for file lock ×%d\n" n))
                   (_ (format "⋯ %s %d crate%s\n" verb n (if (= n 1) "" "s"))))
                 'face 'shadow))
         (ov (make-overlay beg end nil t)))
    (overlay-put ov 'homun-label label)
    (overlay-put ov 'display label)
    (overlay-put ov 'keymap neomoon-buildlog--fold-map)
    (overlay-put ov 'help-echo "TAB: open or close")
    (overlay-put ov 'evaporate t)))

(defun neomoon-buildlog--fold ()
  "Fold every run of two or more noise lines of one verb."
  (save-excursion
    (goto-char (point-min))
    (let (verb beg (n 0))
      (cl-flet ((flush (end)
                  (when (and verb (> n 1)) (neomoon-buildlog--fold-run beg end verb n))
                  (setq verb nil n 0)))
        (while (not (eobp))
          (let ((v (and (looking-at neomoon-buildlog--noise) (match-string 1))))
            (cond ((and v (equal v verb)) (cl-incf n))
                  (t (flush (point))
                     (when v (setq verb v beg (point) n 1))))
            (forward-line 1)))
        (flush (point))))))

(defun neomoon-buildlog-first-error ()
  "Jump to the first error of the log."
  (interactive)
  (setq next-error-last-buffer (current-buffer))
  (next-error 1 t))

(defun neomoon-buildlog--first-error-line ()
  (save-excursion
    (goto-char (point-min))
    (when (re-search-forward "^\\(error\\(?:\\[E[0-9]+\\]\\)?:.*\\)$" nil t)
      (match-string 1))))

(defun neomoon-buildlog--header ()
  "The text above the log: the summary line, the first error as a jump button."
  (let ((b neomoon-buildlog--record)
        (err (neomoon-buildlog--first-error-line))
        (map (make-sparse-keymap)))
    (define-key map (kbd "RET") #'neomoon-buildlog-first-error)
    (define-key map [mouse-1] #'neomoon-buildlog-first-error)
    (concat
     (propertize (if b (neomoon-buildlog--summary b) (file-name-nondirectory (or buffer-file-name "")))
                 'face 'neomoon-work-heading)
     "\n"
     (when err
       (concat (propertize (concat "▸ " err) 'face 'error 'keymap map 'mouse-face 'highlight
                           'help-echo "Jump to the first error")
               "\n"))
     "\n")))

(defun neomoon-buildlog--clear ()
  (dolist (o (overlays-in (point-min) (point-max)))
    (when (or (overlay-get o 'homun-label) (overlay-get o 'homun-header)) (delete-overlay o))))

(defun neomoon-buildlog--render ()
  "Colour, fold and head the freshly inserted text of the buffer."
  (let ((inhibit-read-only t) (inhibit-modification-hooks t) (modified (buffer-modified-p)))
    (neomoon-buildlog--clear)
    (ansi-color-apply-on-region (point-min) (point-max))
    (neomoon-buildlog--fold)
    (let ((ov (make-overlay (point-min) (point-min) nil t)))
      (overlay-put ov 'homun-header t)
      (overlay-put ov 'before-string (neomoon-buildlog--header)))
    (setq neomoon-label-state (when-let* ((b neomoon-buildlog--record) (s (neomoon-buildlog--state b)))
                              (list s)))
    (set-buffer-modified-p modified)))

(defun neomoon-buildlog-refresh ()
  "Reread the log and its progress record, keeping point unless it was at the end."
  (interactive)
  (when buffer-file-name
    (let* ((at-end (eobp)) (pos (point))
           (wins (mapcar (lambda (w) (cons w (= (window-point w) (point-max))))
                         (get-buffer-window-list nil nil t)))
           (inhibit-read-only t) (inhibit-modification-hooks t))
      (setq neomoon-buildlog--record (neomoon-buildlog--find-record buffer-file-name))
      (when-let* ((cwd (plist-get neomoon-buildlog--record :cwd)))
        (setq compilation-directory (file-name-as-directory cwd)
              default-directory (file-name-as-directory cwd)))
      (erase-buffer)
      (when (file-readable-p buffer-file-name) (insert-file-contents buffer-file-name))
      (set-buffer-modified-p nil)
      (neomoon-buildlog--render)
      (setq compilation--parsed -1)
      (goto-char (if at-end (point-max) (min pos (point-max))))
      (dolist (w wins)
        (when (window-live-p (car w))
          (set-window-point (car w) (if (cdr w) (point-max) (min pos (point-max))))))
      (unless (equal (plist-get neomoon-buildlog--record :state) "running") (neomoon-buildlog--unwatch)))))

;;; Following

(defun neomoon-buildlog--unwatch ()
  (mapc #'file-notify-rm-watch neomoon-buildlog--watches)
  (setq neomoon-buildlog--watches nil))

(defun neomoon-buildlog--later (buf)
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (neomoon-buildlog-refresh))))

(defun neomoon-buildlog--event (buf event)
  "A change of the log or its record: refresh BUF shortly."
  (when (and (buffer-live-p buf) (memq (nth 1 event) '(changed created renamed)))
    (neomoon-sched-after-idle 0.25 (lambda () (neomoon-buildlog--later buf)) (cons 'buildlog buf))))

(defun neomoon-buildlog--follow ()
  "Watch the log and its record while the build runs."
  (when (and buffer-file-name (equal (plist-get neomoon-buildlog--record :state) "running"))
    (let ((buf (current-buffer)) (cb nil))
      (setq cb (lambda (e) (neomoon-buildlog--event buf e)))
      (setq neomoon-buildlog--watches
            (delq nil (list (ignore-errors (file-notify-add-watch buffer-file-name '(change) cb))
                            (ignore-errors
                              (file-notify-add-watch (file-name-directory (plist-get neomoon-buildlog--record :file))
                                                     '(change) cb))))))))

(defun neomoon-buildlog--kill ()
  (neomoon-buildlog--unwatch)
  (neomoon-sched-cancel (cons 'buildlog (current-buffer))))

;;; The mode

(defvar-keymap neomoon-buildlog-mode-map
  :doc "Keys of `neomoon-buildlog-mode' (over `compilation-mode-map')."
  "g" #'neomoon-buildlog-refresh
  "q" #'quit-window
  "n" #'next-error
  "p" #'previous-error
  "TAB" #'neomoon-buildlog-toggle-fold
  "e" #'neomoon-buildlog-first-error)

;;;###autoload
(define-derived-mode neomoon-buildlog-mode compilation-mode "Buildlog"
  "Read a build log of the build wrapper.
Colours, jumpable errors, folded noise and a header."
  (setq-local compilation-error-regexp-alist '(cargo homun-rustc gnu))
  (setq-local revert-buffer-function (lambda (&rest _) (neomoon-buildlog-refresh)))
  (setq-local truncate-lines nil)
  (add-hook 'kill-buffer-hook #'neomoon-buildlog--kill nil t)
  (neomoon-buildlog-refresh)
  (neomoon-buildlog--follow))

;;;###autoload
(add-to-list 'auto-mode-alist
             (cons (concat "/buildlog/[^/]+/[^/]+\\.log\\'") #'neomoon-buildlog-mode))

(provide 'neomoon-buildlog)
;;; neomoon-buildlog.el ends here
