;;; claude-transcript-format.el --- Format long code in closed fences -*- lexical-binding: t -*-

;; The point `md-fence-code' (LANGUAGE CODE) gives a closed fenced block its
;; displayed text.  Elisp that has a line wider than the window is read and
;; printed again, broken and indented by Emacs's own Lisp indentation, so it
;; reads back to the same forms; a block with a `;' comment is only
;; re-indented, since `read' would drop the comments.  JSON that is too wide is
;; pretty printed.  Anything else, and anything unreadable, stays as written.
;; Results are cached by the hash of the block and the width.

;;; Code:

(require 'claude-transcript)
(require 'json)
(require 'seq)
(require 'cl-lib)

(defvar claude-transcript-format--cache (make-hash-table :test #'equal)
  "Formatted text of a block, keyed by (WIDTH LANGUAGE . HASH).")

(defvar claude-transcript-format--buffer nil
  "Hidden Emacs Lisp buffer the formatter works in.")

(defun claude-transcript-format--width ()
  "Columns a code line may use in the windows showing the transcript."
  (max 30 (claude-transcript--table-width)))

(defun claude-transcript-format--wide-p (code width)
  "Non-nil when a line of CODE is wider than WIDTH."
  (seq-some (lambda (l) (> (string-width l) width)) (split-string code "\n")))

(defun claude-transcript-format--keep (head)
  "How many arguments of a form headed by HEAD stay on its first line."
  (let ((indent (and (symbolp head) (get head 'lisp-indent-function))))
    (cond ((eq indent 'defun) 2)
          ((not (symbolp head)) 0)
          (t 1))))

(defun claude-transcript-format--insert (form width)
  "Insert FORM at point, breaking lines that would pass WIDTH."
  (let ((one (prin1-to-string form)))
    (if (or (not (consp form))
            (not (proper-list-p form))
            (and (<= (+ (current-column) (string-width one)) width)
                 (not (string-search "\n" one))))
        (insert one)
      (let ((keep (claude-transcript-format--keep (car form)))
            (n 0))
        (insert "(")
        (claude-transcript-format--insert (car form) width)
        (dolist (arg (cdr form))
          (if (<= (cl-incf n) keep)
              (insert " ")
            (insert "\n")
            (lisp-indent-line))
          (claude-transcript-format--insert arg width))
        (insert ")")))))

(defun claude-transcript-format--work ()
  "The hidden formatting buffer, emptied and in Emacs Lisp mode."
  (unless (buffer-live-p claude-transcript-format--buffer)
    (setq claude-transcript-format--buffer
          (generate-new-buffer " *claude-format*"))
    (with-current-buffer claude-transcript-format--buffer
      (delay-mode-hooks (emacs-lisp-mode))))
  (with-current-buffer claude-transcript-format--buffer (erase-buffer))
  claude-transcript-format--buffer)

(defun claude-transcript-format--elisp (code width)
  "CODE, elisp, read and printed again within WIDTH, or nil when unreadable."
  (let ((forms nil))
    (condition-case nil
        (with-temp-buffer
          (insert code)
          (goto-char (point-min))
          (while (progn (skip-chars-forward " \t\n") (not (eobp)))
            (push (read (current-buffer)) forms)))
      (error (setq forms 'fail)))
    (unless (or (eq forms 'fail) (null forms))
      (with-current-buffer (claude-transcript-format--work)
        (let ((print-circle t) (print-length nil) (print-level nil)
              (print-escape-newlines nil) (print-quoted t)
              (prev-wide nil) (first t))
          (dolist (form (nreverse forms))
            (unless first (insert (if prev-wide "\n\n" "\n")))
            (let ((from (point)))
              (claude-transcript-format--insert form width)
              (setq prev-wide (> (count-lines from (point)) 1)
                    first nil))))
        (insert "\n")
        (buffer-string)))))

(defun claude-transcript-format--indent (code)
  "CODE, elisp with comments, indented by Emacs Lisp mode."
  (with-current-buffer (claude-transcript-format--work)
    (insert code)
    (condition-case nil (indent-region (point-min) (point-max))
      (error nil))
    (buffer-string)))

(defun claude-transcript-format--json (code)
  "CODE, JSON, pretty printed, or nil when it does not parse."
  (condition-case nil
      (with-temp-buffer
        (insert code)
        (json-pretty-print-buffer)
        (goto-char (point-min))
        (and (not (eobp)) (buffer-string)))
    (error nil)))

(defun claude-transcript-format-code (language code)
  "CODE of a fence in LANGUAGE formatted for the window, or nil to keep it."
  (let* ((lang (downcase language))
         (width (claude-transcript-format--width))
         (key (list width lang (secure-hash 'sha1 code)))
         (hit (gethash key claude-transcript-format--cache 'none)))
    (if (not (eq hit 'none))
        hit
      (puthash
       key
       (condition-case nil
           (cond
            ((member lang '("elisp" "emacs-lisp"))
             (if (string-search ";" code)
                 (let ((out (claude-transcript-format--indent code)))
                   (and (not (equal out code)) out))
               (and (claude-transcript-format--wide-p code width)
                    (claude-transcript-format--elisp code width))))
            ((equal lang "json")
             (and (claude-transcript-format--wide-p code width)
                  (claude-transcript-format--json code))))
         (error nil))
       claude-transcript-format--cache))))

(provide 'claude-transcript-format)
;;; claude-transcript-format.el ends here
