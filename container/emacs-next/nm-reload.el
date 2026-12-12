;;; nm-reload.el --- One live reload: changed files in dependency order -*- lexical-binding: t -*-

;; `nm-reload' loads the files of this tree that changed since the last
;; load (or the files it is given), each after the files it requires, then
;; marks every view dirty and draws the ones on screen (P2, P3).  A file
;; that fails to load is reported and recorded, and the others still load.
;; The outcome is the document "ui/reload" (state, files, errors, ms), which
;; the API entry `live result' returns.  Byte-compiler warnings are the
;; gate's business, not the reload's.

;;; Code:

(require 'cl-lib)
(require 'nm-paths)
(require 'nm-state)
(require 'nm-source)
(require 'nm-view)
(require 'nm-api)

(defvar nm-reload--stamps (make-hash-table :test #'equal)
  "The modification time of each file of the tree when it was last loaded.")
(defvar nm-reload-hook nil "Functions called with the files loaded after a reload.")

(defun nm-reload-files ()
  "Every .el file of the tree, apps included, as absolute names.
A device has the tree as one flat directory, with no apps beside it."
  (let ((apps (expand-file-name "apps" nm-dir)))
    (append (directory-files nm-dir t "\\`nm-[^.]*\\.el\\'")
            (and (file-directory-p apps) (directory-files apps t "\\`nm-[^.]*\\.el\\'")))))

(defun nm-reload--mtime (file)
  "The modification time of FILE."
  (file-attribute-modification-time (file-attributes file)))

(defun nm-reload-snapshot ()
  "Take every file of the tree as loaded now."
  (dolist (f (nm-reload-files)) (puthash f (nm-reload--mtime f) nm-reload--stamps)))

(defun nm-reload-changed ()
  "The files whose modification time differs from the one last loaded."
  (seq-filter (lambda (f) (let ((was (gethash f nm-reload--stamps)))
                            (or (null was) (time-less-p was (nm-reload--mtime f)))))
              (nm-reload-files)))

(defun nm-reload--requires (file)
  "The features of this tree that FILE requires, as symbols."
  (let (found)
    (dolist (form (nm-source-forms file))
      (when (and (eq (car-safe form) 'require) (eq (car-safe (cadr form)) 'quote))
        (let ((name (symbol-name (cadr (cadr form)))))
          (when (string-prefix-p "nm-" name) (push (intern name) found)))))
    found))

(defun nm-reload-order (files)
  "FILES sorted so that a file comes after the files of FILES it requires."
  (let ((by (mapcar (lambda (f) (cons (intern (file-name-base f)) f)) files))
        done order)
    (cl-labels ((visit (cell trail)
                  (unless (or (memq (car cell) done) (memq (car cell) trail))
                    (dolist (dep (nm-reload--requires (cdr cell)))
                      (let ((d (assq dep by))) (when d (visit d (cons (car cell) trail)))))
                    (push (car cell) done)
                    (push (cdr cell) order))))
      (dolist (cell (sort (copy-sequence by) (lambda (a b) (string< (cdr a) (cdr b)))))
        (visit cell nil)))
    (nreverse order)))

(defun nm-reload--redraw ()
  "Point every view buffer at its current definition, mark it dirty, draw."
  (dolist (buf (copy-sequence nm-view--live))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (let ((def (and nm-view--def (gethash (nm-view--def-name nm-view--def)
                                              nm-view--defs))))
          (when def (setq nm-view--def def))
          (setq nm-view--dirty t)))))
  (nm-view-flush))

(defun nm-reload (&optional files)
  "Load FILES, else the files that changed, in dependency order.
Mark every view dirty and draw those on screen.  The result is the
document ui/reload, and is returned."
  (let* ((todo (nm-reload-order (or files (nm-reload-changed))))
         (start (float-time)) loaded errors)
    (nm-ui-set "reload" `((state . "running") (files . ,todo)))
    (dolist (f todo)
      (condition-case err
          (progn (load f nil t t) (push (file-name-nondirectory f) loaded)
                 (puthash f (nm-reload--mtime f) nm-reload--stamps))
        (error (push (cons (file-name-nondirectory f) (error-message-string err))
                     errors)
               (display-warning 'nm-reload (format "%s: %s" f (error-message-string err))
                                :error))))
    (nm-reload--redraw)
    (run-hook-with-args 'nm-reload-hook todo)
    (let ((result `((state . "done") (files . ,(nreverse loaded))
                    (errors . ,(nreverse errors))
                    (ms . ,(round (* 1000 (- (float-time) start)))))))
      (nm-ui-set "reload" result)
      result)))

(defun nm-live-reload ()
  "Load the files of the tree that changed and redraw the views."
  (interactive)
  (let ((r (nm-reload)))
    (message "nm: reloaded %d file(s), %d error(s)" (length (alist-get 'files r))
             (length (alist-get 'errors r)))))

(nm-api-define "live reload" "Load the files of the tree that changed, or FILES (space separated)."
    ((files string))
  (nm-reload (and files (mapcar (lambda (f) (expand-file-name f nm-dir)) (split-string files)))))

(nm-api-define "live result" "The last live reload: state, files loaded, errors, milliseconds."
    ()
  (nm-get "ui/reload"))

(provide 'nm-reload)
;;; nm-reload.el ends here
