;;; claude-transcript-md.el --- Markdown, fences, tables and links as display strings -*- coding: utf-8; lexical-binding: t -*-

;; SPDX-License-Identifier: Unlicense

;;; Commentary:

;; Fontifying, inline markup, Markdown, tables, code fences and web links: string in, string out.
;; Split from claude-transcript.el.

;;; Code:

(require 'claude-transcript-faces)
(require 'cl-lib)
(require 'json)
(require 'seq)
(require 'subr-x)
(require 'svg)
(require 'neomoon-paths)
(require 'neomoon-stage-point)
(require 'claude-transcript-emphasis)
(require 'neomoon-apps)

(defvar claude-transcript-phone)
(defvar claude-transcript--plain-fences)

(defvar claude-transcript--own-message nil
  "Non-nil while the text of a message of the conversation itself is drawn.
Elisp blocks drawn then can be evaluated (`claude-transcript-eval-block'); tool
results and agent reports quoted in the transcript never are.")
(declare-function claude-transcript--fmt-homun-links "claude-transcript")
(declare-function claude-transcript--fmt-widgetry "claude-transcript")
(declare-function claude-transcript--note-unhandled "claude-transcript")
(declare-function claude-transcript-open-show "claude-transcript-open")
(declare-function claude-transcript-blocks-format "claude-transcript-blocks")
(declare-function widgetry-click-bind "widgetry-click")

;;;; Highlighting

(defvar claude-transcript--modes (make-hash-table :test #'equal)
  "Hash table of a language tag or file name extension to its major mode or `none'.")

(defun claude-transcript--face (start end face &optional string)
  "Put FACE on START to END of STRING, or the buffer, as `font-lock-face' too."
  (put-text-property start end 'face face string)
  (put-text-property start end 'font-lock-face face string))

(defun claude-transcript--mode-for (key finder)
  "Return the major mode for KEY from FINDER, cached, or nil."
  (let ((mode (or (gethash key claude-transcript--modes)
                  (puthash key (or (funcall finder key) 'none)
                           claude-transcript--modes))))
    (and (not (eq mode 'none)) mode)))

(defconst claude-transcript--grammar-names
  '((nushell-ts-mode . nu) (js-ts-mode . javascript))
  "Tree-sitter grammar of a -ts-mode whose name differs from the mode's.")

(defun claude-transcript--mode-usable-p (mode)
  "Return non-nil when MODE is defined and has the grammar it needs."
  (and (fboundp mode)
       (let ((name (symbol-name mode)))
         (or (not (string-suffix-p "-ts-mode" name))
             (and (fboundp 'treesit-language-available-p)
                  (treesit-language-available-p
                   (or (alist-get mode claude-transcript--grammar-names)
                       (intern (string-remove-suffix "-ts-mode" name)))))))))

(defun claude-transcript--mode-of-language (tag)
  "Return the major mode for the code fence language TAG, or nil."
  (claude-transcript--mode-for
   (downcase tag)
   (lambda (tag)
     (or (seq-find #'claude-transcript--mode-usable-p
                   (cdr (assoc tag claude-transcript-language-modes)))
         (let ((mode (and (fboundp 'markdown-get-lang-mode)
                          (markdown-get-lang-mode tag))))
           (and mode (claude-transcript--mode-usable-p mode) mode))))))

(defun claude-transcript--mode-of-file (file)
  "Return the major mode `auto-mode-alist' gives FILE, or nil."
  (claude-transcript--mode-for
   (or (file-name-extension file) file)
   (lambda (_)
     (let ((mode (assoc-default file auto-mode-alist #'string-match-p)))
       (and (symbolp mode) mode (claude-transcript--mode-usable-p mode) mode)))))

(defmacro claude-transcript--quietly (&rest body)
  "Run BODY with nothing shown in the echo area or logged to *Messages*.
A mode such as `sh-mode' reports its indentation setup every time it starts."
  (declare (indent 0))
  `(let ((inhibit-message t)
         (message-log-max nil))
     ,@body))

(defun claude-transcript--fontify-buffer (mode)
  "Return the hidden buffer that fontifies in MODE, set up once.
A mode's setup (sh-mode builds its keyword regexps) costs more than
fontifying a block, so each mode keeps its buffer."
  (let ((name (format " *claude-transcript-fontify %s*" mode)))
    (or (get-buffer name)
        (let ((buffer (generate-new-buffer name t))
              (ready nil))
          (unwind-protect
              (with-current-buffer buffer
                (claude-transcript--quietly (delay-mode-hooks (funcall mode)))
                (setq ready buffer))
            ;; A mode that fails leaves no half set-up buffer behind
            (unless ready (kill-buffer buffer)))))))

(defun claude-transcript--fontify (string mode)
  "Return STRING fontified by the major mode MODE, or STRING as is.

Nothing happens when MODE is nil, STRING is longer than
`claude-transcript-fontify-limit' or MODE fails."
  (if (or (null mode) (> (length string) claude-transcript-fontify-limit))
      string
    (condition-case nil
        (let ((out (substring-no-properties string)))
          (with-current-buffer (claude-transcript--fontify-buffer mode)
            (erase-buffer)
            (insert string)
            (font-lock-ensure)
            (let ((pos (point-min)))
              (while (< pos (point-max))
                (let ((next (next-single-property-change pos 'face nil (point-max)))
                      (face (get-text-property pos 'face)))
                  (when face
                    ;; Faces only: a mode's invisible or display text must not change the layout
                    (claude-transcript--face (1- pos) (1- next) face out))
                  (setq pos next)))))
          out)
      (error string))))

(defun claude-transcript--fmt-inline (text)
  "Return TEXT with inline code, bold and headings in the markdown faces."
  (let ((text (copy-sequence text)))
    (when (<= (length text) claude-transcript-fontify-limit)
      (dolist (rule '(("^#+ .*$" 0 markdown-header-face)
                      ("\\*\\*[^*\n]+\\*\\*" 0 markdown-bold-face)
                      ("`[^`\n]+`" 0 markdown-inline-code-face)))
        (let ((start 0))
          (while (string-match (car rule) text start)
            (claude-transcript--face (match-beginning (nth 1 rule)) (match-end (nth 1 rule))
                                     (nth 2 rule) text)
            (setq start (max (match-end 0) (1+ start))))))
      (claude-transcript--keep-code-whole text)
      (claude-transcript--hide-markup text)
      (when (claude-transcript-emphasis-on-p)
        (claude-transcript--emphasize-headings text)))
    text))

(defun claude-transcript--emphasize-headings (text)
  "Give the headings of TEXT their level's emphasis face."
  (let ((start 0))
    (while (string-match "^\\(#+\\) .*$" text start)
      (claude-transcript--face (match-beginning 0) (match-end 0)
                               (claude-transcript-emphasis-heading-face (match-string 1 text)) text)
      (setq start (max (match-end 0) (1+ start))))))

(defun claude-transcript--hide-markup (text)
  "Make the markdown markers in TEXT (**, `, leading #) invisible.

They stay in the text, so copying keeps them; `claude-transcript-toggle-markup'
shows them again."
  (dolist (rule '("\\(\\*\\*\\)[^*\n]+\\(\\*\\*\\)"
                  "\\(`\\)[^`\n]+\\(`\\)"
                  "^\\(#+ \\)"))
    (let ((start 0))
      (while (string-match rule text start)
        (dolist (group '(1 2))
          (when (match-beginning group)
            (put-text-property (match-beginning group) (match-end group)
                               'invisible 'claude-transcript-markup text)))
        (setq start (max (match-end 0) (1+ start)))))))

(defun claude-transcript-toggle-markup ()
  "Show or hide the markdown markers."
  (interactive)
  (if (memq 'claude-transcript-markup (ensure-list buffer-invisibility-spec))
      (remove-from-invisibility-spec 'claude-transcript-markup)
    (add-to-invisibility-spec 'claude-transcript-markup))
  (force-window-update (current-buffer)))

(defun claude-transcript--keep-code-whole (text)
  "Show the spaces inside TEXT's inline code as no-break spaces.

Word wrap then moves a code span to the next line whole instead of breaking it;
the text itself, and so what you copy, keeps plain spaces."
  (let ((start 0))
    (while (string-match "`[^`\n]+`" text start)
      (let ((end (match-end 0)))
        (dotimes (i (- end (match-beginning 0)))
          (let ((pos (+ (match-beginning 0) i)))
            (when (eq (aref text pos) ?\s)
              (put-text-property pos (1+ pos) 'display "\u00a0" text))))
        (setq start end)))))

(defun claude-transcript--fmt-fence (fence language)
  "Return the opening FENCE line shown as the dim LANGUAGE label, or as nothing.
The fence stays in the text, so copying keeps it."
  (let ((fence (copy-sequence fence)))
    (if (string-empty-p language)
        (put-text-property 0 (length fence) 'invisible 'claude-transcript-markup fence)
      (put-text-property 0 (1- (length fence)) 'display
                         (propertize language 'face 'claude-transcript-code-label)
                         fence)
      (add-face-text-property 0 (length fence) 'claude-transcript-code t fence))
    fence))

(defvar claude-transcript-stream--memo)
(defvar claude-transcript-stream--state)
(defvar claude-transcript-blocks-languages)

(defvar claude-transcript--code-memo nil
  "Nil, or a hash table of the code blocks formatted so far, by (LANGUAGE . CODE).
The reply being written binds one, so a redraw fontifies only the blocks that
changed.")

(defun claude-transcript--fmt-code (code language)
  "Return CODE fontified for LANGUAGE on the code block background."
  (let ((key (and claude-transcript--code-memo (cons language code))))
    (or (and key (gethash key claude-transcript--code-memo))
        (let ((code (claude-transcript--fontify
                     code (claude-transcript--mode-of-language language))))
          (add-face-text-property 0 (length code) 'claude-transcript-code t code)
          (when key (puthash key code claude-transcript--code-memo))
          code))))

(defconst claude-transcript--table-regexp
  "^[ \t]*|.*\n[ \t]*|[-:| \t]*-[-:| \t]*\n\\(?:[ \t]*|.*\\(?:\n\\|\\'\\)\\)*"
  "A Markdown table: a header row, a delimiter row, then body rows.")

(defun claude-transcript--table-cells (line)
  "Return the cells of the table row LINE, trimmed."
  (mapcar #'string-trim
          (if (fboundp 'markdown--table-line-to-columns)
              (markdown--table-line-to-columns (string-trim-right line))
            (split-string (string-trim line "[ \t|]+" "[ \t|]+") "|"))))

(defun claude-transcript--table-shown (text)
  "Return TEXT as it shows after `claude-transcript--fmt-inline': no markers."
  (let ((text (claude-transcript--fmt-inline text))
        (pos 0)
        (parts nil))
    (while (< pos (length text))
      (let ((next (next-single-property-change pos 'invisible text (length text))))
        (unless (get-text-property pos 'invisible text)
          (push (substring text pos next) parts))
        (setq pos next)))
    (let ((shown (apply #'concat (nreverse parts))))
      (remove-text-properties 0 (length shown) '(display nil) shown)
      shown)))

(defun claude-transcript--table-widths (natural available)
  "Return the column widths: NATURAL, the widest ones narrowed to fit AVAILABLE."
  (let ((widths (copy-sequence natural)))
    (while (and (> (apply #'+ widths) available)
                (> (apply #'max widths) 8))
      (let ((widest (seq-position widths (apply #'max widths))))
        (setf (nth widest widths) (1- (nth widest widths)))))
    widths))

(defun claude-transcript--table-wrap (cell width)
  "Return the lines of CELL wrapped to WIDTH."
  (if (<= (string-width cell) width)
      (list cell)
    (with-temp-buffer
      (insert cell)
      (let ((fill-column width))
        (fill-region (point-min) (point-max)))
      (mapcan (lambda (line)
                (if (<= (string-width line) width)
                    (list line)
                  (seq-map (lambda (i) (substring line i (min (length line) (+ i width))))
                           (number-sequence 0 (1- (length line)) width))))
              (split-string (buffer-string) "\n")))))

(defun claude-transcript--table-pad (text width align)
  "Return TEXT padded to WIDTH by ALIGN, `r', `c' or left."
  (let ((gap (max 0 (- width (string-width text)))))
    (pcase align
      ('r (concat (make-string gap ?\s) text))
      ('c (concat (make-string (/ gap 2) ?\s) text (make-string (- gap (/ gap 2)) ?\s)))
      (_ (concat text (make-string gap ?\s))))))

(defun claude-transcript--table-row (cells widths aligns)
  "Return the lines of a row of CELLS in columns WIDTHS aligned by ALIGNS."
  (let* ((wrapped (seq-map-indexed (lambda (width i)
                                     (claude-transcript--table-wrap (or (nth i cells) "") width))
                                   widths))
         (height (apply #'max (mapcar #'length wrapped)))
         (bar (propertize " │ " 'face 'claude-transcript-table-rule)))
    (mapcar (lambda (line)
              (mapconcat #'identity
                         (seq-map-indexed (lambda (lines i)
                                            (claude-transcript--table-pad
                                             (or (nth line lines) "") (nth i widths) (nth i aligns)))
                                          wrapped)
                         bar))
            (number-sequence 0 (1- height)))))

(defun claude-transcript--table-width ()
  "Return the columns a table may use in the current buffer's windows.
The narrowest window showing the buffer counts, so a table drawn for the
desktop frame still fits a phone's terminal frame on the same buffer;
with no window, the selected frame's width."
  (let ((windows (get-buffer-window-list nil nil t)))
    (- (if windows
           (apply #'min (mapcar #'window-body-width windows))
         (frame-width))
       6)))

(defun claude-transcript--fmt-table (source)
  "Return the Markdown table SOURCE shown as an aligned table over it.
The source stays in the text, so copying keeps it; cells wrap to fit the
window when it is drawn."
  (let* ((lines (split-string (string-trim-right source "\n") "\n"))
         (aligns (and (fboundp 'markdown-table-colfmt)
                      (markdown-table-colfmt (string-trim (nth 1 lines) "[ \t|]+" "[ \t|]+"))))
         (rows (mapcar (lambda (line)
                         (mapcar #'claude-transcript--table-shown
                                 (claude-transcript--table-cells line)))
                       (cons (car lines) (cddr lines))))
         (columns (apply #'max (mapcar #'length rows)))
         (natural (mapcar (lambda (i)
                            (apply #'max 1 (mapcar (lambda (row) (string-width (or (nth i row) "")))
                                                   rows)))
                          (number-sequence 0 (1- columns))))
         (widths (claude-transcript--table-widths
                  natural (- (claude-transcript--table-width) (* 3 (1- columns)))))
         (rule (propertize (mapconcat (lambda (width) (make-string width ?─)) widths "─┼─")
                           'face 'claude-transcript-table-rule))
         (header (mapcar (lambda (line)
                           (add-face-text-property 0 (length line)
                                                   (if (claude-transcript-emphasis-on-p)
                                                       'claude-transcript-em-table-header
                                                     'bold)
                                                   t line)
                           line)
                         (claude-transcript--table-row (car rows) widths aligns)))
         (body (mapcan (lambda (row) (claude-transcript--table-row row widths aligns))
                       (cdr rows)))
         (shown (string-trim-right source "\n"))
         (source (copy-sequence source)))
    (put-text-property 0 (length shown) 'display
                       (string-join (append header (list rule) body) "\n")
                       source)
    source))

(defun claude-transcript--fmt-chunk (text)
  "Return the prose TEXT with markdown, links and, when enabled, emphasis."
  (claude-transcript-emphasis-detect
   (claude-transcript--fmt-links
    (let ((text (claude-transcript--fmt-inline text)))
      ;; apps rewrite the inline text (point `md-inline': TEXT to TEXT, as images do)
      (dolist (fn (neomoon-apps-fns 'md-inline) text) (setq text (funcall fn text)))))))

(defun claude-transcript--fmt-prose (text)
  "Return TEXT, outside code blocks, with tables drawn and light markdown."
  (let ((start 0)
        (parts nil))
    (while (string-match claude-transcript--table-regexp text start)
      (let ((from (match-beginning 0))
            (to (match-end 0)))
        (push (claude-transcript--fmt-chunk (substring text start from)) parts)
        (push (claude-transcript--fmt-table (substring text from to)) parts)
        (setq start to)))
    (push (claude-transcript--fmt-chunk (substring text start)) parts)
    (apply #'concat (nreverse parts))))

(defvar claude-transcript--printing nil
  "Non-nil while a streaming reply is drawn: its prose gets the printing face.")

(defun claude-transcript--fmt-printing (text)
  "TEXT as `claude-transcript--fmt-prose' draws it, dim while the reply streams."
  (let ((prose (claude-transcript--fmt-prose text)))
    (when (and claude-transcript--printing (not (string-empty-p prose)))
      (setq prose (copy-sequence prose))
      (add-face-text-property 0 (length prose) 'claude-transcript-printing t prose))
    prose))

(defconst claude-transcript--fence-regexp
  "^\\([ \t]*```\\([[:alnum:]_+-]*\\)[^\n]*\n\\)\\(\\(?:.*\n\\)*?\\)\\([ \t]*```\\)[ \t]*$"
  "A closed code fence: the opening line (group 1, language 2), the code (3),
the closing line (4).")

(defun claude-transcript--fmt-markdown (text)
  "Return TEXT with fenced code in its language's faces, tables and light markdown.
A code block gets a background to the window edge, its language as a dim
label in place of the opening fence, and no visible closing fence."
  (let ((start 0)
        (parts nil))
    (while (string-match claude-transcript--fence-regexp text start)
      (let* ((language (match-string 2 text))
             (fence (match-string 1 text))
             (code (let ((c (match-string 3 text))) (or (save-match-data (neomoon-apps-first 'md-fence-code language c)) c)))
            (close (match-beginning 4))
            (end (if (eq (aref text (1- (min (length text) (1+ (match-end 0))))) ?\n)
                     (1+ (match-end 0))
                   (match-end 0))))
        (push (claude-transcript--fmt-printing (substring text start (match-beginning 0))) parts)
        (cond
         ;; Detail the agent folded under the line before it
         ((when-let* ((detail (and (string-suffix-p "\n" (car parts))
                                   (neomoon-apps-first 'md-fence-detail language fence code (car parts)))))
            (setcar parts detail)
            t))
         (t
        (if-let* ((embed (neomoon-apps-first 'md-fence language fence code
                                             (substring text (match-beginning 0) end)
                                             (substring text close end))))
            (push embed parts)
          (if-let* ((widgets (cond
                              ((member language '("widgetry" "widgetry-demo"))
                               (claude-transcript--fmt-widgetry
                                (substring text (match-beginning 0) end) code
                                (equal language "widgetry-demo")))
                              ((member language claude-transcript-blocks-languages)
                               (claude-transcript-blocks-format
                                (substring text (match-beginning 0) end) language code)))))
            ;; The source already holds the closing fence, hidden with it
            (push widgets parts)
          (when (and (not (string-empty-p language))
                     (not (member (downcase language) claude-transcript--plain-fences))
                     ;; a component fence outside Claude's own message stays readable code
                     (not (member (downcase language) claude-transcript-blocks-languages))
                     (not (assoc (downcase language) claude-transcript-language-modes))
                     (not (claude-transcript--mode-of-language language)))
            (claude-transcript--note-unhandled "unrendered fence" (downcase language) code))
          (push (claude-transcript--fmt-fence fence language) parts)
          (push (propertize (claude-transcript--fmt-code code language)
                            'claude-transcript-code-block (string-remove-suffix "\n" code)
                            'claude-transcript-code-eval
                            (and claude-transcript--own-message
                                 (member (downcase language) '("elisp" "emacs-lisp"))
                                 t))
                parts)
          (push (or (neomoon-apps-first 'md-fence-close language code (substring text close end))
                    (propertize (substring text close end) 'invisible 'claude-transcript-markup)) parts)))))
        (setq start end)))
    (push (claude-transcript--fmt-printing (substring text start)) parts)
    (apply #'concat (nreverse parts))))

;;; Web links

(defvar claude-transcript-link-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "RET") #'claude-transcript-open-link)
    (define-key map [mouse-1] #'claude-transcript-open-link)
    ;; `follow-link' t turns a quick mouse-1 (a tap on the phone) into mouse-2 before the lookup
    (define-key map [mouse-2] #'claude-transcript-open-link)
    (require 'widgetry-click)
    (widgetry-click-bind map))
  "Keymap on the text of a markdown web link.")

(defun claude-transcript--url-at (&optional event)
  "The web link URL at point, or under the mouse EVENT, else nil.
The position is read in the buffer of the window the event happened in and
ignored when it is not a position of that buffer."
  (let* ((posn (and (mouse-event-p event) (event-end event)))
         (win (and posn (posn-window posn)))
         (buf (if (window-live-p win) (window-buffer win) (current-buffer)))
         (pos (if posn (posn-point posn) (point))))
    (with-current-buffer buf
      (and (integerp pos) (<= (point-min) pos (point-max))
           (or (get-text-property pos 'claude-transcript-url)
               ;; at the very end of the buffer or a link: the char before
               (and (> pos (point-min)) (not posn)
                    (get-text-property (1- pos) 'claude-transcript-url)))))))

(defun claude-transcript-open-link (&optional event)
  "Open the web link at point, or under the mouse EVENT, with `browse-url'."
  (interactive (list last-nonmenu-event))
  (if-let* ((url (claude-transcript--url-at event)))
      (cond ((string-prefix-p "file:" url) (claude-transcript--open-file-link url))
            ((string-prefix-p "queue:" url) (claude-transcript-open-queue-item (substring url 6)))
            (t (browse-url url)))
    (user-error "No link here")))

(defvar claude-transcript-queue-file (neomoon-service-file "mechanic/queue.jsonl")
  "The mechanic's queue: one JSON row per item.")

(defun claude-transcript-open-queue-item (id)
  "Show the queue item ID (case-insensitive) in a read-only buffer: title, detail,
status."
  (interactive "sQueue id: ")
  (let* ((id (downcase id)) (row nil))
    (when (file-readable-p claude-transcript-queue-file)
      (with-temp-buffer
        (insert-file-contents claude-transcript-queue-file)
        (dolist (line (split-string (buffer-string) "\n" t))
          (let ((r (ignore-errors (json-parse-string line :object-type 'alist))))
            (when (equal (alist-get 'id r) id) (setq row r))))))
    (unless row (user-error "No queue item %s" id))
    (with-current-buffer (get-buffer-create (format "*homun: queue %s*" id))
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (propertize (alist-get 'title row) 'face 'bold) "\n\n"
                (format "%s  ·  %s  ·  %s\n" id (alist-get 'status row) (alist-get 'prio row)))
        (dolist (k '(assignee note))
          (when-let* ((v (alist-get k row)) ((not (equal v ""))))
            (insert (format "%s: %s\n" k v))))
        (insert "\n" (or (alist-get 'detail row) "") "\n"))
      (special-mode)
      (goto-char (point-min))
      (pop-to-buffer (current-buffer)))))

(defun claude-transcript--open-file-link (url)
  "Visit the file of the file: URL on the stage (else another window), at its
`::LINE' if it has one."
  (let* ((path (replace-regexp-in-string "\\`file:\\(?://\\)?" "" url))
         (line (and (string-match "::\\([0-9]+\\)\\'" path)
                    (prog1 (string-to-number (match-string 1 path))
                      (setq path (substring path 0 (match-beginning 0)))))))
    (let ((buffer (find-file-noselect (expand-file-name path))))
      (when line
        (with-current-buffer buffer
          (goto-char (point-min))
          (forward-line (1- line))))
      (claude-transcript-open-show buffer))))

(defface claude-transcript-link
  '((t :inherit link :underline t))
  "A web link of the transcript."
  :group 'claude-transcript-faces)

(defun claude-transcript--link-props (url)
  "The text properties of a clickable web link to URL."
  (list 'face (let ((base (if (claude-transcript-emphasis-on-p)
                              'claude-transcript-em-link
                            'claude-transcript-link)))
                (if claude-transcript-phone (list base '(:height 1.2)) base))
        'mouse-face (if (claude-transcript-emphasis-on-p) 'claude-transcript-em-link-hover 'highlight)
        'keymap claude-transcript-link-map
        'claude-transcript-url url 'help-echo url 'follow-link t))

(defun claude-transcript--fmt-bare-urls (text)
  "Return TEXT with its plain http(s) URLs and file: links clickable.
Text already a link, hidden, or inline code is left alone."
  (let ((start 0))
    (while (string-match "\\(?:https?://\\|\\_<file:\\)[^] \t\n<>()\"]+[^] \t\n<>()\".,;:!?'*_]" text start)
      (let ((from (match-beginning 0)) (to (match-end 0)))
        (unless (or (get-text-property from 'claude-transcript-url text)
                    (get-text-property from 'invisible text)
                    (eq (get-text-property from 'face text) 'markdown-inline-code-face))
          (add-text-properties from to
                               (claude-transcript--link-props (substring-no-properties text from to))
                               text))
        (setq start to))))
  (let ((start 0) (case-fold-search t))
    (while (string-match "\\_<q[0-9]\\{9,\\}-[0-9a-f]\\{4\\}\\_>" text start)
      (let ((from (match-beginning 0)) (to (match-end 0)))
        (unless (or (get-text-property from 'claude-transcript-url text)
                    (get-text-property from 'invisible text)
                    (eq (get-text-property from 'face text) 'markdown-inline-code-face))
          (add-text-properties from to
                               (claude-transcript--link-props
                                (concat "queue:" (downcase (substring-no-properties text from to))))
                               text))
        (setq start to))))
  text)

(defconst claude-transcript--upload-link-re
  (concat "\\(\\[\\)\\([^]\n]+\\)\\](\\(" (regexp-quote (neomoon-service-file "uploads/"))
          "[^) \t\n]+\\))")
  "A link to a file a phone attached (the gateway's upload directory): it opens in
Emacs.  Images of the agent's messages are drawn by `claude-transcript-image'.")

(defun claude-transcript--fmt-web-links (text)
  "Return TEXT with its [label](url) web links and plain URLs clickable.
Only http, https, mailto, ftp and file: URLs and links into the uploads
directory count.  The brackets and the URL stay in the text, hidden like other
markdown markers, so copying keeps them."
  (let ((text (copy-sequence text)) (start 0))
    (while (string-match "\\(\\[\\)\\([^]\n]+\\)\\(\\](\\(\\(?:https?\\|ftp\\)://[^) \t\n]+\\|\\(?:mailto\\|file\\):[^) \t\n]+\\))\\)"
                         text start)
      (let ((open (match-beginning 1)) (label-end (match-end 2))
            (url (match-string-no-properties 4 text)) (end (match-end 0)))
        (unless (eq (get-text-property open 'face text) 'markdown-inline-code-face)
          (put-text-property open (1+ open) 'invisible 'claude-transcript-markup text)
          (put-text-property label-end end 'invisible 'claude-transcript-markup text)
          (add-text-properties (1+ open) label-end (claude-transcript--link-props url) text))
        (setq start end)))
    (setq start 0)
    (while (string-match claude-transcript--upload-link-re text start)
      (let ((open (match-beginning 1)) (label-end (match-end 2))
            (url (concat "file://" (match-string-no-properties 3 text))) (end (match-end 0)))
        (unless (eq (get-text-property open 'face text) 'markdown-inline-code-face)
          (put-text-property open (1+ open) 'invisible 'claude-transcript-markup text)
          (put-text-property label-end end 'invisible 'claude-transcript-markup text)
          (add-text-properties (1+ open) label-end (claude-transcript--link-props url) text))
        (setq start end)))
    (claude-transcript--fmt-bare-urls text)))

(defun claude-transcript--fmt-links (text)
  "Return TEXT with its web links clickable and its homun: links as widgets."
  (claude-transcript--fmt-web-links
   (claude-transcript--fmt-homun-links (neomoon-stage-anchors-in text))))

(defalias 'claude-transcript-fmt-markdown #'claude-transcript--fmt-markdown
  "TEXT with fenced code, tables and light markdown drawn, for other views.")

(provide 'claude-transcript-md)
;;; claude-transcript-md.el ends here
