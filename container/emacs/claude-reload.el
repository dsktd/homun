;;; claude-reload.el --- Load Neomoon's Elisp again when it changes on disk -*- lexical-binding: t -*-

;; The daemon watches the directories of the files in `claude-reload-files' (file-notify, so an
;; editor's rename-over-write is seen too).  A change arms a per-file timer; once the file has
;; stopped changing (same size and mtime on two looks `claude-reload-settle' seconds apart) and
;; reads as complete forms, its source (never a stale .elc) is loaded, the buffers it draws are
;; redrawn and one line goes to the events log (event "reload", file, ok or error).  A file that
;; does not read keeps the old definitions and toasts; one that fails mid-load keeps what ran.
;; Loading never writes a watched file, so it cannot loop.  `claude-auto-reload' turns it off.

;;; Code:

(require 'neomoon-paths)
(require 'neomoon-sched)

(require 'filenotify)
(require 'json)
(require 'subr-x)
(declare-function claude-board--draw "claude-board")
(declare-function claude-transcript-refresh "claude-transcript")
(declare-function claude-transcript-buffer-p "claude-transcript-faces")
(declare-function claude-update--draw "claude-update")
(declare-function claude-preview-superseded "claude-preview")
(declare-function neomoon-live-reload-owns-p "neomoon-live-reload")

(defcustom claude-auto-reload t
  "Load a Neomoon Elisp file again when it changes on disk."
  :type 'boolean :group 'claude)

(defvar claude-reload-settle 1.0 "Seconds a file must stay unchanged before it is loaded.")

(defvar claude-reload-files
  (list (concat (or (getenv "CLAUDE_EMACS_CONF") "/opt/homun/emacs") "/claude-*.el")
        (concat (or (getenv "CLAUDE_EMACS_CONF") "/opt/homun/emacs") "/homun-*.el")
        (concat (or (getenv "CLAUDE_EMACS_CONF") "/opt/homun/emacs") "/widgetry/widgetry*.el"))
  "File names and globs to watch.")

(defvar claude-reload-log (neomoon-service-file "events/log.jsonl"))

(defvar claude-reload--watches nil "Descriptors from `file-notify-add-watch'.")
(defvar claude-reload--timers nil "Files whose load waits in the scheduler.")
(defvar claude-reload--seen nil "Alist of (FILE . (MTIME . SIZE)) of what was last loaded.")

(declare-function claude-errwatch-record "claude-errwatch")

(defvar claude-reload--user-forms nil
  "Alist of (FILE . FORMS): the top-level forms of a user init.el at its last load.")

(defun claude-reload--user-file-p (file)
  "Non-nil when FILE is a .el file in one of `neomoon-user-config-dirs'."
  (and (string-suffix-p ".el" file)
       (cl-some (lambda (dir) (file-in-directory-p file (expand-file-name dir)))
                neomoon-user-config-dirs)))

(defun claude-reload--matches-p (file)
  "Non-nil when FILE is a source file `claude-reload-files' or a user dir names."
  (and (string-suffix-p ".el" file)
       (or (claude-reload--user-file-p file)
           (cl-some (lambda (pattern)
                      (string-match-p (wildcard-to-regexp pattern) file))
                    claude-reload-files))))

(defun claude-reload--forms (file)
  "The top-level forms of FILE, or nil when it does not read."
  (condition-case nil
      (with-temp-buffer
        (insert-file-contents file)
        (goto-char (point-min))
        (let (forms)
          (condition-case nil
              (while t (push (read (current-buffer)) forms))
            (end-of-file))
          (nreverse forms)))
    (error nil)))

(defun claude-reload--snapshot (file)
  "Remember FILE's forms as what is loaded now."
  (setf (alist-get file claude-reload--user-forms nil nil #'equal)
        (claude-reload--forms file)))

(defun claude-reload--user-report (file err)
  "Report ERR of loading user FILE to errwatch and the reload log."
  (claude-reload--log file nil (if (stringp err) err (error-message-string err)))
  (ignore-errors
    (claude-errwatch-record "error" file
                            (list 'error (format "%s: %s" file
                                                 (if (stringp err) err (error-message-string err)))))))

(defun claude-reload--user-finish (file elc)
  "Load user FILE after its batch check (ELC, or nil when it failed to compile).
An init.el evaluates only the top-level forms that changed since its last load
when it has a snapshot; any other file loads whole."
  (if (not elc)
      (claude-reload--user-report file "does not byte-compile (kept the old definitions)")
    (unwind-protect
        (condition-case err
            (let* ((init (equal (file-name-nondirectory file) "init.el"))
                   (old (and init (assoc file claude-reload--user-forms)))
                   (new (and init (claude-reload--forms file))))
              (cond ((and old new)
                     (dolist (form new)
                       (unless (member form (cdr old)) (eval form t))))
                    (init (load file nil t t))
                    (t (load elc nil t t)))
              (when init (claude-reload--snapshot file))
              (claude-reload--log file t ""))
          (error (claude-reload--user-report file err)))
      (ignore-errors (delete-file elc)))))

(defun claude-reload--stamp (file)
  "(MTIME . SIZE) of FILE, or nil."
  (when-let* ((attrs (file-attributes file)))
    (cons (float-time (file-attribute-modification-time attrs)) (file-attribute-size attrs))))

(defun claude-reload--readable-p (file)
  "Non-nil when FILE is made of complete forms."
  (with-temp-buffer
    (insert-file-contents file)
    (emacs-lisp-mode)
    (condition-case nil (progn (check-parens) t) (error nil))))

(defun claude-reload--log (file ok detail)
  "Append the \"reload\" event of FILE to the events log."
  (ignore-errors
    (make-directory (file-name-directory claude-reload-log) t)
    (write-region (concat (json-serialize
                           `((ts . ,(floor (float-time))) (event . "reload") (session . "")
                             (kind . ,(if ok "ok" "error")) (file . ,(file-name-nondirectory file))
                             (summary . ,(format "%s %s" (file-name-nondirectory file)
                                                 (if ok "reloaded" (concat "failed: " detail))))))
                          "\n")
                  nil claude-reload-log 'append 'silent)))

(defvar claude-reload--redraw-files nil "Files whose buffers wait for an idle redraw.")

(defun claude-reload--redraw-later (file)
  "Redraw FILE's buffers once Emacs has been idle a second.
A transcript render takes seconds; drawn at once it froze typing and
scrolling whenever a commit reloaded the renderer.  Reloads in a row share
one redraw."
  (cl-pushnew file claude-reload--redraw-files :test #'equal)
  (neomoon-sched-after-idle
   1 (lambda ()
       (let ((files claude-reload--redraw-files))
         (setq claude-reload--redraw-files nil)
         (dolist (f (delete-dups (mapcar #'claude-reload--redraw-kind files)))
           (when f (claude-reload--redraw-kind-now f)))))
   'reload-redraw))

(defun claude-reload--redraw-kind (file)
  "The major mode of the buffers FILE draws, or nil."
  (let ((name (file-name-nondirectory file)))
    (cond ((string-prefix-p "claude-board" name) 'claude-board-mode)
          ((or (string-prefix-p "claude-transcript" name)
               (string-prefix-p "widgetry" name))
           'claude-transcript-mode)
          ((string-prefix-p "claude-update" name) 'claude-update-mode))))

(defun claude-reload--redraw-kind-now (kind)
  "Redraw every buffer in KIND."
  (dolist (buffer (buffer-list))
    (when (buffer-live-p buffer) ; a redraw can kill buffers still in the list
      (with-current-buffer buffer (when (if (eq kind 'claude-transcript-mode)
                  (claude-transcript-buffer-p)
                (derived-mode-p kind))
          (neomoon-sched-guard "reload-redraw"
            (pcase kind
              ('claude-board-mode (claude-board--draw))
              ;; The turns it shows: the default count differs after "more" and drew it all again
              ('claude-transcript-mode (claude-transcript-refresh (bound-and-true-p claude-transcript--turns)))
              ('claude-update-mode (claude-update--draw)))))))))

;; Loading the source would leave every function in FILE interpreted, several times slower on
;; every timer and redraw until the next restart; so compile it to a temporary .elc first, and
;; load the source only when that compile fails.
(require 'bytecomp)
(require 'cl-lib)
(defun claude-reload--load (file)
  "Load FILE byte-compiled; fall back to its source when it does not compile."
  (let* ((elc (make-temp-file "claude-reload-" nil ".elc"))
         (byte-compile-dest-file-function (lambda (_) elc))
         (byte-compile-log-warning-function #'ignore))
    (unwind-protect
        (if (ignore-errors (byte-compile-file file))
            (load elc nil t t)
          (load file nil t t))
      (delete-file elc))))

(defun claude-reload--compile-async (file done)
  "Byte-compile FILE in a batch child of this Emacs; DONE gets the .elc or nil.
Compiling the transcript renderer in the daemon took seconds of main thread and
gigabytes of garbage, a stall on every live reload."
  (let* ((elc (make-temp-file "claude-reload-" nil ".elc"))
         (paths (make-temp-file "claude-reload-" nil ".el"
                                (format ";;; -*- lexical-binding: t -*-\n(setq load-path '%S)\n"
                                        load-path)))
         (form (format "(progn (require 'bytecomp) (setq byte-compile-dest-file-function (lambda (_) %S)) (kill-emacs (if (byte-compile-file %S) 0 1)))"
                       elc file)))
    (condition-case nil
        (make-process
         :name "claude-reload-compile" :noquery t :buffer nil
         :command (list (expand-file-name invocation-name invocation-directory)
                        "--batch" "-Q" "-l" paths "--eval" form)
         :sentinel (lambda (proc _)
                     (unless (process-live-p proc)
                       (delete-file paths)
                       (funcall done (and (eq (process-exit-status proc) 0)
                                          (> (file-attribute-size (file-attributes elc)) 0)
                                          elc)))))
      (error (delete-file paths) (funcall done nil)))))

(defun claude-reload--finish (file elc)
  "Load ELC (or FILE's source when ELC is nil), queue the redraw, log."
  (let ((name (file-name-nondirectory file)))
    (condition-case err
        (progn (unwind-protect (if elc (load elc nil t t) (claude-reload--load file))
                 (when elc (ignore-errors (delete-file elc))))
               (claude-reload--redraw-later file)
               (claude-reload--log file t "")
               (when (fboundp 'claude-gc-after-reload) (claude-gc-after-reload))
               ;; main's copy now replaces what a preview loaded of this file
               (when (featurep 'claude-preview) (ignore-errors (claude-preview-superseded file))))
      (error (claude-reload--log file nil (error-message-string err))
             (message "Claude reload: %s failed: %s" name (error-message-string err))))))

(defun claude-reload-file-async (file)
  "Compile FILE outside the daemon, then load it and redraw at idle."
  (if (not (claude-reload--readable-p file))
      (progn (claude-reload--log file nil "does not read (kept the old definitions)")
             (message "Claude reload: %s does not read; kept the old definitions"
                      (file-name-nondirectory file)))
    (add-to-list 'load-path (file-name-directory file) t) ; a new file's requires
    (claude-reload--compile-async
     file (lambda (elc)
            (if (claude-reload--user-file-p file)
                (claude-reload--user-finish file elc)
              (claude-reload--finish file elc))))))

(defun claude-reload--settled (file before)
  "Load FILE if its stamp still equals BEFORE, else look again later."
  (setq claude-reload--timers (delete file claude-reload--timers))
  (let ((now (claude-reload--stamp file)))
    (cond ((null now))
          ((not (equal now before)) (claude-reload--arm file now))
          ((equal now (alist-get file claude-reload--seen nil nil #'equal)))
          (t (setf (alist-get file claude-reload--seen nil nil #'equal) now)
             (claude-reload-file-async file)))))

(defun claude-reload--arm (file &optional stamp)
  "Look at FILE again in `claude-reload-settle' seconds."
  (let ((stamp (or stamp (claude-reload--stamp file))))
    (neomoon-sched-cancel (cons 'reload file))
    (cl-pushnew file claude-reload--timers :test #'equal)
    (neomoon-sched-after-idle 0 (lambda () (claude-reload--settled file stamp))
                              (cons 'reload file) :wait claude-reload-settle)))

(defun claude-reload--event (event)
  (pcase-let ((`(,_ ,action ,file . ,rest) event))
    (let ((target (if (eq action 'renamed) (car rest) file)))
      (when (and claude-auto-reload (memq action '(changed created renamed))
                 (stringp target) (claude-reload--matches-p target)
                 ;; a live landing is loaded by neomoon-live-reload, in order and in slices
                 (or (claude-reload--user-file-p target)
                     (not (fboundp 'neomoon-live-reload-owns-p))
                     (not (neomoon-live-reload-owns-p))))
        (claude-reload--arm target)))))

(defun claude-reload-start ()
  "Watch the directories of `claude-reload-files'."
  (claude-reload-stop)
  (dolist (dir (delete-dups (append (mapcar #'file-name-directory claude-reload-files)
                                    (mapcar (lambda (d) (file-name-as-directory (expand-file-name d)))
                                            neomoon-user-config-dirs))))
    (when (file-directory-p dir)
      (push (file-notify-add-watch dir '(change) #'claude-reload--event) claude-reload--watches)))
  ;; what an init.el has loaded now, so its first change re-evaluates only the changed forms
  (dolist (dir neomoon-user-config-dirs)
    (let ((init (expand-file-name "init.el" dir)))
      (when (file-regular-p init) (claude-reload--snapshot init)))))

(defun claude-reload-stop ()
  (mapc #'file-notify-rm-watch claude-reload--watches)
  (setq claude-reload--watches nil)
  (dolist (file claude-reload--timers) (neomoon-sched-cancel (cons 'reload file)))
  (setq claude-reload--timers nil))

(provide 'claude-reload)
;;; claude-reload.el ends here
