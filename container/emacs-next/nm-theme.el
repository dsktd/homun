;;; nm-theme.el --- Faces and the palette they share -*- lexical-binding: t -*-

;; Every face of the new tree is here, so a look changes in one file (P12:
;; calm by default).  The look is the desktop's: the old tree's facelift (a
;; colour per speaker on a calm grey) over modus-vivendi.  The palette is the
;; facelift's, colour for colour; tests/el-next/nm-theme-test.el fails when
;; the two drift.  A face carries no motion: effects are `nm-fx' (P8).
;;
;; The theme `nm-desk' sets the base faces the facelift sets (background,
;; header and mode lines, dividers), so a client looks like the desktop
;; before the document "look" arrives, and when it never does.

;;; Code:

(require 'cl-lib)

(defgroup nm nil "Neomoon next." :group 'applications)

(eval-and-compile           ; the faces below take their colours at compile time
  (defcustom nm-theme-palette
    '((bg . "#14161a") (surf . "#1f2228") (line . "#2c3038") (text . "#e8eaed") (dim . "#a3a9b3")
      (you . "#d77ae8") (manager . "#4f8dff") (link . "#8ab4f8") (code . "#d6dae0")
      (done . "#8bd49c") (run . "#b9a2f2") (wait . "#d9c56a") (err . "#f4877f"))
    "The colours of the look, by role: the facelift's palette."
    :type '(alist :key-type symbol :value-type color) :group 'nm)

  (defconst nm-theme--aliases '((accent . manager) (calm . dim) (warn . wait) (bad . err))
    "Roles named by what they mean to an effect, as palette roles.")

  (defun nm-theme-color (role)
    "The palette colour of ROLE."
    (alist-get (alist-get role nm-theme--aliases role) nm-theme-palette)))

(defcustom nm-reduced-motion (and (getenv "NEOMOON_REDUCED_MOTION") t)
  "Non-nil: nothing moves.  The one switch: no one-shot mark, no wisp.
On by default with $NEOMOON_REDUCED_MOTION set."
  :type 'boolean :group 'nm)

(defmacro nm-theme--defaces (&rest specs)
  "Define the faces of SPECS, each (NAME DOC . ATTRS); a palette role
symbol as a colour attribute is its colour."
  `(progn
     ,@(mapcar
        (lambda (s)
          (let ((attrs (cl-loop for (k v) on (cddr s) by #'cddr
                                append (list k (if (and (memq k '(:foreground :background))
                                                        (symbolp v))
                                                   (nm-theme-color v)
                                                 v)))))
            `(defface ,(car s) '((t ,@attrs)) ,(cadr s) :group 'nm)))
        specs)))

(nm-theme--defaces
 (nm-title "A view's heading line." :inherit bold :foreground dim)
 (nm-you "The name of the user's turn." :inherit bold :foreground you :height 0.85)
 (nm-name "The name of the assistant's reply." :inherit bold :foreground manager :height 0.85)
 (nm-time "Times, counts and statuses." :inherit shadow :height 0.75)
 (nm-tool "A tool row." :inherit (shadow fixed-pitch) :height 0.75)
 (nm-error "A failure." :foreground err)
 (nm-pending "Something sent and not yet acknowledged." :foreground wait)
 (nm-note "A note of the session." :inherit (italic shadow))
 (nm-code "Code, inline and in fences." :inherit fixed-pitch :background surf :foreground code)
 (nm-heading "A Markdown heading." :inherit bold :height 1.1)
 (nm-bold "Markdown strong text." :inherit bold)
 (nm-italic "Markdown emphasis." :inherit italic)
 (nm-quote "A Markdown quote." :inherit (italic shadow))
 (nm-link "A link." :foreground link :underline t)
 (nm-rule "A horizontal rule." :foreground line)
 (nm-table "A table's lines." :inherit fixed-pitch :foreground line)
 (nm-button "A button: roles differ by colour, never by shape." :inherit highlight :box (:line-width -1))
 (nm-button-primary "The one action a view is for: Send, Allow." :inherit nm-button :weight bold :foreground manager)
 (nm-button-danger "An action that loses something: Deny, Discard." :inherit nm-button :foreground err)
 (nm-button-on "A choice taken." :inherit nm-button :weight bold :underline t)
 (nm-button-off "A button that does nothing now." :inherit (nm-button shadow))
 (nm-status-ok "A finished step." :foreground done)
 (nm-status-run "A running step." :foreground run)
 (nm-board-container "A board's container row: on the panel grey." :inherit bold :background surf :extend t)
 (nm-header "A header line's title: its colour is the view's speaker's." :inherit bold :height 1.05))

;; A box's and an overline's colour are not resolved by `nm-theme--defaces'
;; (a client updating from an older bundle expands these with its own macro)
(defface nm-code-block
  `((t :inherit nm-code :extend t :box (:line-width (8 . 4) :color ,(nm-theme-color 'surf))))
  "A fenced code block: a card, unlike inline code." :group 'nm)
(defface nm-board-session `((t :inherit bold :overline ,(nm-theme-color 'line) :extend t))
  "A board's session divider: its speaker colours it." :group 'nm)

;;; Layout: the speaker bar and the gap before a turn

(defun nm-theme-bar (colour)
  "The margin of a turn: a 3 pixel bar in COLOUR, then a 10 pixel indent."
  (concat (propertize " " 'display '(space :width (3)) 'face `(:background ,colour))
          (propertize " " 'display '(space :width (10)))))

(defun nm-theme-barred (text colour)
  "TEXT with the bar in COLOUR on each of its lines, wrapped ones too."
  (let ((bar (nm-theme-bar colour)))
    (add-text-properties 0 (length text) (list 'line-prefix bar 'wrap-prefix bar) text)
    text))

(defconst nm-theme-gap "\n"
  "The blank line before a turn that follows rows: one plain line.")

;;; Room: line spacing, margins, fringes, the frame's border, the header line

(defcustom nm-theme-room '((spacing . 0.2) (margin . 2) (fringe . 8) (border . 12) (divider . 2))
  "The room around text, so a narrow frame is not cramped: line spacing (a
fraction of a line), window margins (columns), fringes, the frame's internal
border and the window dividers (pixels)."
  :type '(alist :key-type symbol :value-type number) :group 'nm)

(defcustom nm-theme-room-desk '((spacing . 0) (margin . 0) (fringe) (border . 0) (divider . 8))
  "The room on a wide graphic frame: the desktop's, none but the dividers."
  :type '(alist :key-type symbol :value-type (choice number (const nil))) :group 'nm)

(defun nm-theme--room (&optional frame)
  "The room of FRAME (default: selected): the desktop's on a wide graphic one,
`nm-theme-room' on a phone or a narrow frame."
  (let ((frame (or frame (selected-frame))))
    (if (and (not (eq system-type 'android)) (display-graphic-p frame)
             (>= (frame-width frame) (if (boundp 'nm-region-wide-cols) nm-region-wide-cols 110)))
        nm-theme-room-desk
      nm-theme-room)))

(defun nm-theme-roomy ()
  "Give the current buffer the room of its frame (`nm-theme--room')."
  (let-alist (nm-theme--room)
    (setq-local line-spacing .spacing left-margin-width .margin right-margin-width .margin
                left-fringe-width .fringe right-fringe-width .fringe)))

(add-hook 'nm-view-mode-hook #'nm-theme-roomy)
(add-hook 'nm-compose-mode-hook #'nm-theme-roomy)

(defun nm-theme-frame (&optional frame)
  "Give FRAME (default: selected) the border and dividers of its room."
  (let-alist (nm-theme--room frame)
    (modify-frame-parameters frame `((internal-border-width . ,.border)
                                     (right-divider-width . ,.divider)
                                     (bottom-divider-width . ,.divider)))))

(defun nm-theme-header (title colour &optional note)
  "A header line: the bar in COLOUR, TITLE in COLOUR, then NOTE."
  (concat (nm-theme-bar colour) (propertize title 'face `(:inherit nm-header :foreground ,colour))
          (and note (concat "  " note))))

(deftheme nm-desk "The desktop's base faces: the facelift's calm grey.")

(defun nm-theme-desk-specs ()
  "The base face specs of `nm-desk', as `custom-theme-set-faces' takes them."
  (let-alist nm-theme-palette
    (let ((bar `(:line-width (1 . 3) :color ,.surf)))
      `((default ((t :background ,.bg :foreground ,.text)))
        (fringe ((t :background ,.bg)))
        (shadow ((t :foreground ,.dim)))
        (success ((t :foreground ,.done)))
        (warning ((t :foreground ,.wait)))
        (error ((t :foreground ,.err)))
        (header-line ((t :background ,.surf :foreground ,.text :box ,bar :underline nil)))
        (header-line-active ((t :inherit header-line :height 1.0 :background ,.surf :foreground ,.text :box ,bar)))
        (header-line-inactive ((t :inherit header-line :height 1.0 :background ,.surf :foreground ,.dim :box ,bar)))
        (tab-line ((t :inherit default :height 1.0 :background ,.bg :foreground ,.dim :box nil)))
        (tab-bar ((t :inherit default :height 1.0 :background ,.bg :foreground ,.dim :box nil)))
        (tab-bar-tab ((t :inherit default :background ,.surf :foreground ,.text :box nil)))
        (tab-bar-tab-inactive ((t :inherit default :background ,.bg :foreground ,.dim :box nil)))
        (mode-line ((t :inherit default :height 1.0 :foreground ,.dim :overline nil :box nil)))
        (mode-line-inactive ((t :inherit default :height 1.0 :foreground ,.dim :overline nil :box nil)))
        (window-divider ((t :foreground ,.line)))
        (window-divider-first-pixel ((t :foreground ,.line)))
        (window-divider-last-pixel ((t :foreground ,.line)))))))

(apply #'custom-theme-set-faces 'nm-desk (nm-theme-desk-specs))
(provide-theme 'nm-desk)

(defcustom nm-theme-oled (eq system-type 'android)
  "Non-nil: a pure black ground (#000000) for OLED; on by default on the phone.
The old tree's `neomoon-facelift-oled'."
  :type 'boolean :group 'nm)

(defun nm-theme-ground ()
  "Paint the ground black over every theme when `nm-theme-oled' is on.
Run after a theme or the desktop's look is applied."
  (when nm-theme-oled
    (dolist (face '(default fringe tab-line tab-bar tab-bar-tab-inactive))
      (when (facep face) (set-face-background face "#000000")))))

(provide 'nm-theme)
;;; nm-theme.el ends here
