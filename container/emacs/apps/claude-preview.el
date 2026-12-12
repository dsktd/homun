;;; claude-preview.el --- Put a branch's Elisp live before it lands -*- lexical-binding: t -*-

;; Elisp on an agent's branch waits in the merge queue before the live reload picks it up from
;; main.  `claude-preview-load' puts the files of a worktree (~/claude/<workspace>/homun) into the
;; running daemon once they passed their own checks, in a batch Emacs: byte-compile with warnings
;; as errors, then the ERT files that belong to them (tests/el/<name>-test.el).  A ledger in the
;; state directory keeps branch, sha, files and time of each preview (at most `claude-preview-max'
;; branches); the Work page shows each as a pill with Revert.
;;
;; A preview ends by `claude-preview-revert' (the main tree's copy of each file is loaded again),
;; by a live reload of main (`claude-preview-superseded', called by claude-reload), or by
;; `claude-preview-sweep' (every 30 s): a dropped branch (its worktree is gone or left the branch)
;; or one whose land failed is reverted by itself, a landed one is cleared.  Every step is an event
;; of source `preview' on the event log.  The files that crashed the daemon when loaded live
;; (init.el, neomoon.el, the cockpit.el stub, neomoon-paths.el and `neomoon-elc-skip') are never accepted.

;;; Code:

(require 'cl-lib)
(require 'neomoon-compat)
(require 'neomoon-sched)
(require 'json)
(require 'subr-x)
(require 'neomoon-paths)
(require 'neomoon-data)
(require 'neomoon-elc nil t)             ; not shipped to the phone (clientSkip)
(defvar neomoon-elc-skip)
(require 'claude-reload)
(require 'neomoon-events nil t)
(declare-function neomoon-events-emit "neomoon-events")
(declare-function neomoon-work-draw "neomoon-work")
(declare-function neomoon-button "neomoon-button")
(defvar neomoon-work-buffer)

(defconst claude-preview-refused (append (if (boundp 'neomoon-elc-skip)
                                  neomoon-elc-skip
                                '("init.el" "cockpit.el" "neomoon.el" "neomoon-dir.el" "neomoon-elc.el" "homun-dir.el" "homun-elc.el"))
                              '("neomoon-paths.el"))
  "Files (relative to container/emacs) that a preview never loads.")

(defvar claude-preview-max 5 "Branches that may be previewed at once.")
(defvar claude-preview-timeout 300 "Seconds a batch child of the gate may run.")
(defvar claude-preview-directory (neomoon-service-file "preview/")
  "The state directory: ledger.json.")
(defvar claude-preview-main-dir nil
  "The main live tree's container/emacs; nil means `neomoon-cockpit-dir'.")
(defvar claude-preview-queue-dir (neomoon-state-service-file "merge-queue/")
  "The merge queue's spool, one JSON entry per land.")
(defvar claude-preview-emit-function
  (lambda (kind key &optional data) (when (fboundp 'neomoon-events-emit)
                                      (neomoon-events-emit "preview" kind key data)))
  "Called with KIND, KEY and DATA (a plist) to put an event on the log.")

(defun claude-preview--main-dir ()
  (file-name-as-directory (or claude-preview-main-dir (bound-and-true-p neomoon-cockpit-dir)
                              (neomoon-launcher-file "container/emacs/"))))

;;; Allowlist

(defun claude-preview--worktree (path)
  "The true name of PATH if it is a worktree <root>/<ws>/homun, else error."
  (let* ((wt (directory-file-name (file-truename (expand-file-name path))))
         (rel (file-relative-name wt (file-truename neomoon-root))))
    (unless (and (string-match "\\`\\([^/.][^/]*\\)/homun\\'" rel)
                 (not (equal (match-string 1 rel) "_tools"))
                 (file-directory-p wt) (file-exists-p (expand-file-name ".git" wt)))
      (user-error "Not a worktree %s/<workspace>/homun: %s" neomoon-root path))
    wt))

(defun claude-preview--files (wt files)
  "FILES as names under WT's container/emacs; a user-error unless allowed."
  (unless (and (proper-list-p files) files) (user-error "files: a list of at least one file"))
  (let ((dir (file-name-as-directory (file-truename (expand-file-name "container/emacs/" wt)))))
    (delete-dups
     (mapcar
      (lambda (f)
        (unless (stringp f) (user-error "files: not a name: %S" f))
        (let* ((name (string-remove-prefix "container/emacs/" f))
               (abs (file-truename (expand-file-name name dir)))
               (rel (and (file-in-directory-p abs dir) (file-relative-name abs dir))))
          (unless (and rel (string-suffix-p ".el" rel) (file-regular-p abs)
                       ;; a link must not lead out of the worktree
                       (equal abs (expand-file-name name dir)))
            (user-error "Not a container/emacs/**/*.el file of the worktree: %s" f))
          (when (member rel claude-preview-refused)
            (user-error "%s is never previewed (it loads before Neomoon can recover)" rel))
          rel))
      files))))

;;; Gate

(defun claude-preview--run (dir args done)
  "Start this Emacs in batch with ARGS in DIR and return at once.
DONE is called from the process sentinel with (EXIT . OUTPUT); a child that
runs longer than `claude-preview-timeout' seconds is killed."
  (let* ((home (make-temp-file "claude-preview-home-" t))
         (buf (generate-new-buffer " *claude-preview*"))
         (default-directory (file-name-as-directory dir))
         (process-environment (cons (concat "HOME=" home) process-environment)))
    (make-process
     :name "claude-preview" :buffer buf :noquery t :connection-type 'pipe
     :command (cons (expand-file-name invocation-name invocation-directory)
                    (cons "--batch" (cons "-Q" args)))
     :sentinel (lambda (proc _)
                 (unless (process-live-p proc)
                   (neomoon-sched-cancel (cons 'claude-preview-timeout buf))
                   (let ((result (cons (process-exit-status proc)
                                       (with-current-buffer buf (buffer-string)))))
                     (kill-buffer buf)
                     (delete-directory home t)
                     (funcall done result)))))
    (neomoon-sched-after-idle 0 (lambda () (when-let* ((p (get-buffer-process buf)))
                                             (kill-process p)))
                              (cons 'claude-preview-timeout buf)
                              :wait claude-preview-timeout :always t)))

(defun claude-preview--paths (wt)
  "A form that puts WT's source directories ahead of the daemon's `load-path'."
  (let ((dir (expand-file-name "container/emacs" wt)))
    (format "(setq load-path (append '%S '%S load-path))"
            (list dir (concat dir "/apps") (concat dir "/widgetry") (concat dir "/widgetry/test")
                  (expand-file-name "tests/el" wt))
            ;; the batch Emacs runs -Q: give it the daemon's packages (consult, evil, ...)
            (seq-filter (lambda (d) (string-match-p "/elpa/" d)) load-path))))

(defun claude-preview--tests (wt files)
  "The ERT files of WT that belong to FILES."
  (let (out)
    (dolist (rel files)
      (let ((base (file-name-sans-extension (file-name-nondirectory rel))))
        (dolist (f (list (format "tests/el/%s-test.el" base)
                         (format "container/emacs/widgetry/test/%s-test.el" base)))
          (when (file-exists-p (expand-file-name f wt)) (cl-pushnew (expand-file-name f wt) out :test #'equal)))))
    (nreverse out)))

(defun claude-preview--gate (wt files elc-dir done)
  "Compile FILES of WT into ELC-DIR, then run their ERT files, without waiting.
DONE is called with nil when both passed, else with the failure text."
  (let ((src (file-name-as-directory (expand-file-name "container/emacs" wt))))
    (claude-preview--run
     wt (list "--eval" (claude-preview--paths wt)
              "--eval"
              (format "(progn (require 'bytecomp) (setq byte-compile-error-on-warn t byte-compile-dest-file-function (lambda (f) (expand-file-name (concat (file-relative-name f %S) \"c\") %S))) (dolist (f '%S) (make-directory (file-name-directory (expand-file-name (concat f \"c\") %S)) t) (unless (eq t (byte-compile-file (expand-file-name f %S))) (message \"%%s did not compile\" f) (kill-emacs 1))))"
                      src elc-dir files elc-dir src))
     (lambda (compile)
       (let ((tests (claude-preview--tests wt files)))
         (cond ((not (eq 0 (car compile)))
                (funcall done (format "byte-compile failed:\n%s" (cdr compile))))
               ((null tests) (funcall done nil))
               (t (claude-preview--run
                   wt (append (list "--eval" (claude-preview--paths wt)
                                    "--eval" "(defvar neomoon-layout-short-height 0)")
                              (cl-mapcan (lambda (f) (list "-l" f)) tests)
                              (list "--eval" "(ert-run-tests-batch-and-exit t)"))
                   (lambda (run)
                     (funcall done (unless (eq 0 (car run))
                                     (format "tests failed:\n%s" (cdr run)))))))))))))

;;; Ledger

(defun claude-preview--ledger-file () (expand-file-name "ledger.json" claude-preview-directory))

(defun claude-preview-list ()
  "The active previews, newest first, as plists of :id :branch :sha :worktree
:files and :time."
  (ignore-errors
    (let ((data (json-parse-string (neomoon-data-slurp (claude-preview--ledger-file))
                                   :object-type 'plist :array-type 'list)))
      ;; a restarted daemon loaded main's files again: the old previews are gone
      (and (eq (plist-get data :pid) (emacs-pid)) (plist-get data :previews)))))

(defun claude-preview--write (entries)
  "Make ENTRIES the ledger and redraw the Work page."
  (neomoon-data-write-atomic
   (claude-preview--ledger-file)
   (json-serialize
    (list :pid (emacs-pid)
          :previews (vconcat (mapcar (lambda (e) (plist-put (copy-sequence e) :files
                                                            (vconcat (plist-get e :files))))
                                     entries)))))
  (claude-preview--redraw))

(defun claude-preview--redraw ()
  (when-let* (((fboundp 'neomoon-work-draw))
              (buf (and (boundp 'neomoon-work-buffer) (get-buffer neomoon-work-buffer)))
              ((get-buffer-window buf t)))
    (ignore-errors (neomoon-work-draw buf))))

(defun claude-preview--emit (kind entry &rest data)
  (ignore-errors
    (funcall claude-preview-emit-function kind (plist-get entry :id)
             (append (list :branch (plist-get entry :branch) :sha (plist-get entry :sha)
                           :files (vconcat (plist-get entry :files)))
                     data))))

(defun claude-preview--entry (id)
  (or (cl-find id (claude-preview-list) :key (lambda (e) (plist-get e :id)) :test #'equal)
      (user-error "No preview %s" id)))

(defun claude-preview--remove (id)
  (claude-preview--write (cl-remove id (claude-preview-list) :key (lambda (e) (plist-get e :id)) :test #'equal)))

;;; Load

(defun claude-preview--git (wt &rest args)
  (with-temp-buffer
    (let ((default-directory (file-name-as-directory wt)))
      (and (zerop (apply #'call-process "git" nil '(t nil) nil args))
           (string-trim (buffer-string))))))

(defun claude-preview--load-file (file)
  "Load FILE compiled and queue the redraw of what it draws."
  (claude-reload--load file)
  (claude-reload--redraw-later file))

(defvar claude-preview--pending nil
  "Plists (:id :branch :state :why :time) of the loads that are checking or failed.")

(defun claude-preview--set-pending (entry state &optional why)
  (setq claude-preview--pending
        (cons (list :id (plist-get entry :id) :branch (plist-get entry :branch)
                    :sha (plist-get entry :sha) :files (plist-get entry :files)
                    :time (plist-get entry :time) :state state :why why)
              (cl-remove (plist-get entry :id) claude-preview--pending
                         :key (lambda (e) (plist-get e :id)) :test #'equal))))

(defun claude-preview--clear-pending (entry)
  (setq claude-preview--pending
        (cl-remove (plist-get entry :id) claude-preview--pending
                   :key (lambda (e) (plist-get e :id)) :test #'equal)))

(defun claude-preview-states ()
  "Every preview as a plist with a :state: checking, failed (with :why) or loaded."
  (append claude-preview--pending
          (mapcar (lambda (e) (plist-put (copy-sequence e) :state "loaded"))
                  (claude-preview-list))))

(defun claude-preview--fail (entry why)
  "The load of ENTRY failed with WHY: say so, and revert its branch's old preview."
  (let ((old (cl-find (plist-get entry :branch) (claude-preview-list)
                      :key (lambda (e) (plist-get e :branch)) :test #'equal)))
    (claude-preview--set-pending entry "failed" (truncate-string-to-width why 2000))
    (claude-preview--emit "preview.gate-failed" entry :why (truncate-string-to-width why 400))
    (when old (claude-preview--auto-revert old "its new version failed its gate"))
    (claude-preview--redraw)))

(defun claude-preview--finish (entry files elc-dir why)
  "The gate of ENTRY ended (WHY is nil when it passed): load FILES from ELC-DIR."
  (unwind-protect
      (if why (claude-preview--fail entry why)
        (condition-case err
            (let* ((ledger (claude-preview-list))
                   (old (cl-find (plist-get entry :branch) ledger
                                 :key (lambda (e) (plist-get e :branch)) :test #'equal))
                   (entry (plist-put (copy-sequence entry) :files
                                     (delete-dups (append (plist-get old :files) files)))))
              (condition-case err
                  (dolist (rel files)
                    (load (expand-file-name (concat rel "c") elc-dir) nil t t)
                    (claude-reload--redraw-later (expand-file-name rel (claude-preview--main-dir))))
                (error (claude-preview--restore files)
                       (signal (car err) (cdr err))))
              (claude-preview--clear-pending entry)
              (claude-preview--write (cons entry (cl-remove old ledger :test #'eq)))
              (claude-preview--emit "preview.load" entry)
              (claude-preview--start-timer))
          (error (claude-preview--fail entry (format "loading failed, main's copy restored: %s"
                                                     (error-message-string err))))))
    (ignore-errors (delete-directory elc-dir t))))

(defun claude-preview-load (worktree files)
  "Start the gate of FILES of WORKTREE and return at once with the pending entry.
When it passes, the files are loaded and the ledger and a `preview.load' event
say so; a failure is a `preview.gate-failed' event and state failed in
`claude-preview-states'.  A user-error names what refused it outright."
  (let* ((wt (claude-preview--worktree worktree))
         (files (claude-preview--files wt files))
         (branch (claude-preview--git wt "rev-parse" "--abbrev-ref" "HEAD"))
         (sha (claude-preview--git wt "rev-parse" "--short" "HEAD"))
         (ledger (claude-preview-list))
         (old (cl-find branch ledger :key (lambda (e) (plist-get e :branch)) :test #'equal)))
    (when (or (null branch) (member branch '("HEAD" "main")) (null sha))
      (user-error "The worktree is not on a feature branch"))
    (when (cl-find-if (lambda (e) (and (equal (plist-get e :branch) branch)
                                       (equal (plist-get e :state) "checking")))
                      claude-preview--pending)
      (user-error "%s is being checked already" branch))
    (when (and (not old) (>= (+ (length ledger)
                                (cl-count "checking" claude-preview--pending
                                          :key (lambda (e) (plist-get e :state)) :test #'equal))
                             claude-preview-max))
      (user-error "%d previews are active; revert one first" claude-preview-max))
    (let* ((elc-dir (make-temp-file "claude-preview-elc-" t))
           (entry (list :id (substring (secure-hash 'sha1 branch) 0 6) :branch branch :sha sha
                        :worktree wt :time (floor (float-time)) :files files)))
      (claude-preview--set-pending entry "checking")
      (claude-preview--redraw)
      (condition-case err
          (claude-preview--gate
           wt files elc-dir
           (lambda (why)
             (condition-case err (claude-preview--finish entry files elc-dir why)
               (error (claude-preview--fail entry (error-message-string err))))))
        (error (delete-directory elc-dir t)
               (claude-preview--clear-pending entry)
               (signal (car err) (cdr err))))
      (list :id (plist-get entry :id) :branch branch :state "checking"))))

;;; Revert and the ends

(defun claude-preview--restore (files)
  "Load the main tree's copy of each of FILES; the names it could not restore."
  (let (lost)
    (dolist (rel files)
      (let ((main (expand-file-name rel (claude-preview--main-dir))))
        (if (and (file-regular-p main)
                 (condition-case nil (progn (claude-preview--load-file main) t) (error nil)))
            nil
          (push rel lost))))
    (nreverse lost)))

(defun claude-preview--end (entry)
  "Drop ENTRY from the ledger; load again other previews' share."
  (claude-preview--remove (plist-get entry :id))
  (dolist (other (claude-preview-list))
    (dolist (rel (cl-intersection (plist-get other :files) (plist-get entry :files) :test #'equal))
      (ignore-errors
        (claude-preview--load-file
         (expand-file-name (concat "container/emacs/" rel) (plist-get other :worktree)))))))

(defun claude-preview-revert (id &optional event)
  "Restore the previous definitions of preview ID, from the main tree; a text."
  (let* ((entry (claude-preview--entry id))
         (lost (claude-preview--restore (plist-get entry :files))))
    (claude-preview--end entry)
    (claude-preview--emit (or event "preview.revert") entry :lost (vconcat lost))
    (format "reverted %s (%s)%s" id (plist-get entry :branch)
            (if lost (format "; no main copy of %s, its new definitions stay until a restart"
                             (string-join lost ", "))
              ""))))

(defun claude-preview--auto-revert (entry why)
  "Revert ENTRY by itself and say so."
  (ignore-errors
    (claude-preview-revert (plist-get entry :id) "preview.auto-revert"))
  (message "Preview of %s reverted: %s" (plist-get entry :branch) why))

(defun claude-preview-superseded (file)
  "FILE of the main tree was loaded again, replacing what a preview loaded."
  (let ((rel (file-relative-name file (claude-preview--main-dir))))
    (dolist (entry (claude-preview-list))
      (when (member rel (plist-get entry :files))
        (let ((left (remove rel (plist-get entry :files))))
          (claude-preview--emit "preview.superseded" entry :file rel)
          (if left
              (claude-preview--write
               (mapcar (lambda (e) (if (equal (plist-get e :id) (plist-get entry :id))
                                       (plist-put (copy-sequence e) :files left) e))
                       (claude-preview-list)))
            (claude-preview--remove (plist-get entry :id))))))))

(defun claude-preview--queue-state (entry)
  "The final state of ENTRY's branch in the merge queue, if after the preview."
  (let (best)
    (dolist (f (ignore-errors (directory-files claude-preview-queue-dir t "\\.json\\'")))
      (let ((q (ignore-errors (with-temp-buffer (insert-file-contents f)
                                              (json-parse-buffer :object-type 'plist)))))
        (when (and q (equal (plist-get q :branch) (plist-get entry :branch))
                   (member (plist-get q :state) '("landed" "conflict" "gate-failed" "failed"))
                   (>= (or (plist-get q :done) (plist-get q :submitted) 0) (plist-get entry :time))
                   (or (null best) (> (or (plist-get q :done) 0) (or (plist-get best :done) 0))))
          (setq best q))))
    (plist-get best :state)))

(defun claude-preview-sweep ()
  "End the previews whose branch landed, was dropped or failed its land."
  (dolist (entry (claude-preview-list))
    (let ((wt (plist-get entry :worktree)) (state (claude-preview--queue-state entry)))
      (cond ((equal state "landed")
             (claude-preview--end entry)
             (claude-preview--emit "preview.landed" entry))
            ((member state '("conflict" "gate-failed" "failed"))
             (claude-preview--auto-revert entry (format "its land ended %s" state)))
            ((not (and (file-directory-p wt)
                       (equal (claude-preview--git wt "rev-parse" "--abbrev-ref" "HEAD")
                              (plist-get entry :branch))))
             (claude-preview--auto-revert entry "the branch was dropped"))))))

(defun claude-preview--start-timer ()
  (unless (neomoon-sched-next-time 'claude-preview-sweep)
    (neomoon-sched-every 30 #'claude-preview-sweep 'claude-preview-sweep)))

(defun claude-preview--stop-timer ()
  (neomoon-sched-cancel 'claude-preview-sweep))

;;; Work page

(defun claude-preview-print (entries)
  "Insert the previews section: for each of ENTRIES a pill and Revert."
  (require 'neomoon-button)
  (insert (propertize "Previewing" 'face 'bold) "  ")
  (dolist (e entries)
    (let ((id (plist-get e :id)))
      (insert (propertize (format "previewing: %s" (plist-get e :branch)) 'face 'shadow) " "
              (neomoon-button "Revert" 'secondary
                            (lambda () (condition-case err (claude-preview-revert id)
                                         (user-error (message "%s" (cadr err)))))
                            nil :help "Load main's copy of these files again")
              "  ")))
  (insert "\n\n"))

(defun claude-preview-node ()
  "The `neomoon-view' node of the section, or nil without a preview."
  (when-let* ((entries (claude-preview-list)))
    (list 'preview (list entries) (list 'preview entries))))

(provide 'claude-preview)
;;; claude-preview.el ends here
