;;; nm-code-format.el --- Long elisp and JSON in a fence, formatted to fit -*- lexical-binding: t -*-

;; A fenced block is shown formatted when that helps and changes nothing
;; of what it says: elisp with a line wider than the window is read and
;; printed again, broken and indented by Emacs's own Lisp indentation, so
;; it reads back to the same forms; elisp with a `;' comment is only
;; indented again, since `read' would drop the comments; JSON that is too
;; wide is pretty printed.  Any other language, anything that does not
;; read (a block still streaming in) and anything very long stays as
;; written.  The code is read as data and never evaluated.
;;
;; The app wraps `nm-md-fence-function': what is inside it (the host
;; terminal's button, the plain drawing) gets the formatted text, and Copy
;; and Eval, outside it, keep the text as written.  Results are kept by
;; the block's hash and the width, in a table that is emptied when it
;; grows past `nm-code-format-cache-max', so a streamed block cannot fill
;; it.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'seq)
(require 'nm-md)
(require 'nm-theme)
(require 'nm-inline)
(require 'nm-apps)

(defconst nm-code-format-max 20000 "Longer blocks are left as written.")
(defconst nm-code-format-cache-max 300 "Results kept before the table is emptied.")

(defvar nm-code-format--cache (make-hash-table :test #'equal)
  "The formatted text of a block, or nil, by (WIDTH LANGUAGE HASH).")
(defvar nm-code-format--buffer nil "The hidden Emacs Lisp buffer the formatter works in.")

(defun nm-code-format-width ()
  "The columns a code line may use where the current buffer is shown."
  (let ((window (get-buffer-window (current-buffer) t)))
    (max 30 (if window (- (window-max-chars-per-line window) 2) 78))))

(defun nm-code-format--wide-p (code width)
  "Non-nil when a line of CODE is wider than WIDTH."
  (seq-some (lambda (l) (> (string-width l) width)) (split-string code "\n")))

(defun nm-code-format--keep (head)
  "How many arguments of a form headed by HEAD stay on its first line."
  (cond ((not (symbolp head)) 0)
        ((eq (get head 'lisp-indent-function) 'defun) 2)
        (t 1)))

(defun nm-code-format--insert (form width)
  "Insert FORM at point, breaking the lines that would pass WIDTH."
  (let ((one (prin1-to-string form)))
    (if (or (not (consp form)) (not (proper-list-p form))
            (and (<= (+ (current-column) (string-width one)) width) (not (string-search "\n" one))))
        (insert one)
      (let ((keep (nm-code-format--keep (car form))) (n 0))
        (insert "(")
        (nm-code-format--insert (car form) width)
        (dolist (arg (cdr form))
          (if (<= (cl-incf n) keep) (insert " ")
            (insert "\n")
            (lisp-indent-line))
          (nm-code-format--insert arg width))
        (insert ")")))))

(defun nm-code-format--work ()
  "The hidden formatting buffer, emptied and in Emacs Lisp mode."
  (unless (buffer-live-p nm-code-format--buffer)
    (setq nm-code-format--buffer (generate-new-buffer " *nm-code-format*"))
    (with-current-buffer nm-code-format--buffer (delay-mode-hooks (emacs-lisp-mode))))
  (with-current-buffer nm-code-format--buffer (erase-buffer))
  nm-code-format--buffer)

(defvar read-eval)

(defun nm-code-format--elisp (code width)
  "CODE, elisp, read and printed again within WIDTH; nil when unreadable."
  (let ((forms (condition-case nil
                   (with-temp-buffer
                     (insert code)
                     (goto-char (point-min))
                     (let (read-eval forms)
                       (while (progn (skip-chars-forward " \t\n") (not (eobp)))
                         (push (read (current-buffer)) forms))
                       (nreverse forms)))
                 (error nil))))
    (when forms
      (with-current-buffer (nm-code-format--work)
        (let ((print-circle t) (print-length nil) (print-level nil) (print-escape-newlines nil)
              (print-quoted t) (first t) wide)
          (dolist (form forms)
            (unless first (insert (if wide "\n\n" "\n")))
            (let ((from (point)))
              (nm-code-format--insert form width)
              (setq wide (> (count-lines from (point)) 1) first nil))))
        (buffer-string)))))

(defun nm-code-format--indent (code)
  "CODE, elisp with comments, indented by Emacs Lisp mode."
  (with-current-buffer (nm-code-format--work)
    (insert code)
    (condition-case nil (indent-region (point-min) (point-max)) (error nil))
    (buffer-string)))

(defun nm-code-format--json (code)
  "CODE, JSON, pretty printed; nil when it does not parse."
  (condition-case nil
      (with-temp-buffer
        (insert code)
        (json-pretty-print-buffer)
        (and (> (buffer-size) 0) (string-trim-right (buffer-string))))
    (error nil)))

(defun nm-code-format (language code &optional width)
  "CODE of a fence in LANGUAGE formatted for WIDTH, or nil to keep it.
WIDTH defaults to that of the window showing the current buffer."
  (let* ((lang (downcase language)) (width (or width (nm-code-format-width)))
         (elisp (member lang '("elisp" "emacs-lisp"))))
    (when (and (or elisp (equal lang "json")) (<= (length code) nm-code-format-max))
      (let* ((key (list width lang (secure-hash 'sha1 code)))
             (hit (gethash key nm-code-format--cache 'none)))
        (if (not (eq hit 'none)) hit
          (when (>= (hash-table-count nm-code-format--cache) nm-code-format-cache-max)
            (clrhash nm-code-format--cache))
          (puthash key
                   (let ((out (condition-case nil
                                  (cond ((and elisp (string-search ";" code)) (nm-code-format--indent code))
                                        ((not (nm-code-format--wide-p code width)) nil)
                                        (elisp (nm-code-format--elisp code width))
                                        (t (nm-code-format--json code)))
                                (error nil))))
                     (and out (not (equal out code)) out))
                   nm-code-format--cache))))))

(defun nm-code-format--fence (draw lang body)
  "The fence LANG as DRAW gives it for the formatted BODY, else that as code."
  (let ((new (nm-code-format lang body)))
    (or (and draw (funcall draw lang (or new body)))
        (and new (propertize new 'face 'nm-code)))))

(defun nm-code-format--hook (&rest _)
  "Put the formatter around the fence function, once, inside the buttons."
  (remove-function nm-md-fence-function #'nm-code-format--fence)
  (add-function :around nm-md-fence-function #'nm-code-format--fence '((depth . -80))))

(nm-code-format--hook)

(nm-app nm-code-format :points ((nm-reload-hook . nm-code-format--hook)))

(provide 'nm-code-format)
;;; nm-code-format.el ends here
