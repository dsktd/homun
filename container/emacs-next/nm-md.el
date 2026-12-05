;;; nm-md.el --- Markdown as display strings -*- lexical-binding: t -*-

;; `nm-md-render' turns Markdown text into one propertized string: markers
;; are dropped and the text carries a face, so the result is complete on any
;; Emacs without overlays or timers (P8's fallback).  It reads a string and
;; nothing else (P1).  Covered: headings, fenced code, bullets, quotes,
;; rules, tables with aligned columns, and inline `code', **strong**,
;; *emphasis* / _emphasis_ and [links](url) (the url is the property
;; `nm-url' and the help text).  What it does not know it leaves as typed.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'nm-theme)

(defvar nm-md-fence-function nil
  "A function of (LANG BODY) giving a fenced block's string, or nil.
Nil draws plain code.
nm-inline sets it: message components and widget blocks are drawn there.")

(defvar nm-md-link-function nil
  "A function of (LABEL URL) giving a link's string, or nil.
Nil draws the plain link.
nm-inline sets it: a widget link is drawn there.")

(defconst nm-md--inline-re
  (concat "`\\([^`\n]+\\)`\\|\\*\\*\\([^*\n]+\\)\\*\\*\\|\\*\\([^* \n][^*\n]*\\)\\*"
          "\\|\\_<_\\([^_\n]+\\)_\\_>\\|\\[\\([^]\n]+\\)\\](\\([^)\n ]+\\))")
  "Inline spans: code, strong, emphasis twice, and a link.")

(defvar nm-md-line nil "The whole line whose inline spans are being drawn, for `nm-md-link-function'.")

(defun nm-md--inline (text)
  "TEXT with its inline spans as faced text."
  (let ((pos 0) out (nm-md-line text))
    (while (string-match nm-md--inline-re text pos)
      (let ((code (match-string 1 text)) (strong (match-string 2 text))
            (em (or (match-string 3 text) (match-string 4 text)))
            (label (match-string 5 text)) (url (match-string 6 text)))
        (push (substring text pos (match-beginning 0)) out)
        (push (cond (code (propertize code 'face 'nm-code))
                    (strong (propertize strong 'face 'nm-bold))
                    (em (propertize em 'face 'nm-italic))
                    ((and nm-md-link-function (save-match-data (funcall nm-md-link-function label url))))
                    (t (propertize label 'face 'nm-link 'nm-url url 'help-echo url)))
              out)
        (setq pos (match-end 0))))
    (apply #'concat (nreverse (cons (substring text pos) out)))))

(defun nm-md--cells (line)
  "The trimmed cells of the table LINE."
  (mapcar #'string-trim (split-string (string-trim line "[ \t]*|?" "|?[ \t]*") "|")))

(defun nm-md--table (lines)
  "The table LINES as aligned rows: the header strong, the dash row a rule."
  (let* ((rows (cl-remove-if (lambda (c) (cl-every (lambda (x) (string-match-p "\\`:?-+:?\\'" x)) c))
                             (mapcar #'nm-md--cells lines)))
         (rows (mapcar (lambda (r) (mapcar #'nm-md--inline r)) rows))
         (widths (apply #'cl-mapcar (lambda (&rest c) (apply #'max (mapcar #'string-width c))) rows)))
    (cl-loop for r in rows for i from 0
             collect (propertize
                      (string-join
                       (cl-mapcar (lambda (c w) (concat c (make-string (- w (string-width c)) ?\s)))
                                  r widths)
                       " │ ")
                      'face (if (= i 0) 'nm-bold 'nm-table)))))

(defun nm-md--line (line)
  "The block-level reading of one LINE that is not in a fence or a table."
  (cond ((string-match "\\`\\(#+\\) +\\(.*\\)" line)
         (propertize (nm-md--inline (match-string 2 line)) 'face 'nm-heading))
        ((string-match-p "\\`\\(?:---+\\|\\*\\*\\*+\\|___+\\)[ \t]*\\'" line)
         (propertize (make-string 24 ?─) 'face 'nm-rule))
        ((string-match "\\`> ?\\(.*\\)" line)
         (propertize (concat "▎ " (nm-md--inline (match-string 1 line))) 'face 'nm-quote))
        ((string-match "\\`\\( *\\)[-*+] +\\(.*\\)" line)
         (concat (match-string 1 line) "• " (nm-md--inline (match-string 2 line))))
        (t (nm-md--inline line))))

(defun nm-md-render (text)
  "TEXT, Markdown, as a propertized string without a final newline."
  (let ((lines (split-string text "\n")) out)
    (while lines
      (let ((line (pop lines)))
        (cond ((string-match "\\`[ \t]*```\\([A-Za-z]*\\)" line)
               (let ((lang (match-string 1 line)) body)
                 (while (and lines (not (string-match-p "\\`[ \t]*```" (car lines))))
                   (push (pop lines) body))
                 (pop lines)
                 (setq body (nreverse body))
                 (let ((drawn (and nm-md-fence-function
                                   (funcall nm-md-fence-function lang (string-join body "\n")))))
                   (if drawn (push drawn out)
                     (dolist (l body) (push (propertize l 'face 'nm-code) out))))))
              ((string-match-p "\\`[ \t]*|" line)
               (let (table)
                 (push line table)
                 (while (and lines (string-match-p "\\`[ \t]*|" (car lines))) (push (pop lines) table))
                 (dolist (row (nm-md--table (nreverse table))) (push row out))))
              (t (push (nm-md--line line) out)))))
    (string-join (nreverse out) "\n")))

(provide 'nm-md)
;;; nm-md.el ends here
