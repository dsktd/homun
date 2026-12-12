;;; neomoon-live-reload.el --- Load a landing's Elisp into the daemon, in order and in slices -*- lexical-binding: t -*-

;; When the live checkout moves from one rev to the next, `neomoon-live-reload' loads the
;; changed Elisp without stalling the daemon:
;;
;; 1. Change set: the .el files under container/emacs (widgetry included, tests left out) that
;;    differ between the two revs, from `git diff --name-status' in the clone under .bare that
;;    has them, or the FILES given.  Of a diff, only files whose feature is loaded are loaded,
;;    plus each added app (manifest, and library unless disabled) and changed files a loaded
;;    one requires (even through other changed files), so a dependency's new definitions
;;    arrive first; the rest come in with their first `require', from source (step 3 clears
;;    the cache).
;; 2. Order.  The rule: a changed file X also brings back each loaded file that
;;    `neomoon-live-reload-rerun-after' lists after X, because that file sets state at load
;;    time that only it sets (reloading widgetry-core.el alone left every button blank until
;;    widgetry-gpu.el ran again).  Then a file comes after the files of the set it `require's
;;    and after those the table lists before it; ties and cycles go by name.
;; 3. Slices.  Each file is byte-compiled by a batch child (never in the daemon, never an old
;;    .elc: the compile is fresh, docstrings inline, so its forms read back on their own).  Its
;;    forms are evaluated `neomoon-live-reload-slice' seconds at a time with `run-at-time' 0
;;    between slices; a file that does not compile goes form by form from its source.  A form
;;    slower than `neomoon-live-reload-slow' is noted with file, line and time.  The changed
;;    files' copies in the start-up .elc cache are deleted, so no later `require' loads them.
;; 4. Checks (`neomoon-live-reload-verify'): `widgetry-gpu-function' is set when widgetry-gpu
;;    is loaded, a sample button shows a label, and the error watch saw no new error.
;;
;; While live code is on and `neomoon-live-reload-auto' is set, this runs by itself when the
;; host's live.json names a new rev, and claude-reload leaves the code directory to it.

;;; Code:

(require 'neomoon-paths)
(require 'neomoon-dir)
(require 'cl-lib)
(require 'subr-x)
(require 'filenotify)
(require 'json)
(require 'neomoon-structs)
(require 'neomoon-sched)
(defvar neomoon-elc-skip)
(defvar neomoon-elc-root)
(defvar widgetry-gpu-function)
(defvar claude-errwatch--signatures)
(declare-function widgetry-shown "widgetry-core")
(declare-function claude-reload--redraw-later "claude-reload")

(defcustom neomoon-live-reload-auto t
  "Load the changed Elisp in slices when live code moves to a new rev."
  :type 'boolean :group 'claude)

(defvar neomoon-live-reload-slice 0.012 "Seconds of forms evaluated before a yield.")
(defvar neomoon-live-reload-slow 0.05 "Seconds after which one form is noted as slow.")

(defvar neomoon-live-reload-rerun-after
  '((widgetry-core widgetry-gpu))
  "Alist of (FEATURE . LATER): when FEATURE's file is reloaded, so are the loaded
features LATER, after it.  Each of LATER sets state at load time that FEATURE's
reload loses.")

(defvar neomoon-live-reload-live-file (neomoon-service-file "host/live.json"))

(defvar neomoon-live-reload-last nil "The plist of the last run (see `neomoon-live-reload--json').")
(defvar neomoon-live-reload--rev nil "The live rev last loaded, or seen at start.")
(defvar neomoon-live-reload--watch nil)

;;; Change set and order

(defun neomoon-live-reload--feature (file) (intern (file-name-base file)))

(defun neomoon-live-reload--file-of (feature dir)
  "The source of FEATURE under DIR (or its widgetry/ or apps/), or nil."
  (seq-find #'file-regular-p
            (mapcar (lambda (sub) (expand-file-name (format "%s%s.el" sub feature) dir))
                    '("" "widgetry/" "apps/"))))

;; Names reach the reload bare ("widgetry-slider.el", from FILES) or relative to the
;; source directory ("widgetry/widgetry-slider.el", from a git diff).
(defun neomoon-live-reload--resolve (name dir)
  "The source NAME names under DIR: DIR/NAME, else NAME in a subdirectory of DIR
\(widgetry/ and the like), else DIR/NAME so a missing file is still reported."
  (let ((direct (expand-file-name name dir)))
    (if (file-regular-p direct)
        direct
      (or (car (sort (file-expand-wildcards (expand-file-name (concat "*/" name) dir)) #'string<))
          direct))))

(defun neomoon-live-reload--requires (file)
  "The features FILE requires with a quoted symbol, wherever the call stands.
A text scan, not a read: a form the reader trips on, or a require nested in
`eval-when-compile' or `when', must not hide a dependency."
  (with-temp-buffer
    (insert-file-contents file)
    (let (out)
      (while (re-search-forward "(require[ \t\n]+'\\([^ \t\n()]+\\)" nil t)
        (push (intern (match-string 1)) out))
      out)))

(defun neomoon-live-reload-order (files dir &optional loaded-p)
  "FILES (sources under DIR) extended by `neomoon-live-reload-rerun-after' with the
features LOADED-P (default `featurep') says are loaded, in load order."
  (let ((loaded-p (or loaded-p #'featurep)) (set (delete-dups (copy-sequence files))) (grew t))
    (while grew
      (setq grew nil)
      (dolist (file set)
        (dolist (later (alist-get (neomoon-live-reload--feature file) neomoon-live-reload-rerun-after))
          (when-let* (((funcall loaded-p later))
                      (f (neomoon-live-reload--file-of later dir))
                      ((not (member f set))))
            (setq set (append set (list f)) grew t)))))
    (let* ((byname (sort set :key #'file-name-nondirectory))
           (feats (mapcar #'neomoon-live-reload--feature byname))
           (before (mapcar (lambda (f)
                             (let ((me (neomoon-live-reload--feature f)))
                               (cons f (seq-filter
                                        (lambda (g) (and (memq g feats) (not (eq g me))))
                                        (append (neomoon-live-reload--requires f)
                                                (cl-loop for (a . later) in neomoon-live-reload-rerun-after
                                                         when (memq me later) collect a))))))
                           byname))
           out)
      (while before
        (let ((next (or (seq-find (lambda (e) (null (cdr e))) before) (car before))))
          (push (car next) out)
          (setq before (mapcar (lambda (e) (cons (car e) (delq (neomoon-live-reload--feature (car next)) (cdr e))))
                               (delq next before)))))
      (nreverse out))))

(defun neomoon-live-reload-wanted (paths &optional loaded-p)
  "The files of PATHS to load.
Those whose feature LOADED-P (default `featurep') says is loaded, and any other
of PATHS that a wanted file requires, directly or through another such file, so
a reloaded file finds the definitions its dependency added."
  (let* ((loaded-p (or loaded-p #'featurep))
         (paths (seq-filter #'file-regular-p paths))
         (wanted (seq-filter (lambda (f) (funcall loaded-p (neomoon-live-reload--feature f))) paths))
         (queue wanted))
    (while queue
      (dolist (feat (neomoon-live-reload--requires (pop queue)))
        (when-let* ((f (seq-find (lambda (p) (eq (neomoon-live-reload--feature p) feat)) paths))
                    ((not (member f wanted))))
          (push f wanted)
          (push f queue))))
    (seq-filter (lambda (f) (member f wanted)) paths)))

(defun neomoon-live-reload--git-dir (rev)
  "The bare clone under .bare whose REV has container/emacs, or nil."
  (seq-find (lambda (git)
              (eq 0 (call-process "git" nil nil nil "--git-dir" git "cat-file" "-e"
                                  (concat rev ":container/emacs"))))
            (file-expand-wildcards (neomoon-root-file ".bare/*.git"))))

(defun neomoon-live-reload-changed (from to)
  "The .el files of container/emacs changed from FROM to TO, as (STATUS . NAME).
STATUS is \"A\" for a new file."
  (let ((git (or (neomoon-live-reload--git-dir to) (error "No clone has %s" to))))
    (cl-loop for line in (process-lines "git" "--git-dir" git "diff" "--name-status" "--no-renames"
                                        from to "--" "container/emacs")
             for (status path) = (split-string line "\t")
             for name = (string-remove-prefix "container/emacs/" path)
             when (and (string-suffix-p ".el" name) (not (string-match-p "/test/" name)))
             collect (cons status name))))

(defun neomoon-live-reload-new-apps (added dir)
  "New apps among ADDED: (FILES . PAIRS), PAIRS of (LIBRARY MANIFEST) features."
  (let (files pairs)
    (dolist (m (mapcar (lambda (n) (neomoon-live-reload--resolve n dir))
                       (seq-filter (lambda (n) (string-match-p "\\`\\(?:apps/\\)?neomoon-app-[^/]*\\.el\\'" n)) added)))
      (with-temp-buffer (insert-file-contents m)
        (when (re-search-forward "(neomoon-app-define '\\([^ \t\n()]+\\)[ \t\n]+:feature '\\([^ \t\n()]+\\)" nil t)
          (push m files)
          (unless (memq (intern (match-string 1)) (bound-and-true-p neomoon-apps-disabled))
            (push (neomoon-live-reload--file-of (intern (match-string 2)) dir) files)
            (push (list (intern (match-string 2)) (neomoon-live-reload--feature m)) pairs)))))
    (cons (delq nil (nreverse files)) pairs)))

(defun neomoon-live-reload--skip-p (file)
  "Non-nil for the start-up files no reload may run again."
  (member (file-name-nondirectory file)
          (or (bound-and-true-p neomoon-elc-skip) '("init.el" "neomoon.el" "neomoon-dir.el" "neomoon-elc.el"))))

;;; Slices

(cl-defstruct (neomoon-live-reload--run (:constructor neomoon-live-reload--run-make))
  from to files skipped (state 'running) (start (float-time)) (total 0.0) (worst 0.0)
  (slices 0) slow errors verify)

(defun neomoon-live-reload--what (form)
  "A short name of FORM: its head and the symbol it defines."
  (let ((name (nth 1 form)))
    (format "%s %s" (car-safe form) (if (eq (car-safe name) 'quote) (cadr name) (if (symbolp name) name "")))))

(defun neomoon-live-reload--slices (buf file run next)
  "Evaluate the forms of BUF as FILE's, a slice at a time, noting times in RUN.
Kill BUF, then call NEXT with nil or the error text."
  (let* ((load-file-name file) (load-true-file-name file) (load-in-progress t)
         (start (float-time)) (deadline (+ start neomoon-live-reload-slice)) done err)
    (condition-case e
        (while (not (or done (> (float-time) deadline)))
          (let* ((pos (with-current-buffer buf (forward-comment (buffer-size)) (point)))
                 (form (condition-case nil (read buf) (end-of-file (setq done t) nil))))
            (unless done
              (let ((t0 (float-time)))
                (eval form t)
                (let ((dt (- (float-time) t0)))
                  (when (> dt neomoon-live-reload-slow)
                    (push (list file (with-current-buffer buf (line-number-at-pos pos))
                                (neomoon-live-reload--what form) dt)
                          (neomoon-live-reload--run-slow run))))))))
      (error (setq err (error-message-string e) done t)))
    (let ((dt (- (float-time) start)))
      (cl-incf (neomoon-live-reload--run-slices run))
      (cl-incf (neomoon-live-reload--run-total run) dt)
      (setf (neomoon-live-reload--run-worst run) (max dt (neomoon-live-reload--run-worst run))))
    (if done
        (progn (kill-buffer buf) (funcall next err))
      (run-at-time 0 nil #'neomoon-live-reload--slices buf file run next))))

(defun neomoon-live-reload--compile (file done)
  "Byte-compile FILE in a batch child; DONE gets the .elc or nil."
  (let* ((elc (make-temp-file "live-reload-" nil ".elc"))
         (paths (make-temp-file "live-reload-" nil ".el"
                                (format ";;; -*- lexical-binding: t -*-\n(setq load-path '%S)\n" load-path)))
         (form (format "(progn (require 'bytecomp) (setq byte-compile-dynamic-docstrings nil byte-compile-dest-file-function (lambda (_) %S)) (kill-emacs (if (byte-compile-file %S) 0 1)))"
                       elc file)))
    (condition-case nil
        (make-process
         :name "live-reload-compile" :noquery t :buffer nil
         :command (list (expand-file-name invocation-name invocation-directory)
                        "--batch" "-Q" "-l" paths "--eval" form)
         :sentinel (lambda (proc _)
                     (unless (process-live-p proc)
                       (delete-file paths)
                       (if (and (eq (process-exit-status proc) 0)
                                (> (or (file-attribute-size (file-attributes elc)) 0) 0))
                           (funcall done elc)
                         (ignore-errors (delete-file elc))
                         (funcall done nil)))))
      (error (delete-file paths) (delete-file elc) (funcall done nil)))))

(defun neomoon-live-reload--load (file run next)
  "Load FILE in slices (compiled if it compiles); NEXT gets nil or the error."
  (neomoon-live-reload--compile
   file
   (lambda (elc)
     (let ((buf (generate-new-buffer " *live-reload*" t)))
       (condition-case e
           (with-current-buffer buf
             (insert-file-contents (or elc file))
             (goto-char (point-min)))
         (error (kill-buffer buf) (setq buf nil) (funcall next (error-message-string e))))
       (when elc (delete-file elc))
       (when buf (neomoon-live-reload--slices buf file run next))))))

(defun neomoon-live-reload--uncache (file)
  "Delete FILE's .elc from the start-up cache: a later `require' takes the source."
  (when-let* ((lib (locate-library (file-name-base file)))
              ((string-suffix-p ".elc" lib))
              ((boundp 'neomoon-elc-root))
              ((file-in-directory-p lib neomoon-elc-root)))
    (ignore-errors (delete-file lib))))

;;; Checks

(defun neomoon-live-reload-verify (since)
  "The failed checks after a reload begun at SINCE (float time), or nil."
  (let (bad)
    (when (and (featurep 'widgetry-gpu) (not (bound-and-true-p widgetry-gpu-function)))
      (push "widgetry-gpu-function is nil" bad))
    (when (featurep 'widgetry-button)
      (condition-case e
          (with-temp-buffer
            (let ((label (widgetry-shown (widget-create 'widgetry-button :value " Check "))))
              (unless (string-match-p "Check" label)
                (push (format "a sample button shows %S" label) bad))))
        (error (push (format "a sample button fails: %s" (error-message-string e)) bad))))
    (when (boundp 'claude-errwatch--signatures)
      (let (new)
        (maphash (lambda (sig e)
                   (when (time-less-p since (plist-get e :last)) (push (or (plist-get e :example) sig) new)))
                 claude-errwatch--signatures)
        (when new (push (format "%d new errors, e.g. %s" (length new) (car new)) bad))))
    (nreverse bad)))

;;; Runs

(defun neomoon-live-reload--json (run)
  (let ((ms (lambda (s) (round (* 1000 s)))))
    `((state . ,(symbol-name (neomoon-live-reload--run-state run)))
      (from . ,(or (neomoon-live-reload--run-from run) :null))
      (to . ,(or (neomoon-live-reload--run-to run) :null))
      (files . ,(vconcat (mapcar #'file-name-nondirectory (neomoon-live-reload--run-files run))))
      (skipped . ,(vconcat (neomoon-live-reload--run-skipped run)))
      (total_ms . ,(funcall ms (neomoon-live-reload--run-total run)))
      (worst_slice_ms . ,(funcall ms (neomoon-live-reload--run-worst run)))
      (slices . ,(neomoon-live-reload--run-slices run))
      (slow . ,(vconcat (mapcar (lambda (s) (format "%s:%d %s %dms" (file-name-nondirectory (nth 0 s))
                                                    (nth 1 s) (nth 2 s) (funcall ms (nth 3 s))))
                                (reverse (neomoon-live-reload--run-slow run)))))
      (errors . ,(vconcat (reverse (neomoon-live-reload--run-errors run))))
      (verify . ,(let ((v (neomoon-live-reload--run-verify run)))
                   (if (eq v 'ok) "ok" (if v (vconcat v) :null)))))))

(defun neomoon-live-reload-running-p ()
  (and neomoon-live-reload-last (eq (neomoon-live-reload--run-state neomoon-live-reload-last) 'running)))

(defun neomoon-live-reload (&optional from to files done)
  "Load the Elisp changed from FROM to TO, or FILES (names relative to the source
directory), in order and in slices; then check.  Return the run; DONE, when
given, gets it at the end."
  (when (neomoon-live-reload-running-p) (error "A live reload is running"))
  (let* ((dir neomoon-cockpit-dir)
         (diff (unless files (neomoon-live-reload-changed from to)))
         (names (or files (mapcar #'cdr diff)))
         (paths (mapcar (lambda (n) (neomoon-live-reload--resolve n dir)) names))
         (usable (seq-remove #'neomoon-live-reload--skip-p paths))
         (apps (neomoon-live-reload-new-apps (mapcar #'cdr (seq-filter (lambda (c) (equal (car c) "A")) diff)) dir))
         (wanted (if files (seq-filter #'file-regular-p usable) (neomoon-live-reload-wanted usable)))
         (order (let ((neomoon-live-reload-rerun-after (append (cdr apps) neomoon-live-reload-rerun-after)))
                  (neomoon-live-reload-order (append wanted (car apps)) dir)))
         (shapes (neomoon-struct-shapes order))
         (run (neomoon-live-reload--run-make
               :from from :to to :files order
               :skipped (mapcar #'file-name-nondirectory (seq-difference paths order)))))
    (setq neomoon-live-reload-last run)
    (mapc #'neomoon-live-reload--uncache paths)
    (named-let step ((left order))
      (if left
          (neomoon-live-reload--load
           (car left) run
           (lambda (err)
             (if err
                 (push (format "%s: %s" (file-name-nondirectory (car left)) err)
                       (neomoon-live-reload--run-errors run))
               (when (fboundp 'claude-reload--redraw-later) (claude-reload--redraw-later (car left))))
             (run-at-time 0 nil (lambda () (step (cdr left))))))
        (neomoon-struct-report shapes)
        (setf (neomoon-live-reload--run-verify run)
              (or (neomoon-live-reload-verify (neomoon-live-reload--run-start run)) 'ok)
              (neomoon-live-reload--run-state run) 'done)
        (message "Live reload: %d files, worst slice %d ms, %s" (length order)
                 (round (* 1000 (neomoon-live-reload--run-worst run)))
                 (if (eq (neomoon-live-reload--run-verify run) 'ok) "checks ok" "checks FAILED"))
        (when done (funcall done run))
        (run-at-time 0 nil #'neomoon-live-reload--check-live)))
    run))

;;; Following the live checkout

(defun neomoon-live-reload--live ()
  "The host's live.json as an alist, or nil."
  (ignore-errors
    (with-temp-buffer
      (insert-file-contents neomoon-live-reload-live-file)
      (json-parse-buffer :object-type 'alist :null-object nil))))

(defun neomoon-live-reload-owns-p ()
  "Non-nil while live code is on and this module loads its changes."
  (and neomoon-live-reload-auto neomoon-live-reload--watch
       (equal (alist-get 'state (neomoon-live-reload--live)) "on")))

(defun neomoon-live-reload--check-live ()
  "Start a run when live.json names a rev other than the last loaded."
  (let* ((live (neomoon-live-reload--live)) (rev (alist-get 'rev live)))
    (when (and (equal (alist-get 'state live) "on") (stringp rev)
               (not (equal rev neomoon-live-reload--rev)) (not (neomoon-live-reload-running-p)))
      (let ((from (or neomoon-live-reload--rev (alist-get 'prev live))))
        (setq neomoon-live-reload--rev rev)
        (when (and neomoon-live-reload-auto (stringp from))
          (condition-case e (neomoon-live-reload from rev)
            (error (message "Live reload: %s" (error-message-string e)))))))))

(defun neomoon-live-reload-start ()
  "Follow live.json: load each new rev 2 s later, once the checkout has settled."
  (neomoon-live-reload-stop)
  (setq neomoon-live-reload--rev (alist-get 'rev (neomoon-live-reload--live)))
  (let ((dir (file-name-directory neomoon-live-reload-live-file)))
    (when (file-directory-p dir)
      (setq neomoon-live-reload--watch
            (file-notify-add-watch
             dir '(change)
             (lambda (event)
               (when (equal (file-name-nondirectory (or (nth 3 event) (nth 2 event) "")) "live.json")
                 (neomoon-sched-cancel 'live-reload-check)
                 (neomoon-sched-after-idle 0 #'neomoon-live-reload--check-live
                                           'live-reload-check :wait 2))))))))

(defun neomoon-live-reload-stop ()
  (when neomoon-live-reload--watch (ignore-errors (file-notify-rm-watch neomoon-live-reload--watch)))
  (setq neomoon-live-reload--watch nil))

(provide 'neomoon-live-reload)
;;; neomoon-live-reload.el ends here
