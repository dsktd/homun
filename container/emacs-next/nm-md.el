;;; nm-md.el --- Markdown as display strings -*- lexical-binding: t -*-

;; `nm-md-render' turns Markdown text into one propertized string: markers
;; are dropped and the text carries a face, so the result is complete on any
;; Emacs without overlays or timers (P8's fallback).  It reads a string and
;; nothing else (P1).  Covered: headings, fenced code, bullets, quotes,
;; rules, tables with aligned columns, and inline `code', **strong**,
;; *emphasis* / _emphasis_ and [links](url) (the url is the property
;; `nm-url' and the help text).  An image, ![caption](target), is a dim line
;; naming its target unless `nm-md-image-function' draws it.  What it does
;; not know it leaves as typed.  `nm-md-emphasis' (off by default, as in the
;; old tree) adds a hierarchy with faces only, so the text stays the same:
;; headings scaled by level, a line that opens with a check, a cross or a
;; warning sign coloured by meaning, and file paths, hashes and clock times
;; found in plain text.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'nm-theme)

(defvar nm-md-fence-function nil
  "A function of (LANG BODY) giving a fenced block's string, or nil.
Nil draws plain code.
nm-inline sets it: message components and widget blocks are drawn there.")

(defun nm-md-open-link ()
  "Open the web link at point in the browser; other targets are refused."
  (interactive)
  (let ((url (get-text-property (point) 'nm-url)))
    (if (and url (string-match-p "\\`https?://" url))
        (browse-url url)
      (user-error "No web link here"))))

(defvar nm-md-link-map
  (define-keymap "<mouse-1>" #'nm-md-open-link "RET" #'nm-md-open-link)
  "The keymap a link carries, over the view's own RET.")

(defvar nm-md-link-function nil
  "A function of (LABEL URL) giving a link's string, or nil.
Nil draws the plain link.
nm-inline sets it: a widget link is drawn there.")

(defvar nm-md-image-function nil
  "A function of (CAPTION TARGET) giving an image's string, or nil.
Nil draws the dim line of `nm-md-image-line'.
nm-inline sets it: a picture under the root is drawn there.")

(defcustom nm-md-emphasis nil
  "Non-nil gives Markdown the emphasis hierarchy: faces only, the same text."
  :type 'boolean :group 'nm)

(defconst nm-md--inline-re
  (concat "!\\[\\([^]\n]*\\)\\](\\([^) \t\n]+\\))\\|"
          "`\\([^`\n]+\\)`\\|\\*\\*\\([^*\n]+\\)\\*\\*\\|\\*\\([^* \n][^*\n]*\\)\\*"
          "\\|\\_<_\\([^_\n]+\\)_\\_>\\|\\[\\([^]\n]+\\)\\](\\([^)\n ]+\\))")
  "Inline spans: an image, code, strong, emphasis twice, and a link.")

(defconst nm-md--plain-re
  (concat "\\(\\(?:~\\|\\.\\.?\\)?\\(?:/[[:alnum:]_.+-]+\\)\\{2,\\}/?\\)"
          "\\|\\_<\\([0-9a-f]\\{7,40\\}\\|[0-9]\\{1,2\\}:[0-9]\\{2\\}\\)\\_>")
  "What emphasis finds in plain text: a file path, or a hash or a clock time.")

(defconst nm-md--status-faces
  '((?✓ . nm-status-ok) (?✅ . nm-status-ok) (?✗ . nm-error) (?❌ . nm-error) (?⚠ . nm-pending))
  "The face of a line that opens with each sign, under emphasis.")

(defun nm-md-image-line (caption target)
  "The dim line standing for the image CAPTION whose TARGET is not drawn."
  (propertize (if (string-empty-p caption) (format "image not reachable: %s" target)
                (format "%s (image not reachable: %s)" caption target))
              'face 'nm-time))

(defun nm-md--plain (text)
  "TEXT, which holds no span.
Under emphasis its paths, hashes and times are faced."
  (if (not nm-md-emphasis) text
    (let ((pos 0) (text (copy-sequence text)))
      (while (string-match nm-md--plain-re text pos)
        (setq pos (match-end 0))
        (cond ((match-beginning 1) (put-text-property (match-beginning 1) pos 'face 'nm-code text))
              ((string-match-p "[0-9]" (match-string 2 text))
               (put-text-property (match-beginning 2) pos 'face 'nm-time text))))
      text)))

(defun nm-md--status (text)
  "TEXT with its inline spans.
Under emphasis a line that opens with a sign has that sign's face."
  (let ((drawn (nm-md--inline text))
        (face (and nm-md-emphasis (not (string-empty-p text))
                   (alist-get (aref text 0) nm-md--status-faces))))
    (when face (add-face-text-property 0 (length drawn) face t drawn))
    drawn))

(defvar nm-md-line nil "The whole line whose inline spans are being drawn, for `nm-md-link-function'.")

(defun nm-md--inline (text)
  "TEXT with its inline spans as faced text."
  (let ((pos 0) out (nm-md-line text))
    (while (string-match nm-md--inline-re text pos)
      (let ((caption (match-string 1 text)) (target (match-string 2 text))
            (code (match-string 3 text)) (strong (match-string 4 text))
            (em (or (match-string 5 text) (match-string 6 text)))
            (label (match-string 7 text)) (url (match-string 8 text)) (at (match-beginning 0)) (end (match-end 0)))
        (push (nm-md--plain (substring text pos at)) out)
        (push (cond (caption            ; a picture has a line of its own
                     (let ((img (or (and nm-md-image-function
                                         (save-match-data (funcall nm-md-image-function caption target)))
                                    (nm-md-image-line caption target))))
                       (concat (and (> at 0) "\n") img
                               (and (< end (length text))
                                    (not (string-suffix-p "\n" img)) "\n"))))
                    (code (propertize code 'face 'nm-code))
                    (strong (propertize strong 'face 'nm-bold))
                    (em (propertize em 'face 'nm-italic))
                    ((and nm-md-link-function (save-match-data (funcall nm-md-link-function label url))))
                    (t (propertize label 'face 'nm-link 'nm-url url 'help-echo url
                                       'keymap nm-md-link-map)))
              out)
        (setq pos (match-end 0))))
    (apply #'concat (nreverse (cons (nm-md--plain (substring text pos)) out)))))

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
         (let ((level (length (match-string 1 line))))
           (propertize (nm-md--inline (match-string 2 line))
                       'face (if (not nm-md-emphasis) 'nm-heading
                               `(:inherit nm-heading :height ,(pcase level (1 1.2) (2 1.1) (_ 1.0)))))))
        ((string-match-p "\\`\\(?:---+\\|\\*\\*\\*+\\|___+\\)[ \t]*\\'" line)
         (propertize (make-string 24 ?─) 'face 'nm-rule))
        ((string-match "\\`> ?\\(.*\\)" line)
         (propertize (concat "▎ " (nm-md--inline (match-string 1 line))) 'face 'nm-quote))
        ((string-match "\\`\\( *\\)[-*+] +\\(.*\\)" line)
         (concat (match-string 1 line) "• " (nm-md--status (match-string 2 line))))
        (t (nm-md--status line))))

(defun nm-md-render (text)
  "TEXT, Markdown, as a propertized string without a final newline."
  (let ((lines (split-string text "\n")) out)
    (while lines
      (let ((line (pop lines)))
        (cond ((string-match "\\`\\([ \t]*\\)```\\([A-Za-z]*\\)" line)
               (let ((lang (match-string 2 line)) (indent (length (match-string 1 line))) body)
                 (while (and lines (not (string-match-p "\\`[ \t]*```" (car lines))))
                   (push (replace-regexp-in-string (format "\\`[ \t]\\{0,%d\\}" indent) "" (pop lines)) body))
                 (pop lines)
                 (setq body (nreverse body))
                 (let ((drawn (and nm-md-fence-function
                                   (funcall nm-md-fence-function lang (string-join body "\n")))))
                   (if drawn (push drawn out)
                     (dolist (l body) (push (propertize l 'face 'nm-code-block) out))))))
              ((string-match-p "\\`[ \t]*|" line)
               (let (table)
                 (push line table)
                 (while (and lines (string-match-p "\\`[ \t]*|" (car lines))) (push (pop lines) table))
                 (dolist (row (nm-md--table (nreverse table))) (push row out))))
              (t (push (nm-md--line line) out)))))
    (string-join (nreverse out) "\n")))

(provide 'nm-md)
;;; nm-md.el ends here
