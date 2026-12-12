;;; nm-mermaid.el --- A mermaid fence in a reply is drawn as a diagram -*- lexical-binding: t -*-

;; A ```mermaid block is rendered by `mmdr' (the pure Rust renderer in the
;; editor's image, no browser) to an SVG under the root's
;; .homun/cache/diagrams/, named by the hash of the source and the
;; command.  Drawing never waits: the first draw starts the job, through
;; `nm-proc-run' and `nm-defer', and shows the block as plain code; when
;; the file exists the next draw shows it as an inline image (`nm-inline',
;; so `nm-inline-image-open' opens it).  A source the renderer refuses
;; stays code with the reason on one dim line, and is not tried again.  At
;; most `nm-mermaid-jobs' run at once; a block over `nm-mermaid-max' chars
;; is left as code.
;;
;; The app wraps `nm-md-fence-function' (put on again at `nm-reload-hook')
;; and adds the state of its diagrams to `nm-inline-state', so a finished
;; job redraws the reply that holds it (P9).

;;; Code:

(require 'subr-x)
(require 'nm-md)
(require 'nm-paths)
(require 'nm-proc)
(require 'nm-sched)
(require 'nm-theme)
(require 'nm-view)
(require 'nm-inline)
(require 'nm-apps)

(defcustom nm-mermaid-command '("mmdr" "-t" "dark")
  "The renderer's program and options; -i, -o and -e are added."
  :type '(repeat string) :group 'nm)
(defcustom nm-mermaid-jobs 2 "Renders that may run at once."
  :type 'natnum :group 'nm)
(defcustom nm-mermaid-max 20000 "Longer sources are left as code."
  :type 'natnum :group 'nm)

(defcustom nm-mermaid-keep-days 30 "Cached diagrams older than this many days are deleted."
  :type 'natnum :group 'nm)
(defcustom nm-mermaid-keep 200 "At most this many cached diagrams are kept, the newest."
  :type 'natnum :group 'nm)

(defvar nm-mermaid--pruned nil "Non-nil once the cache was pruned this session.")
(defvar nm-mermaid--state (make-hash-table :test #'equal)
  "The state of a diagram by hash: `run', or the reason it failed.")
(defvar nm-mermaid--running 0 "Renders in progress.")

(defun nm-mermaid--hash (code)
  "The hash that names the diagram of CODE."
  (substring (secure-hash 'sha1 (concat (string-join nm-mermaid-command " ") "\n" code)) 0 16))

(defun nm-mermaid--file (hash &optional ext)
  "The cache file of diagram HASH, with extension EXT (default svg)."
  (nm-root-file (format ".homun/cache/diagrams/%s.%s" hash (or ext "svg"))))

(defun nm-mermaid--redraw ()
  "Mark every open view dirty and draw it when idle."
  (dolist (buf nm-view--live)
    (when (buffer-live-p buf) (with-current-buffer buf (setq nm-view--dirty t))))
  (nm-idle #'nm-view-flush 'nm-mermaid))

(defun nm-mermaid--prune ()
  "Delete cached files past `nm-mermaid-keep-days' or `nm-mermaid-keep'."
  (let* ((dir (file-name-directory (nm-mermaid--file "x")))
         (now (float-time))
         (files (sort (mapcar (lambda (f)
                                (cons f (float-time (file-attribute-modification-time
                                                     (file-attributes f)))))
                              (directory-files dir t "\\.\\(svg\\|mmd\\|tmp\\)\\'"))
                      (lambda (a b) (> (cdr a) (cdr b)))))
         (n 0))
    (dolist (f files)
      (when (or (> (- now (cdr f)) (* 86400 nm-mermaid-keep-days))
                (> (setq n (1+ n)) nm-mermaid-keep))
        (ignore-errors (delete-file (car f)))))))

(defun nm-mermaid--done(hash code output)
  "Record the end of the job HASH: CODE is its exit status, OUTPUT its text."
  (cl-decf nm-mermaid--running)
  (let ((out (nm-mermaid--file hash)))
    (if (and (eq code 0) (file-regular-p (concat out ".tmp")))
        (progn (rename-file (concat out ".tmp") out t) (remhash hash nm-mermaid--state))
      (ignore-errors (delete-file (concat out ".tmp")))
      (puthash hash (let ((l (car (split-string (string-trim output) "\n" t))))
                      (cond (l (truncate-string-to-width l 100))
                            ((symbolp code) (format "%s" code))
                            (t (format "exit %s" code))))
               nm-mermaid--state)))
  (ignore-errors (delete-file (nm-mermaid--file hash "mmd")))
  (nm-mermaid--redraw))

(defun nm-mermaid--start (hash code)
  "Render CODE as diagram HASH in the background, unless it is busy."
  (when (< nm-mermaid--running nm-mermaid-jobs)
    (condition-case nil
        (let ((out (nm-mermaid--file hash)) (src (nm-mermaid--file hash "mmd")))
          (make-directory (file-name-directory out) t)
          (unless nm-mermaid--pruned
            (setq nm-mermaid--pruned t)
            (ignore-errors (nm-mermaid--prune)))
          (write-region code nil src nil 'silent)
          (puthash hash 'run nm-mermaid--state)
          (cl-incf nm-mermaid--running)
          (nm-proc-run (append nm-mermaid-command
                               (list "-e" "svg" "-i" src "-o" (concat out ".tmp")))
                       (lambda (status output) (nm-mermaid--done hash status output))
                       10))
      (error (puthash hash "cannot write the cache" nm-mermaid--state)))))

(defun nm-mermaid--draw (code)
  "The diagram of CODE as a string, or nil to leave it as code."
  (let* ((hash (nm-mermaid--hash code)) (state (gethash hash nm-mermaid--state))
         (file (nm-mermaid--file hash)))
    (cond ((> (length code) nm-mermaid-max) nil)
          ((and (null state) (file-regular-p file))
           (nm-inline-image "mermaid" file))
          ((stringp state)
           (concat (propertize code 'face 'nm-code) "\n"
                   (propertize (format "⚠ diagram not drawn: %s" state) 'face 'nm-time)))
          ((null state)
           (nm-defer (lambda () (nm-mermaid--start hash code)) 0.5 (list 'nm-mermaid hash))
           nil))))

(defun nm-mermaid--fence (draw lang body)
  "The mermaid fence BODY as a diagram, else what DRAW gives LANG and BODY."
  (or (and (equal lang "mermaid") (nm-mermaid--draw body))
      (and draw (funcall draw lang body))))

(defun nm-mermaid--state-of (_role block)
  "The states of the mermaid sources in the text of BLOCK, as a list."
  (let ((text (or (alist-get 'text block) "")) (pos 0) states)
    (while (string-match "^[ \t]*```mermaid[ \t]*\n\\(\\(?:.*\n\\)*?\\)[ \t]*```" text pos)
      (setq pos (match-end 0))
      (let ((hash (nm-mermaid--hash (string-remove-suffix "\n" (match-string 1 text)))))
        (push (list hash (gethash hash nm-mermaid--state)
                    (file-regular-p (nm-mermaid--file hash)))
              states)))
    states))

(defun nm-mermaid--state-advice (orig role block)
  "ORIG's state of BLOCK in ROLE's transcript, plus that of its diagrams."
  (let ((base (funcall orig role block)) (mine (nm-mermaid--state-of role block)))
    (if mine (cons mine base) base)))

(defun nm-mermaid--hook (&rest _)
  "Put the drawing around the fence function and the state, once."
  (remove-function nm-md-fence-function #'nm-mermaid--fence)
  (add-function :around nm-md-fence-function #'nm-mermaid--fence '((depth . -50)))
  (advice-add 'nm-inline-state :around #'nm-mermaid--state-advice))

(nm-mermaid--hook)

(nm-app nm-mermaid :points ((nm-reload-hook . nm-mermaid--hook)))

(provide 'nm-mermaid)
;;; nm-mermaid.el ends here
