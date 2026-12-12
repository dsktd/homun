;;; claude-transcript-faces.el --- Faces, kinds and row decoration of the transcript -*- coding: utf-8; lexical-binding: t -*-

;; SPDX-License-Identifier: Unlicense

;;; Commentary:

;; The group, every face and option, and the helpers that bar, indent and decorate a row. No buffer state.
;; Split from claude-transcript.el.

;;; Code:

(require 'cl-lib)
(require 'text-property-search)
(require 'neomoon-paths)
(require 'color)
(require 'iso8601)
(require 'subr-x)
(require 'markdown-mode nil t)

;; The markdown faces must exist without markdown-mode: when it fails to load,
;; inline code, bold and headings would otherwise draw as plain text with their markers
(unless (facep 'markdown-inline-code-face)
  (defface markdown-inline-code-face '((t :inherit (fixed-pitch font-lock-constant-face)))
    "Inline code, when markdown-mode is not loaded." :group 'claude-transcript))
(unless (facep 'markdown-bold-face)
  (defface markdown-bold-face '((t :inherit bold))
    "Bold text, when markdown-mode is not loaded." :group 'claude-transcript))
(unless (facep 'markdown-header-face)
  (defface markdown-header-face '((t :inherit (bold font-lock-function-name-face)))
    "Headings, when markdown-mode is not loaded." :group 'claude-transcript))

;;;; Customization

(defgroup claude-transcript nil
  "Live viewer for Claude Code session transcripts."
  :group 'tools
  :prefix "claude-transcript-")

(defcustom claude-transcript-projects-directory
  (expand-file-name "~/.local/share/claude/claude/projects/")
  "Directory holding one directory of session files per project."
  :group 'claude-transcript
  :type 'directory)

(defcustom claude-transcript-result-lines 30
  "Number of lines of a tool result shown before it is truncated."
  :group 'claude-transcript
  :type 'natnum)

;; Fontified through the real major modes, so the colours come from the theme.
(defcustom claude-transcript-fontify-limit 20000
  "Longest text in characters that is fontified; longer text stays plain."
  :group 'claude-transcript
  :type 'natnum)

(defcustom claude-transcript-language-modes
  '(("rust" rust-mode rust-ts-mode) ("rs" rust-mode rust-ts-mode) ("python" python-mode python-ts-mode)
    ("py" python-mode python-ts-mode)
    ("sh" sh-mode) ("bash" sh-mode) ("shell" sh-mode) ("console" sh-mode)
    ("zsh" sh-mode)
    ("nu" nushell-ts-mode nushell-mode nu-mode) ("nushell" nushell-ts-mode nushell-mode nu-mode)
    ("kotlin" kotlin-mode kotlin-ts-mode) ("kt" kotlin-mode kotlin-ts-mode)
    ("nix" nix-mode nix-ts-mode)
    ("elisp" emacs-lisp-mode) ("emacs-lisp" emacs-lisp-mode)
    ("lisp" lisp-mode)
    ("json" js-json-mode json-ts-mode) ("toml" toml-ts-mode conf-toml-mode)
    ("yaml" yaml-mode yaml-ts-mode) ("yml" yaml-mode yaml-ts-mode)
    ("c" c-mode) ("cpp" c++-mode) ("c++" c++-mode)
    ("go" go-mode go-ts-mode) ("lua" lua-mode lua-ts-mode)
    ("diff" diff-mode) ("patch" diff-mode)
    ("js" js-mode js-ts-mode) ("javascript" js-mode js-ts-mode)
    ("ts" typescript-ts-mode) ("typescript" typescript-ts-mode)
    ("kdl" kdl-ts-mode kdl-mode conf-unix-mode))
  "Alist of a code fence language tag to the major modes to try, in order.
A tag listed here is a known alias: with none of its modes present the block
stays plain, without an alarm."
  :group 'claude-transcript
  :type '(alist :key-type string :value-type (repeat function)))

(defcustom claude-transcript-tail-turns 200
  "Number of the last turns rendered on open and on refresh.
Earlier turns are loaded from the button at the top."
  :group 'claude-transcript
  :type 'natnum)

(defcustom claude-transcript-first-turns 20
"Number of the last turns rendered at once when a buffer starts following a
session; the rest of `claude-transcript-tail-turns' follows when Emacs is idle.
A full render of the tail takes seconds, the first screen a tenth of that.
0 renders the whole tail at once."
  :group 'claude-transcript
  :type 'natnum)

(defcustom claude-transcript-poll-interval 2
  "Seconds between checks for new entries without file notification."
  :group 'claude-transcript
  :type 'number)

(defcustom claude-transcript-system-subtypes
  '("compact_boundary" "away_summary" "informational" "local_command")
  "Subtypes of system entries shown as notes."
  :group 'claude-transcript
  :type '(repeat string))

;;;; Faces

;; Every visual detail is a face, so M-x customize-face restyles it live.
;; Faces inherit within their group: changing a body face restyles its header.

(defgroup claude-transcript-faces nil
  "Faces of the Claude Code transcript viewer."
  :group 'claude-transcript)

;; You

(defface claude-transcript-you-body
  '((((type tty) (background light)) :foreground "black" :background "grey95" :extend t)
    (((type tty) (background dark)) :foreground "grey90" :background "grey15" :extend t)
    (t :inherit fringe :extend t))
  "Your messages: full-width background, also under their indent and the
indent of their wrapped list items.  A terminal frame names the colours of both
sides, so a terminal whose background Emacs misjudged still shows readable text."
  :group 'claude-transcript-faces)

(defface claude-transcript-you-header
  '((((type tty) (background light)) :foreground "black" :background "grey85" :extend t)
    (((type tty) (background dark)) :foreground "grey90" :background "grey25" :extend t)
    (t :inherit (claude-transcript-you-body secondary-selection) :extend t))
  "Your name row, all of it: name, gaps, time and the indent up to the bar.
Inherits `claude-transcript-you-body'; a shade lighter."
  :group 'claude-transcript-faces)

(defface claude-transcript-name-emoji
  '((t :height 1.25))
  "The size of the emoji in a name row; the name, time and bar keep theirs."
  :group 'claude-transcript-faces)

(defface claude-transcript-you-name
  '((t :inherit (bold font-lock-keyword-face)))
  "The \"You\" label in your name row."
  :group 'claude-transcript-faces)

(defface claude-transcript-you-prompt
  '((t :inherit claude-transcript-you-body))
  "The first line of your prompt, under the name row."
  :group 'claude-transcript-faces)

(defface claude-transcript-you-bar
  '((t :inherit font-lock-keyword-face :inverse-video t))
  "The solid left bar of your messages and their name row.
Inverse video: the foreground colour fills the bar, which joins the rows."
  :group 'claude-transcript-faces)

;; Claude

(defface claude-transcript-claude-body
  '((t :inherit default :extend t))
  "Claude's text replies: full-width background, also under their indent and
the indent of their wrapped list items."
  :group 'claude-transcript-faces)

(defface claude-transcript-claude-header
  '((((type tty) (background light)) :foreground "black" :background "grey90" :extend t)
    (((type tty) (background dark)) :foreground "grey90" :background "grey20" :extend t)
    (t :inherit (claude-transcript-claude-body secondary-selection) :extend t))
  "Claude's name row, all of it: name, gaps, time and the indent up to the bar.
Inherits `claude-transcript-claude-body'; a shade lighter."
  :group 'claude-transcript-faces)

(defface claude-transcript-claude-name
  '((t :inherit (bold font-lock-function-name-face)))
  "The assistant's label in its name row.
The colour of the speaker is remapped onto this face."
  :group 'claude-transcript-faces)

(defface claude-transcript-claude-bar
  '((t :inherit font-lock-function-name-face :inverse-video t))
  "The solid left bar of Claude's text and its name row.
The colour of the speaker is remapped onto this face."
  :group 'claude-transcript-faces)

;; Three tiers: furniture (structure), content (tool and note text), and
;; `claude-transcript-printing' (a reply still arriving); the faces below inherit one.

(defface claude-transcript-furniture
  '((t :inherit shadow))
  "Structure: bars, rules, timestamps and dividers."
  :group 'claude-transcript-faces)

(defface claude-transcript-content
  '((t :inherit default :weight light))
  "Content of tool calls and notes: headings and text, a tier above the furniture."
  :group 'claude-transcript-faces)

;; Tool calls

(defface claude-transcript-tool
  '((t :inherit claude-transcript-content))
  "Headings of tool calls other than shell commands, and the \"Result:\" label."
  :group 'claude-transcript-faces)

(defface claude-transcript-tool-name
  '((t :inherit font-lock-builtin-face))
  "The tool name in the heading of a tool call."
  :group 'claude-transcript-faces)

(defface claude-transcript-tool-bar
  '((t :inherit claude-transcript-furniture))
  "The dotted left bar of tool calls and their results."
  :group 'claude-transcript-faces)

(defface claude-transcript-result
  '((t :inherit claude-transcript-content :slant italic))
  "The text of an expanded tool call (input and result), dimmer than the calls."
  :group 'claude-transcript-faces)

(defface claude-transcript-error
  '((t :inherit error))
  "The \"Result:\" label of a tool result that is an error."
  :group 'claude-transcript-faces)

;; Shell commands

(defface claude-transcript-command
  '((t :inherit (markdown-code-face font-lock-string-face fixed-pitch) :extend t))
  "The heading row of a Bash call, all of it, with its indent up to the bar.
The background comes from the theme's code blocks, the colour from its strings."
  :group 'claude-transcript-faces)

(defface claude-transcript-code
  '((t :inherit (markdown-code-face fixed-pitch) :extend t))
  "A fenced code block in a message: its background runs to the window edge."
  :group 'claude-transcript-faces)

(defface claude-transcript-code-label
  '((t :inherit (shadow claude-transcript-code) :height 0.85))
  "The language of a fenced code block, shown in place of its opening fence."
  :group 'claude-transcript-faces)

(defface claude-transcript-table-rule
  '((t :inherit claude-transcript-furniture))
  "The rules and column separators of a drawn Markdown table."
  :group 'claude-transcript-faces)

(defface claude-transcript-command-prompt
  '((t :inherit (bold claude-transcript-command)))
  "The \"$\" before the command in a Bash call's heading."
  :group 'claude-transcript-faces)

(defface claude-transcript-command-comment
  '((t :inherit claude-transcript-content))
  "The description after the command in a Bash call's heading."
  :group 'claude-transcript-faces)

(defface claude-transcript-command-bar
  '((t :inherit claude-transcript-tool-bar))
  "The left bar of a Bash call's heading row."
  :group 'claude-transcript-faces)

;; Agents: the state chip on the heading of an Agent call

(defface claude-transcript-agent-done
  '((t :inherit widgetry-status-done))
  "The chip of a background agent that finished."
  :group 'claude-transcript-faces)

(defface claude-transcript-agent-failed
  '((t :inherit widgetry-status-failed))
  "The chip of a background agent that failed."
  :group 'claude-transcript-faces)

(defface claude-transcript-agent-stopped
  '((t :inherit widgetry-status-stopped))
  "The chip of a background agent that was stopped or killed."
  :group 'claude-transcript-faces)

(defface claude-transcript-agent-waiting
  '((t :inherit warning))
  "The chip of a background agent waiting on background work of its own."
  :group 'claude-transcript-faces)

(defface claude-transcript-agent-running
  '((t :inherit widgetry-status-pending))
  "The chip of a background agent that has not finished yet."
  :group 'claude-transcript-faces)

;; Notes and the rest

(defface claude-transcript-note
  '((t :inherit claude-transcript-content))
  "Headings of hand-offs, channel messages, thinking and system notes."
  :group 'claude-transcript-faces)

(defface claude-transcript-printing
  '((t :inherit default :slant italic))
  "Reply prose still streaming: italic, so it is no note; normal once settled."
  :group 'claude-transcript-faces)

(defface claude-transcript-note-bar
  '((t :inherit claude-transcript-furniture))
  "The dotted left bar of hand-offs, thinking and notes."
  :group 'claude-transcript-faces)

(defface claude-transcript-time
  '((t :inherit claude-transcript-furniture))
  "Timestamps in name rows, and the hints \"(no result yet)\" and \"[load ...]\"."
  :group 'claude-transcript-faces)

;; Search

(defface neomoon-transcript-unread-divider
  '((t :inherit claude-transcript-furniture))
  "The quiet line above the first reply that arrived out of sight."
  :group 'claude-transcript-faces)

(defface claude-transcript-search-match
  '((t :inherit match))
  "The matched text in a search result snippet."
  :group 'claude-transcript-faces)

;;;; Buffers

(defun claude-transcript-buffer-p (&optional buffer)
  "Non-nil when BUFFER, default the current one, shows a transcript."
  (with-current-buffer (or buffer (current-buffer))
    (derived-mode-p 'claude-transcript-mode)))

(defvar-local claude-transcript--file nil
  "Session file shown in this buffer.")

(defun claude-transcript-file (&optional buffer)
  "The session file BUFFER, default the current one, shows, or nil."
  (buffer-local-value 'claude-transcript--file (or buffer (current-buffer))))

;;;; Kinds

(defconst claude-transcript--kinds
  '((you "▌" claude-transcript-you-bar "  "
         claude-transcript-you-body claude-transcript-you-body)
    (claude "▌" claude-transcript-claude-bar "  "
            claude-transcript-claude-body claude-transcript-claude-body)
    (tool "┊" claude-transcript-tool-bar " " nil nil)
    (result "┊" claude-transcript-tool-bar "   " claude-transcript-result nil)
    (note "┆" claude-transcript-note-bar " " nil nil))
  "Alist of a kind of content to (BAR BAR-FACE INDENT TEXT-FACE INDENT-FACE).
It is its left margin and the faces its text and its indent get.")

(defun claude-transcript--indent (string face)
  "STRING, spaces, in FACE: the one place that styles an indent or a gap."
  (propertize string 'face face))

(defun claude-transcript--margin (bar bar-face indent indent-face)
  "The left margin: BAR in BAR-FACE, then INDENT in INDENT-FACE."
  (concat (claude-transcript--bar bar bar-face)
          (claude-transcript--indent indent indent-face)))

(defun claude-transcript--decorate (start end kind)
  "Give START to END the left margin and the faces of KIND.

The margin is a `line-prefix' and a `wrap-prefix', so wrapped lines keep it.
Rows marked by `claude-transcript--row' get their own indent and bar."
  (pcase-let* ((`(,bar ,bar-face ,indent ,text-face ,indent-face)
                (alist-get kind claude-transcript--kinds))
               ;; A font without the bar (the phone's has no U+250A) shows a box: use |
               (bar (if (char-displayable-p (aref bar 0)) bar "|"))
               (prefix (claude-transcript--margin bar bar-face indent indent-face)))
    (put-text-property start end 'line-prefix prefix)
    (put-text-property start end 'wrap-prefix prefix)
    (save-excursion
      (goto-char start)
      (let (match)
        (while (setq match (text-property-search-forward 'claude-transcript-row nil
                                                         (lambda (_ v) v)))
          (when (< (prop-match-beginning match) end)
            (pcase-let* ((`(,row-face . ,row-bar) (prop-match-value match))
                         (row (claude-transcript--margin bar (or row-bar bar-face)
                                                         indent row-face))
                         (row-end (min end (prop-match-end match))))
              (put-text-property (prop-match-beginning match) row-end 'line-prefix row)
              (put-text-property (prop-match-beginning match) row-end 'wrap-prefix row))))))
    (claude-transcript--hang-items start end prefix indent-face)
    (when text-face
      (add-face-text-property start end text-face t))))

(defun claude-transcript--bar (bar face)
  "The left bar BAR in FACE, as a string for `line-prefix'.

A solid bar (▌) is a stretch of space; FACE is inverse video, which fills the
whole line height, so rows join without gaps.  A glyph alone stops short."
  (if (equal bar "▌")
      (propertize " " 'face face 'display '(space :width 0.5))
    (propertize bar 'face face)))

(defun claude-transcript--row (heading face &optional bar-face)
  "Return HEADING, a row, on the background FACE.
The row is marked, so `claude-transcript--decorate' gives its indent FACE
too, and its bar BAR-FACE when that is not the kind's."
  (let ((heading (copy-sequence heading)))
    (add-face-text-property 0 (length heading) face t heading)
    (put-text-property 0 (length heading) 'claude-transcript-row (cons face bar-face) heading)
    heading))

(defun claude-transcript--hang-items (start end prefix &optional face)
  "Indent the wrapped lines of list items from START to END under their text.
PREFIX is the margin every line starts with; the indent takes FACE."
  (save-excursion
    (goto-char start)
    (while (re-search-forward "^\\([ \t]*\\(?:[-*+]\\|[0-9]+[.)]\\)[ \t]+\\)" end t)
      (put-text-property (line-beginning-position) (min end (1+ (line-end-position)))
                         'wrap-prefix
                         (concat prefix
                                 (claude-transcript--indent
                                  (make-string (string-width (match-string 1)) ?\s)
                                  face))))))

(defmacro claude-transcript--decorating (kind &rest body)
  "Run BODY, which inserts, and give what it inserted the bar of KIND."
  (declare (indent 1))
  `(let ((start (point)))
     (prog1 (progn ,@body)
       (claude-transcript--decorate start (point) ,kind))))

(defface claude-transcript-device
  '((t :inherit shadow))
  "The device marker after \"You\"."
  :group 'claude-transcript-faces)

;;;; Format

(defun claude-transcript--fmt-line (text &optional width)
  "Return the first non-empty line of TEXT, cut to WIDTH."
  (truncate-string-to-width
   (or (seq-find (lambda (line) (not (string-blank-p line)))
                 (split-string (or text "") "\n"))
       "")
   (or width 120) nil nil "…"))

(defun claude-transcript--after-name (text)
  "Return TEXT set two columns after what is before it, or \"\" when empty."
  (if (string-empty-p text) "" (concat (propertize "  " 'face 'claude-transcript-time) text)))

(defun claude-transcript--fmt-time (timestamp)
  "Return TIMESTAMP, an ISO 8601 string, as local time."
  (if timestamp
      (propertize (format-time-string "%H:%M" (encode-time (iso8601-parse timestamp)))
                  'face 'claude-transcript-time)
    ""))

(provide 'claude-transcript-faces)
;;; claude-transcript-faces.el ends here
