;;; claude-transcript-emphasis.el --- Emphasis hierarchy for the transcript's Markdown -*- lexical-binding: t; -*-

;; This is free and unencumbered software released into the public domain.

;;; Commentary:

;; An optional, richer look for the assistant's Markdown, off by default
;; (`claude-transcript-emphasis').  Every face inherits what the theme styles
;; (font-lock, link, success, warning, error, shadow); the few colours that are
;; blends of two theme colours are computed by `claude-transcript-emphasis-refresh'
;; and recomputed when a theme is enabled.
;;
;;   bold         weight and a slightly brighter foreground (remaps markdown-bold-face)
;;   italic       a subtle dim, *x* and _x_ (the plain renderer leaves them as typed)
;;   inline code  a distinct hue on a faint background (remaps markdown-inline-code-face)
;;   headings     a scale per level and an accent colour
;;   links        an accent, underlined and tinted only under the pointer
;;   numbers, hashes, times   quiet hues, found in plain text
;;   file paths   the code face
;;   lines opening with a check, a cross or a warning sign: coloured by meaning
;;   table headers  bold in the keyword colour
;;
;; On Neomacs (`neomacs-surface-create' bound) with the value t, the refresh adds
;; rounded corners to the code box and a gradient to headings; any other Emacs, and
;; the phone, get the plain faces.  `plain' forces the faces on Neomacs too.
;; Neomacs has no per-text glow or shader of its own (its effects belong to the cursor,
;; windows and surfaces), so the link's glow is the tinted hover background.

;;; Code:

(require 'color)
(require 'cl-lib)
(require 'face-remap)
(require 'subr-x)

(defvar claude-transcript-phone)
(defvar claude-transcript--widget-message)
(declare-function claude-transcript--face "claude-transcript")
(declare-function claude-transcript--fmt-markdown "claude-transcript")

(defgroup claude-transcript-emphasis nil
  "Emphasis faces of the transcript's Markdown."
  :group 'claude-transcript)

(defcustom claude-transcript-emphasis nil
  "Whether the transcript draws Markdown with the emphasis hierarchy.
nil is the plain look; `neomacs' (or t) the hierarchy, with Neomacs extras
where available; `plain' the hierarchy with faces only.  Messages drawn
before it changes keep their look until redrawn."
  :type '(choice (const :tag "Off" nil) (const :tag "Neomacs extras" neomacs)
                 (const :tag "Faces only" plain))
  :group 'claude-transcript-emphasis)

(defun claude-transcript-emphasis-on-p ()
  "Non-nil when the emphasis hierarchy is drawn."
  (and claude-transcript-emphasis t))

(defun claude-transcript-emphasis-neomacs-p ()
  "Non-nil when the Neomacs extras (rounded boxes, gradients) apply."
  (and (memq claude-transcript-emphasis '(t neomacs))
       (not claude-transcript-phone)
       (fboundp 'neomacs-surface-create)))

;;;; Faces

(defface claude-transcript-em-bold '((t :inherit bold))
  "Bold: stronger weight, a slightly brighter foreground." :group 'claude-transcript-emphasis)
(defface claude-transcript-em-italic '((t :inherit italic))
  "Italic: a subtle dim." :group 'claude-transcript-emphasis)
(defface claude-transcript-em-code '((t :inherit (font-lock-constant-face fixed-pitch)))
  "Inline code: its own hue on a faint background." :group 'claude-transcript-emphasis)
(defface claude-transcript-em-heading-1 '((t :inherit (bold font-lock-function-name-face) :height 1.35))
  "Heading level 1." :group 'claude-transcript-emphasis)
(defface claude-transcript-em-heading-2 '((t :inherit (bold font-lock-keyword-face) :height 1.2))
  "Heading level 2." :group 'claude-transcript-emphasis)
(defface claude-transcript-em-heading-3 '((t :inherit (bold font-lock-type-face) :height 1.08))
  "Heading level 3 and deeper." :group 'claude-transcript-emphasis)
(defface claude-transcript-em-number
  `((t :inherit ,(if (facep 'font-lock-number-face) 'font-lock-number-face 'font-lock-constant-face)))
  "A number, count, duration or time in plain text." :group 'claude-transcript-emphasis)
(defface claude-transcript-em-hash '((t :inherit (font-lock-preprocessor-face fixed-pitch)))
  "A commit hash in plain text." :group 'claude-transcript-emphasis)
(defface claude-transcript-em-path '((t :inherit claude-transcript-em-code))
  "A file path in plain text." :group 'claude-transcript-emphasis)
(defface claude-transcript-em-ok '((t :inherit success)) "A line opening with a check."
  :group 'claude-transcript-emphasis)
(defface claude-transcript-em-warn '((t :inherit warning)) "A line opening with a warning sign."
  :group 'claude-transcript-emphasis)
(defface claude-transcript-em-fail '((t :inherit error)) "A line opening with a cross."
  :group 'claude-transcript-emphasis)
(defface claude-transcript-em-link '((t :inherit link :underline nil))
  "A link at rest: the accent, no underline." :group 'claude-transcript-emphasis)
(defface claude-transcript-em-link-hover '((t :inherit link :underline t))
  "A link under the pointer: underlined and tinted." :group 'claude-transcript-emphasis)
(defface claude-transcript-em-table-header '((t :inherit (bold font-lock-keyword-face)))
  "A table's header row." :group 'claude-transcript-emphasis)

;;;; Computed colours

(defun claude-transcript-emphasis--colour (face attribute)
  "The RGB of ATTRIBUTE of FACE as a list, or nil when it is not a real colour."
  (let ((value (face-attribute face attribute nil t)))
    (and (stringp value) (color-name-to-rgb value))))

(defun claude-transcript-emphasis--mix (from to ratio)
  "The colour name RATIO of the way from the RGB FROM to the RGB TO."
  (apply #'color-rgb-to-hex
         (append (cl-mapcar (lambda (a b) (+ a (* ratio (- b a)))) from to) '(2))))

(defun claude-transcript-emphasis--set (face &rest attributes)
  "Set ATTRIBUTES on FACE, ignoring a renderer that does not know one."
  (condition-case nil
      (apply #'set-face-attribute face nil attributes)
    (error nil)))

(defun claude-transcript-emphasis-refresh (&rest _)
  "Compute the blended colours of the emphasis faces from the current theme."
  (when-let* ((fg (claude-transcript-emphasis--colour 'default :foreground))
              (bg (claude-transcript-emphasis--colour 'default :background)))
    (let* ((dark (< (apply #'+ bg) 1.5))
           (pole (if dark '(1.0 1.0 1.0) '(0.0 0.0 0.0)))
           (neomacs (claude-transcript-emphasis-neomacs-p))
           (code-bg (claude-transcript-emphasis--mix bg fg 0.09))
           (rounded `(:line-width -1 :color ,code-bg :corner-radius 4)))
      (claude-transcript-emphasis--set 'claude-transcript-em-bold
                                       :foreground (claude-transcript-emphasis--mix fg pole 0.18))
      (claude-transcript-emphasis--set 'claude-transcript-em-italic
                                       :foreground (claude-transcript-emphasis--mix fg bg 0.25))
      (claude-transcript-emphasis--set 'claude-transcript-em-code
                                       :background code-bg :box (and neomacs rounded))
      (dolist (face '(claude-transcript-em-number claude-transcript-em-hash))
        (when-let* ((own (claude-transcript-emphasis--colour face :foreground)))
          (claude-transcript-emphasis--set face :foreground (claude-transcript-emphasis--mix own bg 0.2))))
      (dolist (level '(1 2 3))
        (let* ((face (intern (format "claude-transcript-em-heading-%d" level)))
               (accent (claude-transcript-emphasis--colour face :foreground)))
          (when (and neomacs accent (= level 1))
            (claude-transcript-emphasis--set
             face :background-gradient
             `(:type linear :angle 0
               :stops ((0.0 . ,(claude-transcript-emphasis--mix bg accent 0.22))
                       (1.0 . ,(claude-transcript-emphasis--mix bg accent 0.0))))))))
      (when-let* ((link (claude-transcript-emphasis--colour 'link :foreground)))
        (claude-transcript-emphasis--set 'claude-transcript-em-link-hover
                                         :background (claude-transcript-emphasis--mix bg link 0.16))))))

(add-hook 'enable-theme-functions #'claude-transcript-emphasis-refresh)

(defvar-local claude-transcript-emphasis--remaps nil
  "The face remaps `claude-transcript-emphasis-remap' made in this buffer.")

(defun claude-transcript-emphasis-remap (&optional on)
  "Remap bold and inline code to the emphasis faces in this buffer when ON.
Without ON, follow `claude-transcript-emphasis'.  Remapping at display keeps the
faces stored in the text the plain ones, so the link and code checks hold."
  (mapc #'face-remap-remove-relative claude-transcript-emphasis--remaps)
  (setq claude-transcript-emphasis--remaps nil)
  (when (or on (and (null on) (claude-transcript-emphasis-on-p)))
    (claude-transcript-emphasis-refresh)
    (setq claude-transcript-emphasis--remaps
          (list (face-remap-add-relative 'markdown-bold-face 'claude-transcript-em-bold)
                (face-remap-add-relative 'markdown-inline-code-face 'claude-transcript-em-code)))))

;;;; What the text is made of

(defun claude-transcript-emphasis-heading-face (marks)
  "The face of a heading written with MARKS (a string of #)."
  (intern (format "claude-transcript-em-heading-%d" (min 3 (length marks)))))

(defun claude-transcript-emphasis--free-p (text from to)
  "Non-nil when TEXT from FROM to TO has no face, hidden part or link yet."
  (let ((pos from) (free t))
    (while (and free (< pos to))
      (when (or (get-text-property pos 'face text) (get-text-property pos 'invisible text)
                (get-text-property pos 'display text) (get-text-property pos 'claude-transcript-url text))
        (setq free nil))
      (setq pos (1+ pos)))
    free))

(defun claude-transcript-emphasis--paint (text regexp face &optional group predicate)
  "Put FACE on the unstyled matches of REGEXP (GROUP, default 0) in TEXT.
PREDICATE, when given, is called on the match data to veto a match."
  (let ((start 0) (group (or group 0)))
    (while (string-match regexp text start)
      (let ((from (match-beginning group)) (to (match-end group)))
        (when (and (claude-transcript-emphasis--free-p text from to)
                   (or (null predicate) (funcall predicate text from to)))
          (claude-transcript--face from to face text))
        (setq start (max (match-end 0) (1+ start)))))))

(defconst claude-transcript-emphasis--hash-re "\\_<[0-9a-f]\\{7,40\\}\\_>"
  "A commit hash: 7 to 40 hex digits.")

(defun claude-transcript-emphasis--hash-p (text from to)
  "Non-nil when TEXT from FROM to TO has a digit and a letter (not a word)."
  (let ((s (substring-no-properties text from to)))
    (and (string-match-p "[0-9]" s) (string-match-p "[a-f]" s))))

(defconst claude-transcript-emphasis--path-re
  (concat "\\(?:\\(?:~\\|\\.\\.?\\)?/[[:alnum:]_.@+-]+\\(?:/[[:alnum:]_.@+-]+\\)*"
          "\\|[[:alnum:]_.-]+\\(?:/[[:alnum:]_.@+-]+\\)+\\)\\(?::[0-9]+\\)?")
  "A file path: absolute, home or dot relative, or relative with a slash.")

(defun claude-transcript-emphasis--path-p (text from to)
  "Non-nil when TEXT from FROM to TO is a file path, not a URL or a fraction."
  (let ((before (and (> from 0) (aref text (1- from)))))
    (and (not (and before (or (memq before '(?: ?/ ?. ?-)) (<= ?0 before ?9)
                              (<= ?a before ?z) (<= ?A before ?Z))))
         ;; one slash and no dot or leading slash/tilde: "and/or", "w/o", "2/3"
         (let ((s (substring-no-properties text from to)))
           (or (string-match-p "\\`[~./]" s) (string-match-p "\\.[[:alpha:]][[:alnum:]]*\\(?::[0-9]+\\)?\\'" s)
               (> (seq-count (lambda (c) (eq c ?/)) s) 1))))))

(defconst claude-transcript-emphasis--number-re
  (concat "\\_<\\(?:[0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}\\(?:T[0-9:.]+Z?\\)?"
          "\\|[0-9]\\{1,2\\}:[0-9]\\{2\\}\\(?::[0-9]\\{2\\}\\)?"
          "\\|[0-9]+\\(?:[,._][0-9]+\\)*"
          "\\(?:ms\\|[smhd]\\|%\\|[kKMGT]i?B\\|x\\)?\\)\\_>\\|[0-9]%")
  "A date, a time, or a number with an optional unit.")

(defun claude-transcript-emphasis--number-p (text from _to)
  "Non-nil unless the number at FROM in TEXT is a list marker or part of a path."
  (let ((line-start (or (string-search "\n" (reverse (substring text 0 from))) from)))
    (not (or (and (string-match-p "\\`[ \t]*\\'" (substring text (- from line-start) from))
                  (< (1+ from) (length text)) (memq (aref text (min (1- (length text)) (+ from 1))) '(?. ?\))))
             (and (> from 0) (memq (aref text (1- from)) '(?/ ?- ?_ ?#)))))))

(defconst claude-transcript-emphasis--status
  '(("✓" . claude-transcript-em-ok) ("✗" . claude-transcript-em-fail)
    ("⚠" . claude-transcript-em-warn))
  "The glyphs that open a status line, with the face of each.")

(defun claude-transcript-emphasis--status-lines (text)
  "Colour the lines of TEXT that open with a status glyph, the glyph bold."
  (dolist (entry claude-transcript-emphasis--status)
    (let ((start 0)
          (re (format "^[ \t]*\\(?:[-*+][ \t]+\\)?\\([%s]\\)[^\n]*" (car entry))))
      (while (string-match re text start)
        (let ((glyph (match-beginning 1)) (from (match-beginning 0)) (to (match-end 0)))
          (when (claude-transcript-emphasis--free-p text glyph (1+ glyph))
            (claude-transcript--face glyph to (cdr entry) text)
            (add-face-text-property glyph (1+ glyph) 'bold nil text)
            (ignore from))
          (setq start (max to (1+ start))))))))

(defun claude-transcript-emphasis-italic (text)
  "Put the italic face on the *x* and _x_ spans of TEXT and hide their markers."
  (dolist (re '("\\(?:\\`\\|[^[:alnum:]*]\\)\\(\\*\\)[^*[:space:]\n]\\(?:[^*\n]*[^*[:space:]\n]\\)?\\(\\*\\)\\(?:[^[:alnum:]*]\\|\\'\\)"
                "\\(?:\\`\\|[^[:alnum:]_]\\)\\(_\\)[^_[:space:]\n]\\(?:[^_\n]*[^_[:space:]\n]\\)?\\(_\\)\\(?:[^[:alnum:]_]\\|\\'\\)"))
    (let ((start 0))
      (while (string-match re text start)
        (let ((from (match-beginning 1)) (to (match-end 2)))
          (when (claude-transcript-emphasis--free-p text from to)
            (claude-transcript--face from to 'claude-transcript-em-italic text)
            (put-text-property from (1+ from) 'invisible 'claude-transcript-markup text)
            (put-text-property (1- to) to 'invisible 'claude-transcript-markup text))
          (setq start (max (1- (match-end 0)) (1+ start))))))))

(defun claude-transcript-emphasis-detect (text)
  "Return TEXT with its italics, status lines, paths, hashes and numbers styled.
Only text with no face, link or hidden part yet is touched, so code, links
and headings keep theirs.  A no-op unless `claude-transcript-emphasis' is on."
  (when (and (claude-transcript-emphasis-on-p) (<= (length text) 20000))
    (setq text (copy-sequence text))
    (claude-transcript-emphasis-italic text)
    (claude-transcript-emphasis--status-lines text)
    (claude-transcript-emphasis--paint text claude-transcript-emphasis--path-re
                                       'claude-transcript-em-path nil #'claude-transcript-emphasis--path-p)
    (claude-transcript-emphasis--paint text claude-transcript-emphasis--hash-re
                                       'claude-transcript-em-hash nil #'claude-transcript-emphasis--hash-p)
    (claude-transcript-emphasis--paint text claude-transcript-emphasis--number-re
                                       'claude-transcript-em-number nil #'claude-transcript-emphasis--number-p))
  text)

(provide 'claude-transcript-emphasis)
;;; claude-transcript-emphasis.el ends here
