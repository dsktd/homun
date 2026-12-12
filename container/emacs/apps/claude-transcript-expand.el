;;; claude-transcript-expand.el --- Expand a bullet of a reply on demand -*- lexical-binding: t -*-

;; Every top-level list item of an assistant message is numbered `UUID#N'.
;; There is no button: an agent answers an item with a reply whose first line
;; is the marker `<!-- expands UUID#N -->'; that
;; reply is drawn indented and dim under item N of message UUID, as a block
;; that folds (▾/▸, TAB or za).
;; A reply whose target is not shown (an old message) is drawn as a normal
;; message without its marker.  The answer lives in the session file, so a
;; full render attaches it again.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'neomoon-fold)

(declare-function claude-transcript--fmt-markdown "claude-transcript")

(defconst claude-transcript-expand-marker-regexp
  "\\`[ \t\n]*<!--[ \t]*expands[ \t]+\\([-[:alnum:]]+\\)#\\([0-9]+\\)[ \t]*-->[ \t]*\n?"
  "The first line of a reply that answers an expand: `<!-- expands UUID#N -->'.")

(defconst claude-transcript-expand-request-regexp
  "\\`\\[expand [-[:alnum:]]+#[0-9]+\\]"
  "A user message that asks for an expand.")

(defconst claude-transcript-expand--item-regexp "^\\(?:[-*+]\\|[0-9]+[.)]\\)[ \t]+"
  "A top-level list item at the start of a line.")

(defface claude-transcript-expand-body '((t (:inherit shadow)))
  "Face of an expand answer drawn under its item."
  :group 'claude-transcript)

(defvar-local claude-transcript-expand--items nil
  "Hash of `UUID#N' to the plist (:end MARKER :text STRING :block (START . END)).")

(defvar-local claude-transcript-expand--counts nil
  "Hash of message uuid to the number of its top-level items so far.")

(defvar-local claude-transcript-expand--bases nil
  "Hash of a node key to the item count of its message before it was first drawn.")

(defun claude-transcript-expand-reset ()
  "Forget every item: the buffer is drawn afresh."
  (setq claude-transcript-expand--items (make-hash-table :test #'equal)
        claude-transcript-expand--counts (make-hash-table :test #'equal)
        claude-transcript-expand--bases nil))

(defun claude-transcript-expand-draw (node-key uuid draw answers &optional fallback)
  "Call DRAW to draw message UUID of node NODE-KEY, then attach ANSWERS.
A node drawn again numbers its items from where its first drawing began, so an
item keeps its key; ANSWERS is an alist of item key to answer text.
FALLBACK is called with the text of an answer whose item is not drawn, to show
it as a message."
  (claude-transcript-expand--tables)
  (unless claude-transcript-expand--bases
    (setq claude-transcript-expand--bases (make-hash-table :test #'equal)))
  (puthash uuid (or (gethash node-key claude-transcript-expand--bases)
                    (puthash node-key (gethash uuid claude-transcript-expand--counts 0)
                             claude-transcript-expand--bases))
           claude-transcript-expand--counts)
  (funcall draw)
  (dolist (answer (reverse answers))
    (unless (claude-transcript-expand-attach (cdr answer))
      (when fallback (funcall fallback (cdr answer))))))

(defun claude-transcript-expand--tables ()
  (unless claude-transcript-expand--items (claude-transcript-expand-reset)))

(defun claude-transcript-expand-request-p (text)
  "Non-nil when TEXT is an expand request: it draws nothing, its answer does."
  (and (stringp text) (string-match-p claude-transcript-expand-request-regexp text)))

(defun claude-transcript-expand-marker (text)
  "The key `UUID#N' of the expand answer TEXT, or nil."
  (and (stringp text) (string-match claude-transcript-expand-marker-regexp text)
       (format "%s#%s" (match-string 1 text) (match-string 2 text))))

(defun claude-transcript-expand-strip (text)
  "TEXT without its expand marker line."
  (if (and (stringp text) (string-match claude-transcript-expand-marker-regexp text))
      (substring text (match-end 0))
    text))

;;;; Items

(defun claude-transcript-expand--skip-p (pos)
  "Non-nil when the line at POS is not prose: code, a drawn widget or hidden."
  (or (get-text-property pos 'claude-transcript-code-block)
      (get-text-property pos 'claude-transcript-drawn)
      (get-text-property pos 'claude-transcript-widget)
      (get-text-property pos 'invisible)))

(defun claude-transcript-expand--visible (start end)
  "The visible text from START to END, without its properties."
  (let ((pos start) (parts nil))
    (while (< pos end)
      (let ((next (next-single-property-change pos 'invisible nil end)))
        (unless (get-text-property pos 'invisible)
          (push (buffer-substring-no-properties pos next) parts))
        (setq pos next)))
    (string-trim (apply #'concat (nreverse parts)))))

(defun claude-transcript-expand--item-end (bol limit)
  "The end of the item starting at BOL: its line and the indented ones after it."
  (save-excursion
    (goto-char bol)
    (end-of-line)
    (while (and (< (point) limit)
                (save-excursion
                  (forward-line 1)
                  (and (< (point) limit) (looking-at-p "[ \t]+[^ \t\n]"))))
      (forward-line 1)
      (end-of-line))
    (min (point) limit)))

(defun claude-transcript-expand-items (uuid start end)
  "Give each top-level list item from START to END of message UUID its key."
  (claude-transcript-expand--tables)
  (let ((found nil))
    (save-excursion
      (goto-char start)
      (while (re-search-forward claude-transcript-expand--item-regexp end t)
        (let ((bol (line-beginning-position)))
          (unless (claude-transcript-expand--skip-p bol)
            (let ((item-end (claude-transcript-expand--item-end bol end)))
              ;; A bullet that already has a `more' fold is left out.
              (unless (text-property-not-all bol item-end 'claude-transcript-more nil)
                (push (cons bol item-end) found))))
          (goto-char (max (point) (line-end-position)))))
      ;; Numbered in order, inserted last first so earlier positions stay valid
      (let* ((base (gethash uuid claude-transcript-expand--counts 0))
             (n (+ base (length found))))
        (puthash uuid n claude-transcript-expand--counts)
        (dolist (item found)
          (claude-transcript-expand--item uuid n (car item) (cdr item))
          (setq n (1- n)))))))

(defun claude-transcript-expand--item (uuid n bol end)
  "Mark item N of UUID from BOL to END and remember where it ends."
  (let* ((key (format "%s#%d" uuid n))
         (text (claude-transcript-expand--visible
                (save-excursion (goto-char bol)
                                (re-search-forward claude-transcript-expand--item-regexp end t)
                                (point))
                end)))
    (put-text-property bol end 'claude-transcript-expand-item key)
    (puthash key (list :end (copy-marker end) :text text)
             claude-transcript-expand--items)))

;;;; Folding

(defvar-keymap claude-transcript-expand-block-map
  :doc "Keys on an expand answer: fold it."
  "TAB" #'claude-transcript-expand-toggle
  "<tab>" #'claude-transcript-expand-toggle
  "z a" #'claude-transcript-expand-toggle
  "<mouse-1>" #'mouse-set-point
  "<double-mouse-1>" #'claude-transcript-expand-toggle)
(widgetry-click-bind claude-transcript-expand-block-map)

;;;; Answers

(defun claude-transcript-expand--live (key)
  "The item KEY when its text is still in the buffer, else nil."
  (when-let* ((item (and claude-transcript-expand--items
                         (gethash key claude-transcript-expand--items)))
              (end (plist-get item :end))
              ((marker-buffer end))
              ((> end (point-min)))
              ((equal (get-text-property (1- end) 'claude-transcript-expand-item) key)))
    item))

(defun claude-transcript-expand--fold-symbol (key)
  (intern (concat "claude-transcript-expand-" key)))

(defun claude-transcript-expand--hide (start end fold)
  "Add FOLD to the `invisible' of START to END, keeping what hides there already.
The hidden markup of bold and code stays hidden when the fold is open."
  (let ((pos start))
    (while (< pos end)
      (let ((next (min end (next-single-property-change pos 'invisible nil end)))
            (old (get-text-property pos 'invisible)))
        (put-text-property pos next 'invisible
                           (if old (cons fold (ensure-list old)) fold))
        (setq pos next)))))

(defun claude-transcript-expand-attach (text)
  "Draw the expand answer TEXT under its item and return non-nil.
Nil when TEXT is no answer or its item is not in the buffer."
  (when-let* ((key (claude-transcript-expand-marker text))
              (item (claude-transcript-expand--live key)))
    (let* ((inhibit-read-only t)
           (end (plist-get item :end))
           (prefix (or (get-text-property (1- end) 'line-prefix) ""))
           (indent (concat prefix "   "))
           (fold (claude-transcript-expand--fold-symbol key))
           (body (string-trim (claude-transcript-expand-strip text)))
           (lines (split-string (claude-transcript--fmt-markdown body) "\n")))
      ;; A second answer replaces the first
      (when-let* ((old (plist-get item :block)))
        (delete-region (car old) (cdr old)))
      (save-excursion
        (goto-char end)
        (let ((start (point))
              (shown (not (memq fold (ensure-list buffer-invisibility-spec)))))
          (insert "\n" (propertize (neomoon-fold-glyph shown nil #'claude-transcript-expand-toggle)
                                'claude-transcript-expand-glyph key) " "
                  (car lines))
          (let ((rest (point)))
            (dolist (line (cdr lines)) (insert "\n" line))
            (claude-transcript-expand--hide rest (point) fold))
          (add-face-text-property start (point) 'claude-transcript-expand-body t)
          (add-text-properties start (point)
                               (list 'line-prefix indent 'wrap-prefix (concat indent "  ")
                                     'claude-transcript-expand-block key
                                     'keymap claude-transcript-expand-block-map))
          (put-text-property (1+ start) (+ start 2) 'keymap neomoon-fold-glyph-map)
          ;; The "▾ " glyph takes two columns, so the first line starts two
          ;; columns left of the rest and its bullet lines up with theirs.
          (put-text-property (1+ start) (+ start 3) 'line-prefix
                             (concat prefix " "))
          (puthash key (plist-put (plist-put item :sending nil)
                                  :block (cons (copy-marker start) (copy-marker (point))))
                   claude-transcript-expand--items)))
      t)))

(defun claude-transcript-expand-toggle (&optional key)
  "Fold or unfold the expand answer KEY, by default the one at point."
  (interactive)
  (when-let* ((key (or (and (stringp key) key)
                       (get-text-property (point) 'claude-transcript-expand-block)
                       (get-text-property (max (point-min) (1- (point)))
                                          'claude-transcript-expand-block)))
              (item (gethash key claude-transcript-expand--items))
              (block (plist-get item :block)))
    (let* ((fold (claude-transcript-expand--fold-symbol key))
           (hide (not (memq fold (ensure-list buffer-invisibility-spec))))
           (inhibit-read-only t))
      (if hide (add-to-invisibility-spec fold) (remove-from-invisibility-spec fold))
      (save-excursion
        (goto-char (car block))
        (when-let* ((match (text-property-search-forward 'claude-transcript-expand-glyph key t))
                    ((< (prop-match-beginning match) (cdr block))))
          (goto-char (prop-match-beginning match))
          (let ((props (text-properties-at (point))))
            (delete-char 1)
            (insert (apply #'propertize (neomoon-fold-glyph (not hide) nil #'claude-transcript-expand-toggle)
                           props))))))))

(provide 'claude-transcript-expand)
;;; claude-transcript-expand.el ends here
