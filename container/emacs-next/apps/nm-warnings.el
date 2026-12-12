;;; nm-warnings.el --- *Warnings* entries that go away once resolved -*- lexical-binding: t -*-

;; Every warning `display-warning' puts in *Warnings* is tagged with the
;; signature `nm-heal' gives it (the `sig' of the device's telemetry and of
;; `errors list') and the time it appeared.  The document "resolved",
;; `{sigs: {<sig>: {at}}}', names the signatures that are handled; when one
;; arrives, the entries with that signature that appeared before `at' leave
;; the buffer.  A warning with no signature (the compiler's) is never
;; touched, and one that comes back after `at' stays: the fix is not loaded.
;;
;; The desktop writes the document (`errors resolve', for the manager to call
;; once a warning is handled) to `warnings/resolved.json' under the services;
;; the desktop reads that file and `session docs' relays it to a remote
;; client, which clears its own *Warnings* the same way.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'nm-api)
(require 'nm-apps)
(require 'nm-heal)
(require 'nm-paths)
(require 'nm-source)
(require 'nm-state)
(require 'nm-transport)

(defconst nm-warnings-keep (* 30 86400) "Seconds a resolved signature stays in the document.")
(defvar nm-warnings--sub nil "The subscription to the document \"resolved\".")

(defun nm-warnings-file ()
  "The file the docs service serves as the document \"resolved\"."
  (nm-service-file "warnings/resolved.json"))

(defun nm-warnings--tag (orig type message &rest args)
  "Run ORIG, `display-warning', and tag what it inserted with the signature."
  (let* ((buf (get-buffer "*Warnings*"))
         (start (if buf (with-current-buffer buf (point-max)) 1)))
    (prog1 (apply orig type message args)
      (when-let* ((buf (get-buffer "*Warnings*"))
                  ((not (memq (if (consp type) (car type) type) '(bytecomp comp)))))
        (with-current-buffer buf
          (when (< start (point-max))
            (let ((inhibit-read-only t))
              (put-text-property start (point-max) 'nm-warning
                                 (cons (nm-heal-signature 'warning type (format "%s" message))
                                       (float-time))))))))))

(defun nm-warnings--resolved-p (tag)
  "Non-nil when TAG, (SIG . TIME), names a signature resolved after TIME."
  (let ((at (alist-get 'at (alist-get (intern (car tag)) (nm-get "resolved" 'sigs)))))
    (and (numberp at) (<= (cdr tag) at))))

(defun nm-warnings-clear ()
  "Remove the entries of *Warnings* whose signature is resolved."
  (when-let* ((buf (get-buffer "*Warnings*")))
    (with-current-buffer buf
      (let ((inhibit-read-only t) (pos (point-min)) spans)
        (while (< pos (point-max))
          (let ((tag (get-text-property pos 'nm-warning))
                (next (next-single-property-change pos 'nm-warning nil (point-max))))
            (when (and tag (nm-warnings--resolved-p tag)) (push (cons pos next) spans))
            (setq pos next)))
        (pcase-dolist (`(,from . ,to) spans) (delete-region from to))
        (when (and spans (string-blank-p (buffer-string)))
          (dolist (win (get-buffer-window-list buf nil t)) (quit-window nil win)))))))

(defun nm-warnings--start ()
  "Tag the warnings and follow the document."
  (when nm-warnings--sub (nm-unsubscribe nm-warnings--sub))
  (advice-add 'display-warning :around #'nm-warnings--tag)
  (setq nm-warnings--sub (nm-subscribe '("resolved") (lambda (_) (nm-warnings-clear)))))

(defun nm-warnings-resolve (sigs &optional now)
  "Write SIGS, a list of signatures, as resolved at NOW, and drop the old ones."
  (let* ((file (nm-warnings-file)) (now (floor (or now (float-time))))
         (old (alist-get 'sigs (and (file-exists-p file) (ignore-errors (nm-source--json file)))))
         (table (cl-remove-if (lambda (e) (or (member (symbol-name (car e)) sigs)
                                              (< (or (alist-get 'at (cdr e)) 0) (- now nm-warnings-keep))))
                              old)))
    (dolist (sig sigs) (push (cons (intern sig) `((at . ,now))) table))
    (make-directory (file-name-directory file) t)
    (let ((tmp (concat file ".tmp")))
      (with-temp-file tmp (insert (json-serialize `((sigs . ,table)))))
      (rename-file tmp file t))))

(nm-api-define "errors resolve" "Mark signatures (ids of `errors list' or of a device's log, space or comma separated) resolved: their *Warnings* entries leave the desktop's and every remote client's buffer."
    ((sig string :required t))
  (unless (nm-can 'files) (nm-api-fail 'refused "only the desktop writes the resolved signatures"))
  (let ((sigs (split-string sig "[ ,]+" t)))
    (unless (and sigs (cl-every (lambda (s) (string-match-p "\\`[0-9a-f]\\{8\\}\\'" s)) sigs))
      (nm-api-fail 'invalid "sig: 8-hex signatures, as `errors list' gives them"))
    (nm-warnings-resolve sigs)
    (json-serialize `((resolved . ,(vconcat sigs))))))

(nm-source-define "resolved" #'nm-warnings-file #'nm-source--json)

(nm-app nm-warnings :points ((nm-start-hook . nm-warnings--start)))

(provide 'nm-warnings)
;;; nm-warnings.el ends here
