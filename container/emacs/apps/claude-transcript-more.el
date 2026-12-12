;;; claude-transcript-more.el --- Folds the agent writes: ```more blocks -*- lexical-binding: t -*-

;; A fenced block with language `more' right after a bullet or paragraph is detail of
;; that line.  The line (the summary) ends in a dim ▸ and the block is folded under it;
;; TAB, za or a click on the summary or the glyph opens it (▾), indented and dim.
;; Elsewhere (terminal, phone) it reads as a plain code block labelled more.
;;
;; A fold's key is its message and its text, so it keeps its state across renders:
;; the open ones are in `claude-transcript-more--open', and each fold has two
;; invisibility symbols, one hiding the closed look and one the open look.

;;; Code:

(require 'subr-x)
(require 'neomoon-fold)

(declare-function claude-transcript--fmt-markdown "claude-transcript")
(defvar claude-transcript--widget-message)

(defface claude-transcript-more-arrow '((t (:inherit claude-transcript-more :height 1.6)))
  "The fold arrow of a `more' summary line: larger than the text, so it is easy to
see and hit."
  :group 'claude-transcript)

(defface claude-transcript-more '((t (:inherit shadow)))
  "Face of a fold's glyph and its body."
  :group 'claude-transcript)

(defvar-local claude-transcript-more--open nil
  "Keys of the folds opened in this buffer.")

(defvar-keymap claude-transcript-more-map
  :doc "Keys on a fold's summary and body."
  "TAB" #'claude-transcript-more-toggle
  "<tab>" #'claude-transcript-more-toggle
  "z a" #'claude-transcript-more-toggle
  "<mouse-1>" #'mouse-set-point
  "<double-mouse-1>" #'claude-transcript-more-toggle)
(require 'widgetry-click)
(widgetry-click-bind claude-transcript-more-map)

(defun claude-transcript-more--symbols (key)
  "The symbols of fold KEY: (HIDDEN-WHEN-OPEN . HIDDEN-WHEN-CLOSED)."
  (cons (intern (concat "claude-transcript-more-open:" key))
        (intern (concat "claude-transcript-more-closed:" key))))

(defun claude-transcript-more--show (key open)
  "Show fold KEY OPEN or closed in this buffer."
  (pcase-let ((`(,when-open . ,when-closed) (claude-transcript-more--symbols key)))
    (remove-from-invisibility-spec (if open when-closed when-open))
    (add-to-invisibility-spec (if open when-open when-closed))))

(defun claude-transcript-more--key (body)
  (format "%s/%s" (or claude-transcript--widget-message "-")
          (substring (md5 body) 0 10)))

(defun claude-transcript-more--mark (string key)
  "Give STRING the fold keys of KEY where it has no keymap of its own."
  (let ((pos 0))
    (while (< pos (length string))
      (let ((next (or (next-single-property-change pos 'keymap string) (length string))))
        (add-text-properties pos next (list 'claude-transcript-more key) string)
        (unless (get-text-property pos 'keymap string)
          (add-text-properties pos next (list 'keymap claude-transcript-more-map) string))
        (setq pos next)))
    string))

(defun claude-transcript-more-summary (summary body)
  "SUMMARY (prose ending in a newline) with BODY folded under its last line.
Return the two as one string."
  (let* ((key (claude-transcript-more--key body))
         (symbols (claude-transcript-more--symbols key))
         (summary (string-remove-suffix "\n" summary))
         (line (1+ (or (string-match-p "\n[^\n]*\\'" summary) -1)))
         (open (member key claude-transcript-more--open))
         (text (string-trim-right (claude-transcript--fmt-markdown (string-trim body))))
         (folded (concat (replace-regexp-in-string "^" "  " text) "\n")))
    (claude-transcript-more--show key open)
    (add-face-text-property 0 (length folded) 'claude-transcript-more t folded)
    (put-text-property 0 (length folded) 'invisible (cdr symbols) folded)
    (setq folded (concat "\n" folded))
    (concat (substring summary 0 line)
            (claude-transcript-more--mark
             (concat (substring summary line)
                     (propertize (concat " " (neomoon-fold-glyph nil 'claude-transcript-more-arrow #'claude-transcript-more-toggle))
                                 'invisible (car symbols))
                     (propertize (concat " " (neomoon-fold-glyph t 'claude-transcript-more-arrow #'claude-transcript-more-toggle))
                                 'invisible (cdr symbols)))
             key)
            (claude-transcript-more--mark folded key))))

(defun claude-transcript-more-toggle (&optional event)
  "Open or close the fold at point, or at the click EVENT."
  (interactive (list last-nonmenu-event))
  (let* ((pos (if (mouse-event-p event) (posn-point (event-start event)) (point)))
         (key (and (integer-or-marker-p pos) (get-text-property pos 'claude-transcript-more))))
    (when key
      (let ((open (not (member key claude-transcript-more--open))))
        (setq claude-transcript-more--open
              (if open (cons key claude-transcript-more--open)
                (delete key claude-transcript-more--open)))
        (claude-transcript-more--show key open)))))

(defun claude-transcript-more--fence (language fence code prev)
  "PREV with the ```more block folded under it (the point `md-fence-detail'), else nil."
  (and (equal language "more")
       (let ((indent (progn (string-match "\\`[ \t]*" fence) (match-string 0 fence))))
         (claude-transcript-more-summary
          prev (replace-regexp-in-string (concat "^" (regexp-quote indent)) "" code)))))

(provide 'claude-transcript-more)
;;; claude-transcript-more.el ends here
