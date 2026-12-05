;;; neomoon-facelift.el --- Facelift: a colour per speaker on a calm grey -*- lexical-binding: t -*-
;; SPDX-License-Identifier: Unlicense
;;; Commentary:
;; A colour per speaker (the user saturated orange, the manager deep blue, another role its own
;; role colour) on the bar and the name only; tools grey; every agent state its own hue; links blue
;; and underlined, shell commands plain code on a card.  Palette: the Penpot design's direction B
;; on A's greys.  Prose keeps the default mono font: Neomacs does not kern
;; proportional text.
;;
;; Baseline, not a mode: loading this file (desktop, and the phone in `homun-remote-start')
;; enables a custom theme layered over the current one and adds layout advice on the transcript
;; and the board.  Both are idempotent, so a reload costs no global redraw.  Widgets keep their
;; GPU look: widgetry recomputes its colours from the faces on `enable-theme-functions'.
;;
;; The hex colours below are the theme itself, the documented exception to "inherit the theme"
;; (docs/emacs-ui.md, rule 7): this is a theme.
;;; Code:

(require 'cl-lib)
(require 'subr-x)

(defconst neomoon-facelift-palette
  '((bg . "#14161a") (surf . "#1f2228") (line . "#2c3038") (text . "#e8eaed") (dim . "#a3a9b3")
    (you . "#ff9e4a") (manager . "#4f8dff") (link . "#8ab4f8") (code . "#d6dae0")
    (done . "#8bd49c") (run . "#b9a2f2") (wait . "#d9c56a") (err . "#f4877f"))
  "The facelift's colours by role.")

(defun neomoon-facelift-colour (name)
  "The palette colour NAME (a symbol of `neomoon-facelift-palette')."
  (alist-get name neomoon-facelift-palette))

(deftheme neomoon-facelift "Facelift: a colour per speaker, on a calm grey.")

(let-alist neomoon-facelift-palette
  (let ((bg .bg) (surf .surf) (line .line) (text .text) (dim .dim) (you .you) (manager .manager)
        (link .link) (code .code) (done .done) (run .run) (wait .wait) (err .err))
    (custom-theme-set-faces
     'neomoon-facelift
     ;; Ground: A's grey, no pure black or white
     `(default ((t :background ,bg :foreground ,text)))
     `(fringe ((t :background ,bg)))
     `(shadow ((t :foreground ,dim)))
     `(success ((t :foreground ,done)))
     `(warning ((t :foreground ,wait)))
     `(error ((t :foreground ,err)))
     ;; The slim bars: the view picker's header line and the label below each window, on the card grey
     `(header-line ((t :background ,surf :foreground ,text :box (:line-width (1 . 3) :color ,surf) :underline nil)))
     `(header-line-active ((t :inherit header-line :height 1.0 :background ,surf :foreground ,text :box (:line-width (1 . 3) :color ,surf))))
     `(header-line-inactive ((t :inherit header-line :height 1.0 :background ,surf :foreground ,dim :box (:line-width (1 . 3) :color ,surf))))
     `(tab-line ((t :inherit default :height 1.0 :background ,bg :foreground ,dim :box nil)))
     `(mode-line ((t :inherit default :height 1.0 :foreground ,dim :overline nil :box nil)))
     `(mode-line-inactive ((t :inherit default :height 1.0 :foreground ,dim :overline nil :box nil)))
     `(window-divider ((t :foreground ,line)))
     `(window-divider-first-pixel ((t :foreground ,line)))
     `(window-divider-last-pixel ((t :foreground ,line)))
     ;; Speakers: colour on the left bar and the name only; header bands lose their fills
     `(claude-transcript-you-body ((t :inherit default :extend t)))
     `(claude-transcript-you-header ((t :inherit default :extend t)))
     `(claude-transcript-you-name ((t :inherit bold :foreground ,you :height 0.85)))
     `(claude-transcript-you-bar ((t :inherit nil :foreground ,you :inverse-video t)))
     `(claude-transcript-claude-body ((t :inherit default :extend t)))
     `(claude-transcript-claude-header ((t :inherit default :extend t)))
     `(claude-transcript-claude-name ((t :inherit bold :foreground ,manager :height 0.85)))
     `(claude-transcript-claude-bar ((t :inherit nil :foreground ,manager :inverse-video t)))
     ;; The emoji over the 0.85 name stays under a plain line (1.25 made it 1.06), so a name
     ;; row with an emoji or avatar is as tall as one without
     `(claude-transcript-name-emoji ((t :height 1.1)))
     ;; Board dividers: a session's line is coloured by its role (`neomoon-facelift--board-section')
     `(claude-board-container ((t :inherit bold :background ,surf :extend t)))
     `(claude-board-session ((t :inherit bold :overline ,line :extend t)))
     ;; Tools, results, thinking and notes: grey, no hue
     `(claude-transcript-tool ((t :inherit (shadow fixed-pitch) :height 0.75)))
     `(claude-transcript-tool-name ((t :inherit (bold fixed-pitch) :foreground ,dim :height 0.75)))
     `(claude-transcript-tool-bar ((t :foreground ,line)))
     `(claude-transcript-result ((t :inherit (shadow fixed-pitch) :slant italic :height 0.75)))
     `(claude-transcript-error ((t :foreground ,err)))
     `(claude-transcript-note ((t :inherit shadow)))
     `(claude-transcript-note-bar ((t :foreground ,line)))
     `(claude-transcript-time ((t :inherit shadow :height 0.75)))
     ;; Shell commands and code: plain text on a card, never the link blue
     `(claude-transcript-command ((t :inherit fixed-pitch :background ,surf :foreground ,code :extend t :box (:line-width (8 . 4) :color ,surf))))
     `(claude-transcript-command-prompt ((t :inherit bold :foreground ,dim)))
     `(claude-transcript-command-comment ((t :inherit shadow)))
     `(claude-transcript-command-bar ((t :foreground ,line)))
     `(claude-transcript-code ((t :inherit fixed-pitch :background ,surf :foreground ,code :extend t :box (:line-width (8 . 4) :color ,surf))))
     `(claude-transcript-code-label ((t :inherit shadow :height 0.85)))
     `(claude-transcript-table-rule ((t :inherit fixed-pitch :foreground ,line)))
     `(claude-transcript-em-code ((t :inherit fixed-pitch :background ,surf :foreground ,code)))
     `(claude-transcript-em-path ((t :inherit fixed-pitch :background ,surf :foreground ,code)))
     `(markdown-inline-code-face ((t :inherit fixed-pitch :background ,surf :foreground ,code)))
     `(claude-transcript-em-hash ((t :foreground ,dim)))
     `(claude-transcript-em-number ((t :foreground ,text)))
     `(claude-transcript-em-table-header ((t :inherit (bold fixed-pitch) :foreground ,text)))
     ;; Links: the one underlined blue
     `(claude-transcript-em-link ((t :foreground ,link :underline t)))
     `(claude-transcript-em-link-hover ((t :foreground ,link :underline t :weight bold)))
     `(neomoon-button-link ((t :inherit neomoon-button-base :foreground ,link :underline t)))
     ;; Agent cards and board states: one hue each
     `(claude-transcript-agent-running ((t :foreground ,run)))
     `(claude-transcript-agent-waiting ((t :foreground ,wait)))
     `(claude-transcript-agent-done ((t :foreground ,done)))
     `(claude-transcript-agent-failed ((t :foreground ,err)))
     `(claude-transcript-agent-stopped ((t :foreground ,dim)))
     `(widgetry-status-pending ((t :foreground ,run)))
     `(widgetry-status-done ((t :foreground ,done)))
     `(widgetry-status-failed ((t :foreground ,err)))
     `(widgetry-status-stopped ((t :foreground ,dim)))
     `(neomoon-activity-tool ((t :foreground ,dim)))
     `(neomoon-activity-running ((t :foreground ,run)))
     `(neomoon-activity-error ((t :foreground ,err))))))

(provide-theme 'neomoon-facelift)

;;;; Speakers
;; The manager speaks in its blue; another role keeps its role colour (the role settings).

(defun neomoon-facelift--speaker (style)
  "Filter a speaker or role STYLE plist: the manager in the palette's blue."
  (if (and style (equal (plist-get style :role) "manager"))
      (plist-put (copy-sequence style) :color (neomoon-facelift-colour 'manager))
    style))

(defun neomoon-facelift--role-style (orig key)
  "Around `neomoon-tools-role-style' (ORIG, KEY): the manager in blue."
  (when-let* ((style (funcall orig key)))
    (neomoon-facelift--speaker (plist-put (copy-sequence style) :role key))))

(defun neomoon-facelift--board-section (orig task &optional merged)
  "Around `claude-board--section-line' (ORIG, TASK, MERGED).
A session's divider line is in its speaker's colour."
  (let* ((line (funcall orig task merged))
         (role (plist-get task :role))
         (colour (and role (eq (plist-get task :kind) 'main) (fboundp 'neomoon-tools-role-style)
                      (plist-get (neomoon-tools-role-style (format "%s" role)) :color))))
    (when colour
      (add-face-text-property 0 (length line) (list :foreground colour) nil line))
    line))

;;;; Layout
;; Advice, so the engine is not edited.  Fonts and sizes are in the theme above.

(declare-function claude-transcript--text-of "claude-transcript")
(defvar claude-transcript--results)

(defun neomoon-facelift--gap (orig data)
  "Around `claude-transcript-view--print' (ORIG, DATA).
A padded node gets a taller blank line."
  (if (plist-get data :pad)
      (progn (insert (propertize "\n" 'face '(:height 1.7)))
             (funcall orig (plist-put (copy-sequence data) :pad nil)))
    (funcall orig data)))

(defun neomoon-facelift--bar (orig bar face)
  "Around `claude-transcript--bar' (ORIG, BAR, FACE).
The solid bar is 3 pixels."
  (if (equal bar "▌")
      (propertize " " 'face face 'display '(space :width (3)))
    (funcall orig bar face)))

(defun neomoon-facelift--margin (orig bar bar-face indent indent-face)
  "Around `claude-transcript--margin' (ORIG, BAR, BAR-FACE, INDENT, INDENT-FACE).
After a solid bar the indent is 10 pixels."
  (funcall orig bar bar-face
           (if (equal bar "▌") (propertize " " 'display '(space :width (10))) indent)
           indent-face))

(defun neomoon-facelift--after-name (orig text)
  "Around `claude-transcript--after-name' (ORIG, TEXT).
Time and mark flush right."
  (if (string-empty-p text)
      (funcall orig text)
    (concat (propertize " " 'display `(space :align-to (- right ,(1+ (string-width text)))))
            text)))

(defun neomoon-facelift--table (string)
  "Filter the return STRING of `claude-transcript--fmt-table'.
The table is set in the mono face."
  (when-let* ((shown (get-text-property 0 'display string)))
    (let ((shown (copy-sequence shown)))
      (add-face-text-property 0 (length shown) 'fixed-pitch nil shown)
      (put-text-property 0 (length string) 'display shown string)))
  string)

(defun neomoon-facelift--status (id)
  "A short status of tool call ID: its result line count, `error' or an ellipsis."
  (let* ((result (and id (hash-table-p claude-transcript--results)
                      (gethash id claude-transcript--results)))
         (text (and result (claude-transcript--text-of (alist-get 'content result))))
         (count (or (and result (plist-get (alist-get 'stub result) :lines-raw))
                    (length (split-string (string-trim-right (or text "")) "\n")))))
    (cond ((not result) "…")
          ((alist-get 'is_error result) "✗ error")
          (t (format "✓ %d line%s" count (if (= count 1) "" "s"))))))

(defun neomoon-facelift--aligned-p (row)
  "Whether ROW already has a right column: a space aligned to the right edge."
  (let ((i 0) found)
    (while (and i (not found) (< i (length row)))
      (let ((d (get-text-property i 'display row)))
        (setq found (and (eq (car-safe d) 'space) (plist-get (cdr d) :align-to))
              i (next-single-property-change i 'display row))))
    found))

(defun neomoon-facelift--tool-row (orig name input &optional id)
  "Around `claude-transcript--fmt-tool' (ORIG, NAME, INPUT, ID).
One line, the status flush right, unless the row has its status already."
  (let ((row (funcall orig name input id)))
    (if (or (equal name "Agent")        ; an agent already ends in its state chip
            (neomoon-facelift--aligned-p row))
        row
      (let* ((status (neomoon-facelift--status id))
             (room (max 20 (- (window-body-width) (string-width status) 6)))
             (mark (get-text-property 0 'claude-transcript-row row))
             (row (truncate-string-to-width (string-trim-right row "\n") room nil nil "…"))
             (tail (propertize
                    (concat (propertize " " 'display
                                        `(space :align-to (- right ,(1+ (string-width status)))))
                            status)
                    'face 'claude-transcript-time)))
        (when mark (put-text-property 0 (length tail) 'claude-transcript-row mark tail))
        (concat row tail)))))

(defconst neomoon-facelift--advice
  '((claude-transcript-view--print :around neomoon-facelift--gap)
    (claude-transcript--bar :around neomoon-facelift--bar)
    (claude-transcript--margin :around neomoon-facelift--margin)
    (claude-transcript--after-name :around neomoon-facelift--after-name)
    (claude-transcript--fmt-table :filter-return neomoon-facelift--table)
    (claude-transcript--fmt-tool :around neomoon-facelift--tool-row)
    (neomoon-tools-speaker :filter-return neomoon-facelift--speaker)
    (neomoon-tools-role-style :around neomoon-facelift--role-style)
    (claude-board--section-line :around neomoon-facelift--board-section))
  "Where the layout hooks in: (SYMBOL HOW FUNCTION).")

;; Baseline: advice and theme go on at load, both safe to repeat.  No redraw here: a live reload
;; redraws the kinds it touches, and a start has nothing drawn yet.
(pcase-dolist (`(,symbol ,how ,function) neomoon-facelift--advice)
  (advice-add symbol how function))
;; The facelift must never be lost: another theme loaded after it (init.el's first-frame reload of
;; modus-vivendi did) goes in front of it, and a face a theme does not reach stays on its default.
;; So its face specs are also set as override specs, which no theme replaces, and again after
;; every theme change, new frame and start.
(defvar neomoon-facelift--applying nil "Non-nil while `neomoon-facelift-apply' runs.")

(defun neomoon-facelift-apply (&rest _)
  "Make the facelift the front theme and its face specs current.  Safe to repeat."
  (unless neomoon-facelift--applying
    (let ((neomoon-facelift--applying t))
      (unless (eq (car (remq 'user custom-enabled-themes)) 'neomoon-facelift)
        (enable-theme 'neomoon-facelift))
      (pcase-dolist (`(,prop ,face ,_theme ,spec) (get 'neomoon-facelift 'theme-settings))
        (when (and (eq prop 'theme-face) (facep face))
          (face-spec-set face spec))))))

(neomoon-facelift-apply)
(dolist (hook '(enable-theme-functions disable-theme-functions after-make-frame-functions
                emacs-startup-hook server-after-make-frame-hook))
  (add-hook hook #'neomoon-facelift-apply -90))

(provide 'neomoon-facelift)
;;; neomoon-facelift.el ends here
