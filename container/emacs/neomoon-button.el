;;; neomoon-button.el --- Every Neomoon button is a widgetry button -*- lexical-binding: t -*-

;; The board's Recreate, Compact, Settings and Finished are widgetry buttons, drawn by
;; `widgetry-display' (an SVG pill on a graphic frame, themed text cells elsewhere).  This is a thin
;; layer over that one renderer: a role is a face, and roles differ by colour only, never by shape.
;; `neomoon-button' gives a button as a string, for a header, tab or mode line or any text;
;; `neomoon-button-insert' makes a live widget in a widgetry buffer.  With PHONE the string is padded
;; to thumb height (48 dp).

;;; Code:

(require 'homun-obsolete)

(require 'cl-lib)
(require 'widgetry-core)
(require 'widgetry-button)

(defgroup neomoon-button nil "Neomoon's buttons." :group 'faces)

;; An absolute :height (1/10 pt), so the phone's text size steps never shrink a button
(defface neomoon-button-base '((t :height 130))
  "What every role inherits: the button size, fixed (13 pt) whatever the text size.")

(defface neomoon-button-primary '((t :inherit (neomoon-button-base widgetry-button-fill-choice)))
  "The one action a view is for: Send, Allow.")
(defface neomoon-button-secondary '((t :inherit (neomoon-button-base widgetry-button-value)))
  "Every other action: Cancel, To ▾.")
(defface neomoon-button-danger '((t :inherit (neomoon-button-base widgetry-button-fill)))
  "An action that loses something: Deny, Drop.")
(defface neomoon-button-tab '((t :inherit (neomoon-button-base shadow widgetry-button-value)))
  "A tab of a view not shown.")
(defface neomoon-button-tab-active '((t :inherit (neomoon-button-base widgetry-value-on)))
  "The tab of the view shown.")
(defface neomoon-button-chip '((t :inherit (neomoon-button-base widgetry-button-value)))
  "A choice not taken.")
(defface neomoon-button-chip-selected '((t :inherit (neomoon-button-base widgetry-value-on)))
  "A choice taken.")
(defface neomoon-button-link '((t :inherit (neomoon-button-base link widgetry-button-value) :underline nil))
  "Text that goes somewhere.")
(defface neomoon-button-disabled '((t :inherit (neomoon-button-base widgetry-button-disabled)))
  "A button that does nothing now.")
(defface neomoon-button-busy '((t :inherit (neomoon-button-base warning widgetry-button-value)))
  "A pressed button whose command still runs; its label ends in \"…\".")

(defconst neomoon-button-roles
  '(primary secondary danger tab tab-active chip chip-selected link disabled busy)
  "Every role, in specimen order.")

(defun neomoon-button--face (role)
  (intern (format "neomoon-button-%s" role)))

(defun neomoon-button--touch (frame)
  "The vertical margin that makes a button of FRAME's line height 48 dp tall."
  (let* ((mm (display-mm-height frame))
         (px (if (and mm (> mm 0))
                 (round (* 48 (/ (/ (display-pixel-height frame) (/ mm 25.4)) 160.0)))
               (* 3 (frame-char-height frame)))))
    (max 0 (/ (- px (frame-char-height frame)) 2))))

(defun neomoon-button--keymap (action phone)
  (let* ((map (make-sparse-keymap))
         (last nil)
         ;; A click in a header or tab line acts in that window's buffer, which need not be current
         (act (lambda (&optional event)
                (interactive (list last-nonmenu-event))
                (if (and last (< (float-time (time-since last))
                                 (/ (if (numberp double-click-time) double-click-time 500) 1000.0)))
                    ;; A fast second press while the first still runs: ignored
                    (message "Already pressed")
                  (setq last (current-time))
                  (let ((window (and (mouse-event-p event) (posn-window (event-start event)))))
                    (with-current-buffer (if (window-live-p window) (window-buffer window) (current-buffer))
                      (if (commandp action) (call-interactively action) (funcall action))))))))
    (define-key map [mouse-1] act)
    (define-key map (kbd "RET") act)
    (dolist (line '(header-line tab-line mode-line))
      (define-key map (vector line 'mouse-1) act))
    ;; A touch in the header acts at once: it can hide the keyboard, which resizes the frame
    ;; before the touch ends
    (when phone
      (dolist (line '(header-line tab-line mode-line))
        (define-key map (vector line 'touchscreen-begin) act)))
    (widgetry-click-bind map)))

(cl-defun neomoon-button (label role &optional action phone &key help)
  "LABEL as a widgetry button of ROLE (see `neomoon-button-roles') running
ACTION on a click.
ACTION is a command or a function of no arguments; nil makes a button that only
shows. PHONE pads a graphic one to thumb height. HELP is its tooltip."
  (let* ((frame (widgetry--frame (current-buffer)))
         (text (concat " " label (if (eq role 'busy) "…" "") " "))
         (shown (widgetry-display (list (list text (neomoon-button--face role) nil nil nil)) frame))
         (string (if (stringp shown)
                     (copy-sequence shown)
                   (propertize text 'display
                               (if phone
                                   (append shown (list :margin (cons 0 (neomoon-button--touch frame))))
                                 shown)))))
    (when (and action (not (memq role '(disabled busy))))
      (add-text-properties 0 (length string)
                           (list 'keymap (neomoon-button--keymap action phone)
                                 'mouse-face 'highlight 'pointer 'hand)
                           string))
    (when help (put-text-property 0 (length string) 'help-echo help string))
    (put-text-property 0 (length string) 'neomoon-button-role role string)
    string))

(cl-defun neomoon-button-insert (label role action &key help confirm disabled)
  "Insert LABEL as a live widgetry button of ROLE whose press calls ACTION (no
arguments); return the widget.
HELP is its tooltip.  CONFIRM `hold' makes it press-and-hold, any other non-nil
value slide-to-confirm; it fills in red for the danger role, else in blue.
DISABLED, like the disabled and busy roles, dims it and ignores presses."
  (widget-create 'widgetry-button :tag nil :value (concat " " label " ")
                 :label-face (neomoon-button--face role)
                 :help-echo help
                 :confirm confirm
                 :fill-face (if (eq role 'danger) 'widgetry-button-fill 'widgetry-button-fill-choice)
                 :disabled (and (or disabled (memq role '(disabled busy))) t)
                 :notify (lambda (&rest _) (funcall action))))

(defun neomoon-button-specimen (&optional phone)
  "Show every role, at the phone size with a prefix argument."
  (interactive "P")
  (with-current-buffer (get-buffer-create "*neomoon-buttons*")
    (let ((inhibit-read-only t))
      (erase-buffer)
      (dolist (role neomoon-button-roles)
        (insert (propertize (format "%-15s" role) 'face 'shadow)
                (neomoon-button (capitalize (symbol-name role)) role #'ignore phone) "\n\n")))
    (goto-char (point-min))
    (special-mode)
    (pop-to-buffer-same-window (current-buffer))))

(provide 'neomoon-button)
;;; neomoon-button.el ends here
