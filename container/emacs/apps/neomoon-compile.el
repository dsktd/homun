;;; neomoon-compile.el --- compilation buffers for agents' builds (bin/homun-compile) -*- lexical-binding: t -*-

;; `compile start' runs COMMAND in DIR with `compilation-start' (so cargo, gradle and nix
;; errors are clickable), in the buffer "*compile: <dir>: <command>*", without showing it or
;; taking focus.  When it ends, its output and then its exit status are written to
;; <neomoon-compile-dir>/<ID>.out and <ID>.status; bin/homun-compile polls for the status file.

(require 'homun-obsolete)
(require 'neomoon-paths)
(require 'compile)
(require 'neomoon-api)
(require 'neomoon-data)

(defvar neomoon-compile-dir (neomoon-service-file "emacs/compile/")
  "Where the results of finished runs are written.")

(defvar neomoon-compile-keep 20 "How many compile buffers made here stay.")

(defvar-local neomoon-compile--id nil "The run id of this buffer, nil for any other.")
(defvar-local neomoon-compile--time nil "When this buffer's run started.")
(defvar-local neomoon-compile--code nil "The exit status of the run, once known.")

(defun neomoon-compile--name (dir command)
  "A new buffer name for COMMAND run in DIR."
  (let ((short (replace-regexp-in-string "[ \t\n]+" " " command)))
    (generate-new-buffer-name
     (format "*compile: %s: %s*" (file-name-nondirectory (directory-file-name dir))
             (truncate-string-to-width short 40 nil nil "…")))))

(defun neomoon-compile--exit (status code msg)
  "Remember CODE for the finish hook; leave the message as it is."
  (setq neomoon-compile--code code)
  (cons msg status))

(defun neomoon-compile--finish (buffer _msg)
  "Write BUFFER's output, then its status, when it is one of ours."
  (when-let* ((id (buffer-local-value 'neomoon-compile--id buffer)))
    (let ((base (expand-file-name id neomoon-compile-dir))
          (code (or (buffer-local-value 'neomoon-compile--code buffer) 1)))
      (make-directory neomoon-compile-dir t)
      (with-current-buffer buffer
        (write-region (point-min) (point-max) (concat base ".out") nil 'silent))
      (write-region (format "%d\n" code) nil (concat base ".status") nil 'silent)
      (run-at-time 0 nil #'neomoon-compile--trim))))

(defun neomoon-compile--trim ()
  "Kill the oldest finished compile buffers of ours beyond `neomoon-compile-keep'."
  (let ((ours (seq-filter (lambda (b) (and (buffer-local-value 'neomoon-compile--id b)
                                           (null (get-buffer-process b))))
                          (buffer-list))))
    (dolist (b (nthcdr neomoon-compile-keep
                       (sort ours (lambda (a b) (> (buffer-local-value 'neomoon-compile--time a)
                                                   (buffer-local-value 'neomoon-compile--time b))))))
      (kill-buffer b))))

;; A finished run's process is gone only after the sentinel returns: trim from a timer.
(add-hook 'compilation-finish-functions #'neomoon-compile--finish)

(defun neomoon-compile-start (dir command id)
  "Run COMMAND in DIR as run ID, in a buffer that is not shown.  Return its name."
  (unless (file-directory-p dir) (neomoon-api--fail 'invalid "no directory %s" dir))
  (unless (string-match-p "\\`[A-Za-z0-9_.-]+\\'" id) (neomoon-api--fail 'invalid "bad id %s" id))
  (let* ((default-directory (file-name-as-directory (expand-file-name dir)))
         (name (neomoon-compile--name dir command))
         (compilation-buffer-name-function (lambda (_mode) name))
         (compilation-ask-about-save nil)
         (display-buffer-overriding-action '(display-buffer-no-window (allow-no-window . t)))
         (buffer (compilation-start command nil)))
    (with-current-buffer buffer
      (setq neomoon-compile--id id
            neomoon-compile--code nil
            neomoon-compile--time (float-time)
            compilation-exit-message-function #'neomoon-compile--exit))
    name))

(neomoon-api-define "compile start" "Run COMMAND in DIR with compilation-start in a buffer \"*compile: <dir>: <command>*\" that is not shown; when it ends its output is in compile/ID.out and its exit status in compile/ID.status under ~/claude/.services/emacs (bin/homun-compile does all this)."
    ((dir string :required t) (command string :required t) (id string :required t))
  (neomoon-compile-start dir command id))

;;; Batch checks: ERT and byte-compile in a fresh batch Emacs, then their summary

(defun neomoon-compile--elisp-file (file)
  "FILE expanded when it is an existing .el file in a git checkout under ~/claude."
  (let ((full (neomoon-api--existing 'file file)))
    (unless (and (string-suffix-p ".el" full)
                 (string-prefix-p (neomoon-root-dir) full)
                 (not (string-prefix-p (neomoon-service-file "") full))
                 (locate-dominating-file full ".git"))
      (neomoon-api--fail 'invalid "file: a .el file in a checkout under ~/claude, not %s" full))
    full))

(defun neomoon-compile--batch (files &rest tail)
  "The batch Emacs command line for FILES (all of one checkout) followed by TAIL."
  (let* ((root (or (locate-dominating-file (car files) "container/emacs")
                   (file-name-directory (car files))))
         (lisp (expand-file-name "container/emacs" root))
         (dirs (delete-dups (append (list lisp (expand-file-name "widgetry" lisp))
                                    (mapcar #'file-name-directory files)))))
    ;; The daemon's own `load-path' (consult, magit-section, ...) after the -L dirs, and the
    ;; built-in directories after it (the trailing colon).
    (mapconcat #'shell-quote-argument
               (append (list "env"
                             (concat "EMACSLOADPATH="
                                     (mapconcat #'identity (seq-filter #'stringp load-path) ":") ":")
                             (expand-file-name invocation-name invocation-directory) "-Q" "--batch")
                       (mapcan (lambda (d) (list "-L" (directory-file-name d))) dirs)
                       tail)
               " ")))

(defun neomoon-compile--sh (dir command kind)
  "Start COMMAND (POSIX-quoted) in DIR under sh, whatever the user's shell.
Return the run id."
  (let ((id (format "%s-%s" kind (neomoon-data-id)))
        (shell-file-name (or (executable-find "sh") "/bin/sh"))
        (shell-command-switch "-c"))
    (neomoon-compile-start dir command id)
    id))

(defun neomoon-compile-ert (file selector)
  "Start the ERT tests of FILE that SELECTOR (a regexp of test names) picks.
Return the run id."
  (unless (string-match-p "\\`[][A-Za-z0-9_.*+?^$|\\\\-]+\\'" selector)
    (neomoon-api--fail 'invalid "selector: a regexp of test names, not %s" selector))
  (let* ((full (neomoon-compile--elisp-file file))
         ;; As tests/el/run.sh: a scratch HOME, so no test reaches the live ~/claude/.services
         (home (make-temp-file "/var/tmp/homun-test-home-" t))
         (process-environment
          (append (list (concat "HOME=" home)
                        (concat "NEOMOON_REAL_HOME=" (or (getenv "NEOMOON_REAL_HOME") (getenv "HOMUN_REAL_HOME") (getenv "HOME")))
                        (concat "HOMUN_REAL_HOME=" (or (getenv "NEOMOON_REAL_HOME") (getenv "HOMUN_REAL_HOME") (getenv "HOME"))))
                  process-environment)))
    (neomoon-compile--sh (file-name-directory full)
                       (format "%s; s=$?; rm -rf %s; exit $s"
                               (neomoon-compile--batch
                                (list full) "-l" full "--eval"
                                (format "(ert-run-tests-batch-and-exit %S)" selector))
                               (shell-quote-argument home))
                       "ert")))

(defun neomoon-compile-check (files)
  "Start byte-compiling FILES (space separated) into a scratch directory.
Return the run id."
  (let ((full (mapcar #'neomoon-compile--elisp-file (split-string files nil t)))
        (out (make-temp-file "homun-bytecomp" t)))
    (unless full (neomoon-api--fail 'invalid "files: none given"))
    (neomoon-compile--sh (file-name-directory (car full))
                       (apply #'neomoon-compile--batch full "--eval"
                              (format "(setq byte-compile-dest-file-function (lambda (f) (expand-file-name (concat (file-name-nondirectory f) \"c\") %S)))" out)
                              "-f" "batch-byte-compile" full)
                       "bytecomp")))

(defconst neomoon-compile--summary
  "^\\(Ran [0-9]+ tests?\\|[0-9]+ unexpected\\|   FAILED\\|.*: \\(Warning\\|Error\\):\\|Error: \\|Compilation \\(finished\\|exited\\)\\)"
  "Lines of a run's output that make its summary.")

(defun neomoon-compile-result (id)
  "The state of run ID as a plist: done, status, summary lines and the last lines."
  (unless (string-match-p "\\`[A-Za-z0-9_.-]+\\'" id) (neomoon-api--fail 'invalid "bad id %s" id))
  (let ((status (expand-file-name (concat id ".status") neomoon-compile-dir))
        (out (expand-file-name (concat id ".out") neomoon-compile-dir)))
    (if (not (file-exists-p status))
        (list :id id :done :json-false)
      (with-temp-buffer
        (insert-file-contents out)
        (let ((lines (split-string (buffer-string) "\n" t)))
          (list :id id :done t
                :status (with-temp-buffer (insert-file-contents status) (string-to-number (buffer-string)))
                :summary (vconcat (seq-take (seq-filter (lambda (l) (string-match-p neomoon-compile--summary l)) lines) 60))
                :tail (vconcat (last lines 8))))))))

(neomoon-api-define "ert run" "Run the ERT tests of FILE (a .el file in a checkout under ~/claude) that SELECTOR picks (a regexp of test names, default all) in a fresh batch Emacs with the checkout's container/emacs on the load path; answers {id}: read the result with compile_result."
    ((file string :required t) (selector string :default "."))
  (json-encode (list :id (neomoon-compile-ert file selector))))

(neomoon-api-define "compile check" "Byte-compile FILES (space separated .el files of one checkout under ~/claude) in a fresh batch Emacs into a scratch directory, so no .elc lands in the tree; answers {id}: read the warnings with compile_result."
    ((files string :required t))
  (json-encode (list :id (neomoon-compile-check files))))

(neomoon-api-define "compile result" "The run ID of compile_start, ert_run or compile_check: done false while it runs, else its exit status, summary (test counts, failures, warnings, errors) and last lines.  Read-only."
    ((id string :required t))
  (json-encode (neomoon-compile-result id)))

(provide 'neomoon-compile)
;;; neomoon-compile.el ends here
