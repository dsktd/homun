;;; neomoon-elc.el --- Compiled copies of Neomoon's Elisp, made at daemon start -*- lexical-binding: t -*-

;; The checkout is mounted read-only, so compiled files go to
;; ~/claude/.services/emacs/elc/<key>/, where <key> is a hash of the sources.  The directory is
;; made once per source state, by a child Emacs in batch mode, and `neomoon-elc-ensure' returns it
;; for the front of `load-path'.  A file that fails to compile gets no .elc there and so loads
;; from its source, further down `load-path'.  `load file' and live development keep loading
;; the sources.  Native code is not made: Emacs finds no .eln for a loaded .elc (tried), and the .eln of
;; the sources is only used when the .el loads.

;;; Code:

(require 'homun-obsolete)
(require 'neomoon-paths)

(require 'neomoon-dir)
(require 'bytecomp)

(defvar neomoon-elc-root (neomoon-service-file "emacs/elc/")
  "Where the compiled directories are kept, one per source state.")

(defconst neomoon-elc-skip '("init.el" "cockpit.el" "neomoon.el" "neomoon-dir.el" "neomoon-elc.el" "homun-dir.el" "homun-elc.el")
  "The files that are never compiled: the ones on the load path before the compiled
directory exists.  A live preview (claude-preview.el) refuses them too.")

(defun neomoon-elc--sources ()
  "The .el files of Neomoon that are compiled, as paths relative to the source
directory."
  (let ((default-directory neomoon-cockpit-dir))
    (seq-remove (lambda (f) (member f neomoon-elc-skip))
                (append (directory-files "." nil "\\`[^.].*\\.el\\'")
                        (mapcar (lambda (f) (concat "widgetry/" f))
                                (directory-files "widgetry" nil "\\`widgetry.*\\.el\\'"))
                        (and (file-directory-p "apps")
                             (mapcar (lambda (f) (concat "apps/" f))
                                     (directory-files "apps" nil "\\`[^.].*\\.el\\'")))))))

(defun neomoon-elc--key (files)
  "A hash of the names and contents of FILES, in the source directory."
  (let ((default-directory neomoon-cockpit-dir))
    (with-temp-buffer
      (set-buffer-multibyte nil)
      ;; The Emacs too: a .elc of another build (Neomacs rebuilt, GNU Emacs updated) must not load
      (insert "layout 3\0" emacs-version "\0" system-configuration "\0"
              (format "%s" (and (boundp 'emacs-build-time) emacs-build-time)) "\0"
              (format "%s" (and (boundp 'emacs-repository-version) emacs-repository-version)) "\0")
      (dolist (f files)
        (insert f "\0")
        (insert-file-contents-literally f))
      (secure-hash 'sha1 (current-buffer)))))

(defun neomoon-elc-batch (dest files load-path-list)
  "In a batch Emacs: byte-compile FILES of the source directory into DEST.
A failed file leaves no .elc and gets one line on stderr."
  (let ((load-path load-path-list)
        (default-directory neomoon-cockpit-dir)
        (byte-compile-dest-file-function
         (lambda (f) (expand-file-name (concat (file-relative-name f neomoon-cockpit-dir) "c") dest))))
    (dolist (f files)
      (make-directory (file-name-directory (expand-file-name f dest)) t)
      (unless (eq t (byte-compile-file f))
        (ignore-errors (delete-file (expand-file-name (concat f "c") dest)))
        (message "neomoon-elc: %s did not compile, it loads from source" f))
      ;; Emacs with native compilation looks for the source next to a .elc it finds by
      ;; searching `load-path' (it hashes it for the .eln name), and signals file-missing
      ;; for FOO.el.gz when there is none: link the source beside the .elc
      (when (file-exists-p (expand-file-name (concat f "c") dest))
        (make-symbolic-link (expand-file-name f neomoon-cockpit-dir) (expand-file-name f dest) t)))))

(defvar neomoon-elc-jobs 8
  "How many child Emacs processes compile at once.")

(defun neomoon-elc--chunks (files n)
  "FILES dealt round robin into at most N lists."
  (let ((chunks (make-vector (max 1 (min n (length files))) nil)) (i 0))
    (dolist (f files)
      (push f (aref chunks (mod i (length chunks))))
      (setq i (1+ i)))
    (seq-remove #'null (append chunks nil))))

(defun neomoon-elc--build (dest files)
  "Compile FILES into the new directory DEST with parallel child Emacs processes.
Non-nil when all of them succeeded."
  (let* ((exe (expand-file-name invocation-name invocation-directory))
         (path (append (cons (directory-file-name neomoon-cockpit-dir)
                             (mapcar (lambda (sub) (expand-file-name sub neomoon-cockpit-dir))
                                     '("widgetry" "apps")))
                       load-path))
         (log (get-buffer-create " *neomoon-elc*"))
         procs)
    (make-directory dest t)
    (with-current-buffer log (erase-buffer))
    (dolist (chunk (neomoon-elc--chunks files neomoon-elc-jobs))
      (push (make-process
             :name "neomoon-elc" :buffer log :noquery t :connection-type 'pipe
             :command (list exe "--batch" "--eval" (format "(setq load-path '%S)" path)
                            "--load" (expand-file-name "neomoon-elc.el" neomoon-cockpit-dir)
                            "--eval" (format "(neomoon-elc-batch %S '%S load-path)" dest chunk)))
            procs))
    (while (seq-some #'process-live-p procs)
      (accept-process-output nil 0.05))
    (and (seq-every-p (lambda (p) (zerop (process-exit-status p))) procs)
         (progn (with-current-buffer log
                  (dolist (l (split-string (buffer-string) "\n" t))
                    (when (string-prefix-p "neomoon-elc:" l) (message "%s" l)))) t))))

(defun neomoon-elc-enable ()
  "Put the compiled directory ahead of the sources on `load-path', if a test
require works.
A failure (or no directory) leaves `load-path' as it was and everything loads
from source."
  (when-let* ((elc (neomoon-elc-ensure)))
    (let ((saved load-path))
      (condition-case err
          (progn (add-to-list 'load-path (expand-file-name "apps" elc))
                 (add-to-list 'load-path (expand-file-name "widgetry" elc))
                 (add-to-list 'load-path (directory-file-name elc))
                 (require 'claude-gc)
                 (require 'widgetry))
        (error (setq load-path saved)
               (message "neomoon-elc: compiled copy unusable, loading sources (%s)"
                        (error-message-string err)))))))

(defun neomoon-elc-ensure ()
  "The directory of compiled sources, made first when missing; nil when it cannot
be made."
  (condition-case err
      (let* ((files (neomoon-elc--sources))
             (dir (expand-file-name (neomoon-elc--key files) neomoon-elc-root))
             (done (expand-file-name "done" dir)))
        (unless (file-exists-p done)
          (let ((tmp (concat (directory-file-name dir) ".tmp")))
            (delete-directory tmp t)
            (unless (neomoon-elc--build tmp files)
              (error "the child Emacs failed"))
            (delete-directory dir t)
            (rename-file tmp dir)
            (write-region "" nil done)
            (dolist (old (directory-files neomoon-elc-root t "\\`[^.]"))
              (unless (equal (file-name-as-directory old) (file-name-as-directory dir))
                (delete-directory old t)))))
        dir)
    (error (message "neomoon-elc: no compiled copy, loading sources (%s)" (error-message-string err))
           nil)))

(provide 'neomoon-elc)
;;; neomoon-elc.el ends here
