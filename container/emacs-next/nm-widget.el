;;; nm-widget.el --- Every pressable thing is a widget; the click rule -*- lexical-binding: t -*-

;; The bridge between the views and widgetry (P11).  A button is a string
;; (P8: text complete without any effect): `nm-widget-button' gives it a face
;; by role, the property `nm-widget' holding its action and one shared
;; keymap, so a view draws it as part of a node.  With widgetry loaded and a
;; graphic frame the label is drawn by `widgetry-display' as a pill instead.
;;
;; The click rule: a click or RET acts only where the text is a widget
;; (`nm-widget-press'); anywhere else a click only moves point, because no
;; other text carries the keymap.  A press while the last one still runs is
;; ignored.  A widget that has no action, or whose action fails, says so
;; where the user looks (P3, P4): a button that does nothing is a failure.
;; A widget with `confirm' (risky but recoverable) acts on its second press
;; within `nm-widget-confirm-time' seconds; the first only arms it.
;; A `hold' or `drag' confirm is the same from the keyboard; the mouse
;; gestures are `nm-confirm''s, through `nm-widget-confirm-maps'.
;;
;; A widget's value (a toggle, a choice, a slider) is state, the document
;; ui/widgets keyed by message and id.  Changing it changes nothing outside
;; the editor; sending the form is an op, `nm-widget-answer' (P1).

;;; Code:

(require 'cl-lib)
(require 'nm-op)
(require 'nm-api)
(require 'nm-state)
(require 'nm-theme)

(require 'widgetry-core nil t)
(declare-function widgetry-display "widgetry-core")
(declare-function widgetry--frame "widgetry-core")

(defcustom nm-widget-confirm-time 3 "Seconds a confirm button stays armed."
  :type 'number :group 'nm)

(defconst nm-widget--faces
  '((primary . nm-button-primary) (danger . nm-button-danger) (chip . nm-button)
    (chip-on . nm-button-on) (disabled . nm-button-off) (secondary . nm-button))
  "The face of each button role.")

(defvar nm-widget-map
  (define-keymap "<mouse-1>" #'nm-widget-press "RET" #'nm-widget-press)
  "The keymap every widget string carries.")

(defvar nm-widget-confirm-maps nil
  "Alist of a confirm kind (`hold', `drag') and the keymap of its gesture.")

(defvar nm-widget--running nil "Non-nil while a widget's action runs.")

(defun nm-widget-at (&optional pos)
  "The action of the widget at POS (default point), or nil."
  (get-text-property (or pos (point)) 'nm-widget))

(defun nm-widget--arm (action confirm)
  "ACTION, or when CONFIRM a function that runs it on the second press in time."
  (if (not confirm) action
    (let (armed)
      (lambda ()
        (if (and armed (< (- (float-time) armed) nm-widget-confirm-time))
            (progn (setq armed nil) (funcall action))
          (setq armed (float-time))
          (message "Press again to confirm"))))))

(cl-defun nm-widget-button (label role action &key help confirm)
  "LABEL as a button of ROLE (a key of `nm-widget--faces') running ACTION.
ACTION is a function of no arguments; nil, like the `disabled' role, makes
a button that shows and does nothing.  HELP is its tooltip; CONFIRM makes
the first press only arm it; `hold' or `drag' also asks for that gesture
of the mouse when `nm-widget-confirm-maps' has it."
  (let* ((face (or (cdr (assq role nm-widget--faces)) 'nm-button))
         (text (concat " " label " "))
         (live (and action (not (eq role 'disabled))))
         (string (if (and (fboundp 'widgetry-display) (display-graphic-p))
                     (propertize text 'display (widgetry-display (list (list text face nil nil nil))
                                                                 (widgetry--frame (current-buffer))))
                   (propertize text 'face face))))
    (when live
      (add-text-properties 0 (length string)
                           (list 'nm-widget (nm-widget--arm action confirm) 'nm-widget-act action
                                 'nm-widget-confirm confirm
                                 'keymap (or (alist-get confirm nm-widget-confirm-maps) nm-widget-map)
                                 'mouse-face 'highlight 'pointer 'hand)
                           string))
    (when help (put-text-property 0 (length string) 'help-echo help string))
    string))

(defun nm-widget-press (&optional event)
  "Press the widget under the pointer or point; elsewhere only move point."
  (interactive (list last-nonmenu-event))
  (let* ((posn (and (mouse-event-p event) (event-start event)))
         (window (and posn (posn-window posn))))
    (with-current-buffer (if (window-live-p window) (window-buffer window) (current-buffer))
      (when posn (goto-char (posn-point posn)))
      (nm-widget-run (nm-widget-at)))))

(defun nm-widget-run (action)
  "Run ACTION, a widget's, unless one runs; say why when it does not or fails."
  (cond (nm-widget--running (message "Already pressed"))
        ((null action) (message "Nothing to press here"))
        (t (let ((nm-widget--running t))
             (condition-case err (funcall action)
               (error (display-warning 'nm-widget (format "a press failed: %s"
                                                          (error-message-string err))
                                       :error)))))))

(defun nm-widget-value (uuid id &optional default)
  "The value of widget ID of message UUID in ui/widgets, or DEFAULT."
  (let ((cell (assoc (cons uuid id) (nm-get "ui/widgets"))))
    (if cell (cdr cell) default)))

(defun nm-widget-set (uuid id value)
  "Make VALUE the value of widget ID of message UUID."
  (nm-ui-set "widgets" (cons (cons (cons uuid id) value)
                             (seq-remove (lambda (c) (equal (car c) (cons uuid id)))
                                         (nm-get "ui/widgets")))))

(defvar nm-widget-context nil
  "(ROLE . UUID) of the message being drawn, bound by the transcript, or nil.")

(defun nm-widget-answer (role text)
  "Send TEXT to ROLE's session as the user's answer: a say op, whose id it returns."
  (nm-op-say role text))

(defun nm-widget-answers (role uuid)
  "What the user answered for the widgets of message UUID.
An alist of id and value.
It is read from the user blocks of ROLE's session, `[clicked ID on UUID]'
and `[set A=1 B=2 on UUID]', so the answered state outlives a redraw (P1)."
  (let ((blocks (nm-get (concat "session/" role) 'blocks)))
    (and blocks (gethash uuid (nm-widget--answer-table blocks)))))

(defvar nm-widget--answer-cache nil "(BLOCKS . TABLE) of the last `nm-widget--answer-table'.")

(defun nm-widget--answer-table (blocks)
  "A table from message uuid to its answers, read from the user blocks BLOCKS.
One pass, kept while BLOCKS is the same list."
  (if (and blocks (eq (car nm-widget--answer-cache) blocks))
      (cdr nm-widget--answer-cache)
    (let ((table (make-hash-table :test #'equal)))
      (dolist (b blocks)
        (when (equal (alist-get 'type b) "user")
          (let ((text (or (alist-get 'text b) "")) (pos 0))
            (while (string-match "\\[\\(clicked\\|set\\) \\([^]]*?\\) on \\([^] ]+\\)\\]" text pos)
              (let ((set (equal (match-string 1 text) "set")) (body (match-string 2 text))
                    (uuid (match-string 3 text)))
                (setq pos (match-end 0))
                (if (not set) (push (cons body t) (gethash uuid table))
                  (dolist (kv (split-string body " " t))
                    (when (string-match "\\`\\([^=]+\\)=\\(.*\\)" kv)
                      (push (cons (match-string 1 kv) (match-string 2 kv))
                            (gethash uuid table))))))))))
      (maphash (lambda (k v) (puthash k (nreverse v) table)) table)
      (cdr (setq nm-widget--answer-cache (cons blocks table))))))

(defun nm-widget--pending-p (role text)
  "Whether TEXT, an answer to ROLE, is still waiting in ui/ops."
  (seq-some (lambda (r) (equal (alist-get 'text r) text)) (nm-op-list role)))

(defun nm-widget-send-once(role text)
  "Answer TEXT for ROLE unless the same text is already waiting in ui/ops."
  (if (nm-widget--pending-p role text)
      (message "Already sending")
    (nm-widget-answer role text)))

(defun nm-widget-click (label id &optional group confirm)
  "A button for the message being drawn that answers `[clicked ID on UUID]'.
Once any widget of GROUP (default: ID) is answered every one is inert, and the
one chosen is marked.  Without a message it only shows.  CONFIRM, `hold' or
`drag', makes it ask for that gesture, and its label says so."
  (pcase-let* ((`(,role . ,uuid) nm-widget-context)
               (done (and uuid (nm-widget-answers role uuid)))
               (text (and uuid (format "[clicked %s on %s] neomoon:click/%s?state=done" id uuid id))))
    (cond ((null uuid) (nm-widget-button label 'disabled nil))
          ((assoc id done) (nm-widget-button (concat "✓ " label) 'chip-on nil))
          ((nm-widget--pending-p role text) (nm-widget-button (concat "… " label) 'chip-on nil))
          ((seq-some (lambda (g) (assoc g done)) (or group (list id))) (nm-widget-button label 'disabled nil))
          (t (nm-widget-button
              (concat (pcase confirm ('hold "◉ Hold: ") ('drag "◂ Drag: ")) label)
              (if confirm 'danger 'secondary)
              (lambda () (nm-widget-send-once role text))
              :confirm confirm
              :help (pcase confirm ('hold "Hold to confirm, or RET twice")
                      ('drag "Drag left to confirm, or RET twice")))))))

(nm-api-define "ui click" "Press what mouse-1 would at LABEL or POSITION of BUFFER."
    ((buffer string :required t) (label string) (position int))
  (with-current-buffer (or (get-buffer buffer) (nm-api-fail 'invalid "no buffer %s" buffer))
    (goto-char (cond (position position)
                     (label (save-excursion (goto-char (point-min))
                                            (or (search-forward label nil t)
                                                (nm-api-fail 'invalid "no %s" label))
                                            (match-beginning 0)))
                     (t (nm-api-fail 'invalid "give a label or a position"))))
    (nm-widget-press)
    "pressed"))

(provide 'nm-widget)
;;; nm-widget.el ends here
