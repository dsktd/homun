;;; neomoon-warnings.el --- *Warnings* entries that go away once resolved -*- lexical-binding: t -*-

;; Each warning `display-warning' puts in *Warnings* is tagged with its error-watch id (shown
;; by `errors list') and its time.  `errors resolve' writes ids to warnings/resolved.json
;; ({sigs: {ID: {at}}}); a file watch on it removes the tagged entries of those ids that
;; appeared at or before `at'.  Text with no tag is never touched.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'filenotify)
(require 'claude-errwatch)
(require 'neomoon-api)
(require 'neomoon-paths)

(defconst neomoon-warnings-keep (* 30 86400) "Seconds a resolved id stays in the file.")
(defvar neomoon-warnings--watch nil)

(defun neomoon-warnings-file () (neomoon-service-file "warnings/resolved.json"))

(defun neomoon-warnings-id (kind source error shape)
  "The 8-hex id of the error-watch signature (KIND SOURCE ERROR SHAPE)."
  (substring (md5 (format "%S" (list kind source error shape))) 0 8))

(defun neomoon-warnings--list-ids (rows)
  "ROWS of `claude-errwatch-list', each with an `id'."
  (vconcat (mapcar (lambda (r)
                     (let ((e (alist-get 'error r)))
                       (cons `(id . ,(neomoon-warnings-id (alist-get 'kind r) (alist-get 'source r)
                                                          (and (stringp e) e) (alist-get 'shape r)))
                             r)))
                   rows)))

(defun neomoon-warnings--resolved ()
  "The file's table, an alist of (ID-SYMBOL . ((at . N)))."
  (let ((file (neomoon-warnings-file)))
    (when (file-exists-p file)
      (alist-get 'sigs (ignore-errors (with-temp-buffer (insert-file-contents file)
                                                        (json-parse-buffer :object-type 'alist)))))))

(defun neomoon-warnings--tag (orig type message &optional level &rest args)
  "Run ORIG, `display-warning', and tag what it added with the entry's id."
  (let* ((buf (get-buffer "*Warnings*")) (start (if buf (with-current-buffer buf (point-max)) 1)))
    (prog1 (apply orig type message level args)
      (when-let* ((buf (get-buffer "*Warnings*"))
                  ((memq (or level :warning) '(:warning :error)))
                  (name (format "%s" (if (consp type) (car type) type)))
                  ((not (member name '("bytecomp" "comp" "native-compiler")))))
        (with-current-buffer buf
          (when (< start (point-max))
            (let ((inhibit-read-only t))
              (put-text-property start (point-max) 'neomoon-warning
                                 (cons (neomoon-warnings-id (if (eq level :error) "error-warning" "warning") name nil
                                                            (claude-errwatch--shape (format "%s" message)))
                                       (float-time))))))))))

(defun neomoon-warnings-clear ()
  "Remove the entries of *Warnings* whose id is resolved."
  (when-let* ((buf (get-buffer "*Warnings*")) (table (neomoon-warnings--resolved)))
    (with-current-buffer buf
      (let ((inhibit-read-only t) (pos (point-min)) spans)
        (while (< pos (point-max))
          (let* ((tag (get-text-property pos 'neomoon-warning))
                 (next (next-single-property-change pos 'neomoon-warning nil (point-max)))
                 (at (and tag (alist-get 'at (alist-get (intern (car tag)) table)))))
            (when (and (numberp at) (<= (cdr tag) at)) (push (cons pos next) spans))
            (setq pos next)))
        (pcase-dolist (`(,from . ,to) spans) (delete-region from to))
        (when (and spans (string-blank-p (buffer-string)))
          (dolist (win (get-buffer-window-list buf nil t)) (quit-window nil win)))))))

(defun neomoon-warnings-resolve (ids &optional now)
  "Write IDS as resolved at NOW (seconds) and drop old ones."
  (let* ((now (floor (or now (float-time)))) (file (neomoon-warnings-file))
         (table (cl-remove-if (lambda (e) (or (member (symbol-name (car e)) ids)
                                              (< (or (alist-get 'at (cdr e)) 0) (- now neomoon-warnings-keep))))
                              (neomoon-warnings--resolved))))
    (dolist (id ids) (push (cons (intern id) `((at . ,now))) table))
    (make-directory (file-name-directory file) t)
    (with-temp-file (concat file ".tmp") (insert (json-serialize `((sigs . ,table)))))
    (rename-file (concat file ".tmp") file t)))

(defun neomoon-warnings-start ()
  "Tag the warnings and watch the file; idempotent."
  (advice-add 'display-warning :around #'neomoon-warnings--tag)
  (advice-add 'claude-errwatch-list :filter-return #'neomoon-warnings--list-ids)
  (let ((dir (file-name-directory (neomoon-warnings-file))))
    (make-directory dir t)
    (unless neomoon-warnings--watch
      (setq neomoon-warnings--watch
            (file-notify-add-watch
             dir '(change)
             (lambda (event)
               (when (equal (file-name-nondirectory (nth 2 event)) "resolved.json")
                 (neomoon-warnings-clear))))))))

(neomoon-api-define "errors resolve" "Mark error-watch ids (the `id' of `errors list', space or comma separated) resolved: their *Warnings* entries leave the desktop's buffer."
    ((sig string :required t))
  (let ((ids (split-string sig "[ ,]+" t)))
    (unless (and ids (cl-every (lambda (s) (string-match-p "\\`[0-9a-f]\\{8\\}\\'" s)) ids))
      (neomoon-api--fail 'invalid "sig: 8-hex ids, as `errors list' gives them"))
    (neomoon-warnings-resolve ids)
    (json-serialize `((resolved . ,(vconcat ids))))))

(neomoon-warnings-start)

(provide 'neomoon-warnings)
;;; neomoon-warnings.el ends here
