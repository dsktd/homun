;;; neomoon-builds.el --- Build progress on the Work page -*- lexical-binding: t -*-

;; The build wrapper (container/homun_buildprog.py) keeps one record per build in
;; ~/claude/.services/buildlog/progress/<id>.json (the common progress event: id, tool, cmd, cwd,
;; total, done, current, eta_s, first_error, state running|done|failed, plus pid, pgid, where, log,
;; updated).  The Work page shows a "Builds" section: per build a meter of done/total, the current
;; crate, the ETA and, as soon as it is seen, the first error, with Cancel (SIGINT to the process
;; group), Nice (renice +19), Log and Error (jump to the first error).  Meters and buttons are
;; widgetry widgets, so they take the GPU path where `widgetry-gpu' is on.  A file watch on the
;; directory redraws this one `neomoon-view' node in place: no timer.  `neomoon-builds-line' is the
;; phone's one line.  A build in another container (its own pid space) is asked through
;; <id>.ctl, which its filter acts on.

;;; Code:

(require 'homun-obsolete)
(require 'cl-lib)
(require 'subr-x)
(require 'json)
(require 'filenotify)
(require 'neomoon-paths)
(require 'neomoon-store)
(require 'neomoon-view)
(require 'neomoon-button)
(require 'widgetry-meter)

(defvar neomoon-work-buffer)
(defvar neomoon-view--last)
(defvar neomoon-work--folds)
(declare-function neomoon-buildlog-mode "neomoon-buildlog")
(declare-function neomoon-work-draw "neomoon-work")
(declare-function neomoon-work--age "neomoon-work")
(declare-function neomoon-work-duration "neomoon-clock")
(declare-function neomoon-work-flash-if-changed "neomoon-work")
(declare-function neomoon-work--fold-line "neomoon-work")

(defvar neomoon-builds-dir (neomoon-service-file "buildlog/progress")
  "The directory of the build progress records.")

(defconst neomoon-builds-keep-finished 600
  "Seconds a finished build stays in the section.")

(defconst neomoon-builds-stale-running 3600
  "Seconds without an update after which a running record is dead.")

(defun neomoon-builds--where ()
  (if (file-exists-p "/run/.containerenv") "container" "host"))

(defun neomoon-builds--parse-buffer ()
  (condition-case nil
      (json-parse-string (buffer-string) :object-type 'plist :false-object nil :null-object nil)
    (error nil)))

(defun neomoon-builds--parse (file)
  (with-temp-buffer
    (insert-file-contents file)
    (neomoon-builds--parse-buffer)))

(defvar neomoon-builds--names nil
  "(((DIR . DIR-MTIME) . LISTED-AT) STALE . NAMES): the records' file names as last
listed, STALE a hash of those found older than the oldest shown.")

(defun neomoon-builds--candidates (oldest)
  "The record files not known to be older than OLDEST (an epoch).
A listing, and a stat of each file, costs allocation: the directory is listed
again only when its mtime changed, and a stale file is not looked at again
for five minutes (a record is rewritten as it runs, never long after it
finished)."
  (when-let* ((dir-attrs (file-attributes neomoon-builds-dir))
              (stamp (list (cons neomoon-builds-dir (file-attribute-modification-time dir-attrs))
                           (float-time))))
    (when (or (null neomoon-builds--names)
              (not (equal (car stamp) (car (car neomoon-builds--names))))
              (> (- (cadr stamp) (cdr (car neomoon-builds--names))) 300))
      (setq neomoon-builds--names
            (cons (cons (car stamp) (cadr stamp))
                  (cons (make-hash-table :test #'equal)
                        (directory-files neomoon-builds-dir t "\\.json\\'" t)))))
    (let ((old (cadr neomoon-builds--names)) fresh)
      (dolist (f (cddr neomoon-builds--names))
        (unless (gethash f old)
          (if-let* ((attrs (file-attributes f))
                    ((> (float-time (file-attribute-modification-time attrs)) oldest)))
              (push f fresh)
            (puthash f t old))))
      fresh)))

(defun neomoon-builds-read ()
  "The builds to show as plists, running first; skips stale files unread."
  (let* ((now (float-time)) (oldest (- now (max neomoon-builds-stale-running neomoon-builds-keep-finished))) builds)
    (dolist (f (neomoon-builds--candidates oldest))
      (when-let* ((b (neomoon-store-file f #'neomoon-builds--parse-buffer))
                  (age (- now (or (plist-get b :updated) 0))))
        (when (if (equal (plist-get b :state) "running")
                  (< age neomoon-builds-stale-running)
                (< age neomoon-builds-keep-finished))
          (push b builds))))
    (sort builds (lambda (a b)
                   (let ((ra (equal (plist-get a :state) "running"))
                         (rb (equal (plist-get b :state) "running")))
                     (if (eq ra rb)
                         (> (or (plist-get a :updated) 0) (or (plist-get b :updated) 0))
                       ra))))))

(defun neomoon-builds--fraction (b)
  (let ((total (plist-get b :total)))
    (if (and total (> total 0)) (min 1.0 (/ (float (or (plist-get b :done) 0)) total)) 0.0)))

(defun neomoon-builds--count (b)
  (let ((done (or (plist-get b :done) 0)) (total (plist-get b :total)))
    (if total (format "%d/%d" done total) (format "%d" done))))

(defun neomoon-builds--eta (b)
  (when-let* ((s (plist-get b :eta_s)))
    (format "%d:%02d" (/ s 60) (% s 60))))

(defun neomoon-builds--running-p (b) (equal (plist-get b :state) "running"))

;;; Actions

(defun neomoon-builds--ctl (b word)
  "Ask the filter of build B for WORD through its control file."
  (make-directory neomoon-builds-dir t)
  (write-region (concat word "\n") nil
                (expand-file-name (concat (plist-get b :id) ".ctl") neomoon-builds-dir) nil 'quiet))

(defun neomoon-builds--act (b word argv)
  "Run ARGV for build B if it is in this pid space, else write its control file."
  (if (equal (plist-get b :where) (neomoon-builds--where))
      (apply #'call-process (car argv) nil nil nil (cdr argv))
    (neomoon-builds--ctl b word)))

(defun neomoon-builds-cancel (b)
  "SIGINT to the process group of build B."
  (neomoon-builds--act b "cancel" (list "kill" "-INT" "--" (format "-%d" (plist-get b :pgid)))))

(defun neomoon-builds-nice (b)
  "Renice the process group of build B to +19."
  (neomoon-builds--act b "nice" (list "renice" "-n" "19" "-g" (format "%d" (plist-get b :pgid)))))

(defun neomoon-builds-open-log (b)
  "Open the log of build B."
  (if-let* ((log (plist-get b :log)) ((file-readable-p log)))
      (progn (require 'neomoon-buildlog)
             (find-file-other-window log)
             (unless (derived-mode-p 'neomoon-buildlog-mode) (neomoon-buildlog-mode)))
    (user-error "No log for this build")))

(defun neomoon-builds-jump-to-error (b)
  "Visit the file and line of the first error of build B, else its log."
  (let ((err (plist-get b :first_error)))
    (if (and err (string-match "\\`\\([^ :]+\\):\\([0-9]+\\)\\(?::\\([0-9]+\\)\\)?" err))
        (let ((file (expand-file-name (match-string 1 err) (plist-get b :cwd)))
              (line (string-to-number (match-string 2 err))))
          (find-file-other-window file)
          (goto-char (point-min))
          (forward-line (1- line)))
      (neomoon-builds-open-log b))))

;;; Drawing

(defun neomoon-builds--button (label role action)
  (insert " ")
  (neomoon-button-insert label role action))

(defun neomoon-builds--flash (b start)
  "Light the lines of build B from START to point when its state or error changed."
  (neomoon-work-flash-if-changed (list 'builds (neomoon-builds--project b))
                                 (list (plist-get b :state) (plist-get b :first_error))
                                 start (max start (1- (point)))))

(defun neomoon-builds--print-one (b)
  (let ((running (neomoon-builds--running-p b)) (state (plist-get b :state)) (start (point)))
    (insert (propertize (pcase state ("running" "▶ ") ("done" "✓ ") (_ "✗ "))
                        'face (pcase state ("running" 'warning) ("done" 'success) (_ 'error)))
            (propertize (plist-get b :cmd) 'face 'neomoon-work-heading) "  ")
    (widget-create 'widgetry-meter :read-only t :width 14 :tag "" :value (neomoon-builds--fraction b)
                   :fill-face (pcase state ("done" 'widgetry-meter-fill-ok)
                                ("failed" 'widgetry-meter-fill-high) (_ 'widgetry-meter-fill-warn)))
    (insert (propertize (concat " " (neomoon-builds--count b)) 'face 'default))
    (when-let* ((cur (plist-get b :current)))
      (insert (propertize (concat "  " cur) 'face 'shadow)))
    (when-let* ((eta (and running (neomoon-builds--eta b))))
      (insert (propertize (concat "  eta " eta) 'face 'shadow)))
    (insert "\n")
    (when-let* ((err (plist-get b :first_error)))
      (insert "    " (propertize err 'face 'error) "\n"))
    (insert "    ")
    (when running
      (neomoon-builds--button "Cancel" 'danger (lambda () (neomoon-builds-cancel b)))
      (neomoon-builds--button "Nice" 'secondary (lambda () (neomoon-builds-nice b))))
    (neomoon-builds--button "Log" 'secondary (lambda () (neomoon-builds-open-log b)))
    (when (plist-get b :first_error)
      (neomoon-builds--button "Error" 'secondary (lambda () (neomoon-builds-jump-to-error b))))
    (insert "\n")
    (neomoon-builds--flash b start)))

(defun neomoon-builds--project (b)
  "The project of build B: the directory name of its working directory."
  (let ((cwd (string-remove-suffix "/" (or (plist-get b :cwd) ""))))
    (if (string-empty-p cwd) "?" (file-name-nondirectory cwd))))

(defun neomoon-builds-shown (builds)
  "The first of BUILDS (ordered by `neomoon-builds-read') of each project."
  (let (seen)
    (cl-remove-if (lambda (b) (prog1 (member (neomoon-builds--project b) seen)
                                (push (neomoon-builds--project b) seen)))
                  builds)))

(defun neomoon-builds--summary (shown)
  "The header text for the SHOWN builds: running, finished and failed counts."
  (let* ((running (cl-count-if #'neomoon-builds--running-p shown))
         (finished (- (length shown) running))
         (failed (cl-count "failed" shown :key (lambda (b) (plist-get b :state)) :test #'equal)))
    (string-join
     (delq nil (list "Builds"
                     (and (> running 0) (format "%d running" running))
                     (and (> finished 0)
                          (format "%d finished%s" finished
                                  (if (> failed 0) (format ", %d failed" failed) "")))))
     " · ")))

(defun neomoon-builds--print-finished (b)
  "One dim line for the finished build B."
  (let* ((ok (equal (plist-get b :state) "done"))
         (updated (or (plist-get b :updated) 0))
         (took (and (plist-get b :started) (round (- updated (plist-get b :started)))))
         (start (point)))
    (insert "  "
            (propertize (concat (if ok "✓" "✗") " "
                                (string-join
                                 (delq nil (list (neomoon-builds--project b) (plist-get b :cmd)
                                                 (and took (neomoon-work-duration took))
                                                 (concat (neomoon-work--age (max 0 (round (- (float-time) updated)))) " ago")))
                                 " · "))
                        'face (if ok 'shadow '(error shadow)))
            "\n")
    (neomoon-builds--flash b start)))

(defun neomoon-builds-open-p (shown)
  "Whether the Builds fold is open: as toggled, else when a build of SHOWN runs."
  (pcase (alist-get '(builds) neomoon-work--folds nil nil #'equal)
    ('t t) ('closed nil) (_ (and (cl-some #'neomoon-builds--running-p shown) t))))

(defun neomoon-builds-print (builds)
  "Insert the Builds section for BUILDS: a fold line, then one line per project."
  (let* ((shown (neomoon-builds-shown builds))
         (open (neomoon-builds-open-p shown)))
    (neomoon-work--fold-line '(builds) open (neomoon-builds--summary shown) 'neomoon-work-heading)
    (when open
      (dolist (b shown)
        (if (neomoon-builds--running-p b) (neomoon-builds--print-one b) (neomoon-builds--print-finished b))))
    (insert "\n")))

(defun neomoon-builds-node ()
  "The `neomoon-view' node of the section, or nil when no build is shown."
  (when-let* ((builds (neomoon-builds-read)))
    (list 'builds (list builds (alist-get '(builds) neomoon-work--folds nil nil #'equal))
          (list 'builds builds))))

;;; Reactive update

(defvar neomoon-builds--watch nil "The file watch on `neomoon-builds-dir'.")

(defun neomoon-builds-update ()
  "Redraw the Builds section of the Work page, which comes and goes with them."
  (when-let* ((buf (get-buffer neomoon-work-buffer)))
    (with-current-buffer buf
      (if-let* ((node (neomoon-builds-node)))
          (if (cl-some (lambda (n) (eq (car n) 'builds)) (bound-and-true-p neomoon-view--last))
              (neomoon-view-update node)
            (neomoon-work-draw))
        (when (cl-some (lambda (n) (eq (car n) 'builds)) (bound-and-true-p neomoon-view--last))
          (neomoon-work-draw))))))

(defun neomoon-builds--event (event)
  "A change of a record of the directory: redraw."
  (when (cl-some (lambda (f) (and (stringp f) (string-suffix-p ".json" f)))
                 (nthcdr 2 event))
    (neomoon-builds-update)))

(defun neomoon-builds-watch ()
  "Watch the progress directory, once."
  (unless (and neomoon-builds--watch (file-notify-valid-p neomoon-builds--watch))
    (make-directory neomoon-builds-dir t)
    (setq neomoon-builds--watch (file-notify-add-watch neomoon-builds-dir '(change) #'neomoon-builds--event))))

(defun neomoon-builds-unwatch ()
  (when neomoon-builds--watch (file-notify-rm-watch neomoon-builds--watch))
  (setq neomoon-builds--watch nil))

;;; The phone's line

(defun neomoon-builds-line ()
  "One line for the phone: the running build, meter, count, crate, ETA; or nil."
  (when-let* ((b (seq-find #'neomoon-builds--running-p (neomoon-builds-read))))
    (format "%s %s %s%s%s" (plist-get b :cmd)
            (widgetry-meter-string (neomoon-builds--fraction b) 6)
            (neomoon-builds--count b)
            (if-let* ((c (plist-get b :current))) (concat " " c) "")
            (if-let* ((e (neomoon-builds--eta b))) (concat " · " e) ""))))

;;; Hook points of the Work page and the glance (see neomoon-app-builds.el)

(defun neomoon-builds-work-print (data)
  "Print the Builds section when DATA is its node's; non-nil then."
  (when (eq (car data) 'builds) (neomoon-builds-print (cadr data)) t))

(defun neomoon-builds-glance ()
  "The glance field of the running build's line."
  (list :builds (or (ignore-errors (neomoon-builds-line)) :null)))

(provide 'neomoon-builds)
;;; neomoon-builds.el ends here
