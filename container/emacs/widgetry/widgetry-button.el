;;; widgetry-button.el --- A push button widget -*- lexical-binding: t; -*-

;; This is free and unencumbered software released into the public domain.

;; Package-Requires: ((emacs "29.1"))

;;; Commentary:

;; A `widget' for an action: a tag (an icon or short label) and a value,
;; the label text, pressed by RET, SPC or a click.  It looks pressed for
;; a moment, then `:notify' runs.  Like a real button, pressing the mouse
;; on it and releasing it elsewhere cancels the press.
;;
;;   (widget-create 'widgetry-button :tag " ▶ " :value " Run "
;;                  :notify (lambda (&rest _) (message "run")))
;;
;; With `:confirm' `hold', the button is press-and-hold instead: a thin track
;; along the bottom of its label fills left to right over
;; `widgetry-button-hold-time', and it confirms on release once full.
;; With any other non-nil `:confirm', the button is slide-to-confirm: press it and
;; drag left, and it fills from the right in `:fill-face' (default the
;; red `widgetry-button-fill', for destructive actions), to the pixel;
;; once it arms the fill eases in to full over `widgetry-button-ease-time';
;; releasing after a full width (`widgetry-button-confirm-distance')
;; confirms and notifies, releasing earlier or dragging back cancels.  A
;; plain click only shows the hint "← drag" for
;; `widgetry-button-hint-time' seconds.  From the keyboard, where
;; holding is not possible, RET or SPC shows the hint, and pressing RET
;; or SPC again while it shows confirms.  With `:disabled'
;; non-nil, the button is dimmed and presses are ignored; `:disabled'
;; `hidden' draws it as blank space of the same width, so nothing moves.
;;
;; The button is drawn by an overlay (see `widgetry-insert'): every state
;; is the same size, and the buffer text never changes.

;;; Code:

(require 'widgetry-core)
(require 'cl-lib)

(defcustom widgetry-button-press-time 0.15
  "Seconds a button looks pressed."
  :type 'number
  :group 'widgetry)

(defcustom widgetry-button-hold-time 0.6
  "Seconds to hold a `:confirm hold' button to arm it."
  :type 'number
  :group 'widgetry)

(defcustom widgetry-button-drag-interval 0.033
  "Seconds between redraws of a button followed by a drag: a faster mouse
sets the fill per movement but is drawn once an interval, and the last
movement always is."
  :type 'number :group 'widgetry)

(defcustom widgetry-button-confirm-distance nil
  "Pixels to drag a :confirm button to confirm it; nil for its own width."
  :type '(choice (const :tag "Width of the button" nil) natnum)
  :group 'widgetry)

(defcustom widgetry-button-ease-time 0.12
  "Seconds the fill of an armed :confirm button takes to reach full."
  :type 'number
  :group 'widgetry)

(defcustom widgetry-button-hint-time 1.5
  "Seconds a :confirm button shows its hint."
  :type 'number
  :group 'widgetry)

(defface widgetry-button-tag
  '((t (:inherit widgetry-tag)))
  "Face for the tag of a button."
  :group 'widgetry)

(defface widgetry-button-value
  '((t (:inherit widgetry-value)))
  "Face for the value of a button."
  :group 'widgetry)

(defface widgetry-button-pressed
  '((t ( :inherit widgetry-value
         :weight bold)))
  "Face for the value of a button while it is pressed."
  :group 'widgetry)

(defface widgetry-button-pressed-tag
  '((t ( :inherit widgetry-button-tag)))
  "Face for the tag of a button while it is pressed."
  :group 'widgetry)

(defface widgetry-button-fill
  '((t ( :inherit widgetry-value
         :weight bold)))
  "Face for the filled part of a :confirm button being dragged."
  :group 'widgetry)

(defface widgetry-button-fill-choice
  '((t ( :inherit widgetry-button-fill)))
  "A blue fill for :confirm buttons that choose rather than destroy."
  :group 'widgetry)

(defface widgetry-button-activated-tag
  '((t ( :inherit widgetry-button-tag)))
  "Face for the tag of a held `:confirm hold' button that releasing would confirm."
  :group 'widgetry)

(defface widgetry-button-armed-tag
  '((t ( :inherit widgetry-button-tag)))
  "Face for the tag of a :confirm button that releasing would confirm."
  :group 'widgetry)

(defface widgetry-button-disabled
  '((t ( :inherit widgetry-value)))
  "Face for the tag and value of a disabled button."
  :group 'widgetry)

(defface widgetry-button-done
  '((t ( :inherit widgetry-value)))
  "Face for the value of a button whose `:status' is `done'."
  :group 'widgetry)

(defface widgetry-button-done-tag
  '((t ( :inherit widgetry-button-tag)))
  "Face for the tag of a button whose `:status' is `done'."
  :group 'widgetry)

(defface widgetry-button-pending-tag
  '((t ( :inherit widgetry-button-tag)))
  "Face for the tag of a button whose `:status' is `pending'."
  :group 'widgetry)

(defface widgetry-button-failed-tag
  '((t ( :inherit widgetry-button-tag)))
  "Face for the tag of a button whose `:status' is `failed'."
  :group 'widgetry)

(defvar widgetry-button-map
  (let ((map (make-sparse-keymap)))
    (define-key map [down-mouse-1] #'widgetry-button-drag)
    (define-key map (kbd "RET") #'widgetry-button-press)
    (define-key map (kbd "SPC") #'widgetry-button-press)
    map)
  "Keymap for button widgets.")
(widgetry-click-bind widgetry-button-map)

(define-widget 'widgetry-button 'item
  "A labelled push button."
  ;; Its parts light up on hover themselves.
  :hover-own t
  ;; Ask `y-or-n-p' before pressing.
  :confirm nil
  ;; Ignore presses and look dimmed.
  :disabled nil
  ;; What its action came to: nil, `pending', `done' or `failed'.  Its tag
  ;; shows it (a spinner, a check mark, a cross) and `done' tints the button;
  ;; a button without a tag gets the tint alone.
  :status nil
  ;; Non-nil while it looks pressed.
  :pressed nil
  ;; The hint timer of a :confirm button, while the hint shows.
  :hint nil
  ;; How much of a :confirm button is filled, 0.0 to 1.0, while dragged.
  :fill 0.0
  ;; The face of the fill of a :confirm button.
  :fill-face 'widgetry-button-fill
  ;; The timer easing the fill to full once armed, while it runs.
  :ease nil
  ;; Non-nil while a dragged :confirm button would confirm if released.
  :ready nil
  ;; A function of the widget giving the label to draw, nil for the value.
  :shown nil
  ;; (KEY . COMMAND): the label ends in [KEY] while `widgetry-button-key-usable-p'.
  :key nil
  ;; The look of its kind; nil for `widgetry-button-style'.
  :style nil
  ;; The face of its label when idle; nil for `widgetry-button-value'.
  :label-face nil
  :keymap widgetry-button-map
  :widgetry-type '(button)
  :value-create #'widgetry-button--create
  :value-set #'widgetry-value-set
  :parts #'widgetry-button--parts
  :suppress-face t
  :tag nil
  :tag-face 'widgetry-button-tag
  :value " Button "
  :format "%v")

(defvar widgetry-no-keyboard nil
  "Non-nil in a client without a keyboard (a phone): no key hints show, and
buttons are always active (it has one window).")

;; The focus is the selected window, except while a minibuffer, a transient or a
;; child frame holds the selection for a moment: then it stays where it was, so
;; the buttons do not flap.
(defvar widgetry-button--focus nil "The window last taken as focused.")

(defun widgetry-button--transient-window-p (window)
  "Non-nil when WINDOW is a minibuffer, transient or child-frame window."
  (or (window-minibuffer-p window)
      (frame-parent (window-frame window))
      (string-match-p "\\` ?\\*transient\\*" (buffer-name (window-buffer window)))))

(defun widgetry-button--focus ()
  "The window that counts as focused now."
  (let ((window (selected-window)))
    (cond ((not (widgetry-button--transient-window-p window))
           (setq widgetry-button--focus window))
          ((window-live-p widgetry-button--focus) widgetry-button--focus)
          (t window))))

(defvar evil-state)

(defvar widgetry-button--as-active nil
  "Non-nil while drawing a texture for the GPU: the dimming is a uniform there.")

(defun widgetry-button-active-p (widget)
  "Non-nil when WIDGET's window is focused (or shows it nowhere), else it is
inactive: no border, no hover, and a click only selects its window."
  (or widgetry-no-keyboard
      widgetry-button--as-active
      (let* ((overlay (widget-get (widgetry-live widget) :widgetry-overlay))
             (buffer (and overlay (overlay-buffer overlay)))
             (windows (and buffer (get-buffer-window-list buffer nil t))))
        (or (null windows) (memq (widgetry-button--focus) windows)))))

(defun widgetry-button--focused-p (widget disabled)
  "Non-nil when WIDGET, not DISABLED, has a keyboard and is in the focused window."
  (and (not disabled) (not widgetry-no-keyboard)
       (not widgetry-button--as-active)
       (widgetry-button-active-p widget)))

(defun widgetry-button--border-p (widget)
  "Non-nil when WIDGET's drawing carries the focus border now."
  (and (plist-get (nth 4 (car (last (widgetry-button--parts widget)))) :border) t))

(defun widgetry-button--state (widget)
  "What WIDGET's look depends on from the window and evil state."
  (list (and (let ((widgetry-button--as-active nil)) (widgetry-button-active-p widget)) t)
        (and-let* ((key (widget-get widget :key)))
          (and (widgetry-button-key-usable-p (car key) (cdr key)) t))))

(defun widgetry-button--sync ()
  "Redraw the buttons whose active or key-hint state differs from what is drawn.
Nothing else is touched, so a state that did not change costs no redraw."
  (dolist (window (window-list-1 nil 'never t))
    (when (and (window-live-p window)
               (not (widgetry-button--transient-window-p window)))
      (with-current-buffer (window-buffer window)
        (dolist (overlay (overlays-in (window-start window) (window-end window t)))
          (when-let* ((widget (overlay-get overlay 'widgetry))
                      ((seq-intersection '(button buttons) (widget-get widget :widgetry-type)))
                      ((not (equal (widget-get widget :drawn-state)
                                   (widgetry-button--state widget)))))
            (widgetry-redraw widget)))))))

(defvar widgetry-button--timer nil "The pending debounced `widgetry-button--sync'.")

(defun widgetry-button--selection-change (&rest _)
  "Settle the buttons once the command is over: a hook of
`window-selection-change-functions' and the evil state entry hooks."
  ;; Bare timers in this file: widgetry stands alone (no neomoon-sched) and they answer a press or hover
  (unless widgetry-button--timer
    (setq widgetry-button--timer
          (run-with-idle-timer 0 nil
                               (lambda ()
                                 (setq widgetry-button--timer nil)
                                 (widgetry-button--sync))))))

(add-hook 'window-selection-change-functions #'widgetry-button--selection-change)
(dolist (hook '(evil-normal-state-entry-hook evil-insert-state-entry-hook
                evil-emacs-state-entry-hook evil-motion-state-entry-hook
                evil-visual-state-entry-hook))
  (add-hook hook #'widgetry-button--selection-change))

(defun widgetry-button-key-usable-p (key command &optional window)
  "Non-nil when pressing KEY now runs COMMAND in WINDOW (default the selected one).
That needs a keyboard, WINDOW selected, evil (if on) in a state that takes
the key as a command (normal, motion, visual), and KEY bound to COMMAND in
the window's buffer."
  (let ((window (or window (widgetry-button--focus))))
    (and (not widgetry-no-keyboard)
         (window-live-p window)
         (eq window (widgetry-button--focus))
         (with-current-buffer (window-buffer window)
           (and (or (not (bound-and-true-p evil-local-mode))
                    (memq evil-state '(normal motion visual)))
                (eq (key-binding (kbd key)) command))))))

(defun widgetry-button--label (widget)
  "The text of the value of WIDGET: its hint while that shows."
  (let* ((label (format "%s" (if-let* ((shown (widget-get widget :shown)))
                                 (funcall shown widget)
                               (widget-value widget))))
         ;; The hint's room is kept blank where it does not show, so the
         ;; text never changes length: a redraw is then no edit of the buffer.
         (label (if-let* ((key (widget-get widget :key))
                          ((not widgetry-no-keyboard)))
                    (concat (string-trim-right label)
                            (if (widgetry-button-key-usable-p (car key) (cdr key))
                                (concat " [" (car key) "] ")
                              (make-string (+ 4 (length (car key))) ?\s)))
                  label))
         (label (widgetry-button--cue widget label))
         (width (string-width label)))
    (if (widget-get widget :hint)
        (let ((hint (widgetry-button--hint-text widget width)))
          (truncate-string-to-width
           (concat (make-string (max 0 (/ (- width (string-width hint)) 2)) ?\s) hint)
           width nil ?\s))
      label)))

(defun widgetry-button--hint-text (widget width)
  "What the hint of WIDGET says, the longest wording that fits WIDTH cells."
  (let ((words (if (eq (widgetry-button--kind widget) 'hold)
                   '("Hold to confirm" "Hold to press" "Hold")
                 '("← drag to confirm" "← drag"))))
    (or (seq-find (lambda (w) (<= (string-width w) width)) words)
        (car (last words)))))

(defun widgetry-button--cue (widget label)
  "LABEL with the cue of the kind of WIDGET after its leading space.
A hold button reads \"◉ Hold: Label\", a drag button \"▸ Drag: Label\"; the
glyphs are in NeomoonSymbols.ttf.  A press button, a bare one and a blank
label get none."
  (let ((cue (pcase (widgetry-button--kind widget)
               ('hold "◉ Hold: ")
               ('drag "▸ Drag: "))))
    (if (and cue (not (widget-get widget :bare)) (string-match-p "[^ \t]" label))
        (replace-regexp-in-string "\\`\\( *\\)" (concat "\\1" cue) label)
      label)))

(defun widgetry-button--armed-face (fill-face)
  "A face like `widgetry-button-armed-tag' on the background of FILL-FACE.
A named face, since the SVG drawing reads attributes of face symbols."
  (let ((face (intern (format "widgetry-button-armed-tag--%s" fill-face))))
    (unless (facep face)
      (make-face face)
      (set-face-attribute face nil :inherit 'widgetry-button-armed-tag
                          :background (face-background fill-face nil t)))
    face))

(defun widgetry-button--tag-face (disabled ready face &optional pressed fill-face status)
  "The face of the tag: dimmed if DISABLED, armed if READY, pressed, else FACE.
Armed, it takes the background of FILL-FACE, so tag and fill match.
STATUS `done' wins over all of these, `pending' and `failed' over FACE."
  (cond ((eq status 'done) 'widgetry-button-done-tag)
        (disabled 'widgetry-button-disabled)
        ((eq ready 'hold) 'widgetry-button-activated-tag)
        ((and ready fill-face (not (eq fill-face 'widgetry-button-fill)))
         (widgetry-button--armed-face fill-face))
        (ready 'widgetry-button-armed-tag)
        (pressed 'widgetry-button-pressed-tag)
        ((eq status 'pending) 'widgetry-button-pending-tag)
        ((eq status 'failed) 'widgetry-button-failed-tag)
        (t face)))

(defun widgetry-button--tag-mark (tag mark)
  "MARK centred in the width of TAG, so the button never changes size."
  (truncate-string-to-width
   (let ((pad (max 0 (- (string-width tag) (string-width mark)))))
     (concat (make-string (/ pad 2) ?\s) mark (make-string (- pad (/ pad 2)) ?\s)))
   (string-width tag) nil ?\s))

(defun widgetry-button--tag-text (widget)
  "The tag of WIDGET; once armed, `:armed-tag' (default a check mark), else
the mark of its `:status' (a spinner, a check mark or a cross), in the tag's
width.  A button without a tag shows no mark."
  (let ((tag (widget-get widget :tag)))
    (cond ((not (stringp tag)) tag)
          ((widget-get widget :ready)
           (widgetry-button--tag-mark tag (or (widget-get widget :armed-tag) "✓")))
          (t (pcase (widget-get widget :status)
               ('pending (widgetry-button--tag-mark tag (widgetry-spinner-frame)))
               ('done (widgetry-button--tag-mark tag "✓"))
               ('failed (widgetry-button--tag-mark tag "✗"))
               (_ tag))))))

(defcustom widgetry-button-style (quote motion)
  "How a drag button (`:confirm' t) shows what it is.
Default `motion': on hover its fill slides in from the right and back out.
nil is the plain look.  A button's own `:style' overrides this."
  :type '(choice (const :tag "Plain" nil) (const motion))
  :group 'widgetry)

(defun widgetry-button--kind (widget)
  "The kind of WIDGET: `press', `drag' or `hold'."
  (pcase (widget-get widget :confirm)
    ('nil 'press)
    ('hold 'hold)
    (_ 'drag)))

(defun widgetry-button--style (widget)
  "The style WIDGET is drawn in."
  (or (widget-get widget :style) widgetry-button-style))

(defun widgetry-button--parts (widget)
  "The look of WIDGET: its tag, and its label filled as far as dragged,
in the kind's look of its style (see `widgetry-button-style')."
  (let* ((disabled (or (widget-get widget :disabled) (widgetry-inert-p widget)))
         (_ (unless widgetry-button--as-active
              (widget-put widget :drawn-state (widgetry-button--state widget))))
         ;; No hover and no border: a click only selects the window.  Its text
         ;; keeps its colour; only `disabled' greys it.
         (inactive (and (not disabled) (not (widgetry-button-active-p widget))))
         (style (widgetry-button--style widget))
         (kind (widgetry-button--kind widget))
         (ready (widget-get widget :ready))
         (status (widget-get widget :status))
         ;; A :confirm button shows its press by the fill alone, in one colour.
         (pressed (and (widget-get widget :pressed) (eq kind 'press)))
         (fill (if disabled 0.0 (widget-get widget :fill)))
         (fill-face (widget-get widget :fill-face))
         (tag (widgetry-button--tag-text widget))
         (tag-face (widgetry-button--tag-face
                    disabled ready
                    (widget-get widget :tag-face) pressed fill-face status))
         (face (cond ((eq disabled 'hidden) 'default)
                     ;; The tint of a done button survives disabling.
                     ((eq status 'done) 'widgetry-button-done)
                     (disabled 'widgetry-button-disabled)
                     (pressed 'widgetry-button-pressed)
                     (t (or (let ((face (widget-get widget :label-face)))
                                (if (and (functionp face) (not (facep face))) (funcall face widget) face))
                              'widgetry-button-value))))
         (deco nil))
    ;; A drag button slides its fill in and back out again over the hover.
    (when (and (eq style 'motion) (eq kind 'drag) (= fill 0))
      (let ((phase (or (widget-get widget :motion) 0.0)))
        (when (> phase 0)
          (setq fill (- (* 0.3 (sin (* float-pi phase))))))))
    ;; A hold button has a thin track along its bottom edge that fills as it
    ;; is held; a terminal cannot draw it, so there it fills the label.
    (when (and (eq kind 'hold) (not disabled))
      (let ((progress (or (car (widget-get widget :glow)) 0.0))
            (colour (or (and (facep fill-face) (face-background fill-face nil t))
                        (widgetry-theme-colour 'error))))
        (if (widgetry-graphic-p (widgetry--frame (current-buffer)))
            (setq deco (list :track progress :track-color colour))
          (setq fill (- progress)))))
    ;; Armed or firing: an outline in the button's own fill colour, inside
    ;; the button, so nothing moves.
    (when (and (not disabled) (or ready pressed))
      (setq deco (append (list :border 'solid
                               :border-color (or (and (facep fill-face)
                                                      (face-background fill-face nil t))
                                                 (widgetry-theme-colour 'shadow)))
                         deco)))
    ;; The focused window's buttons are outlined, in the accent; on the GPU
    ;; the border is a uniform of the surface instead (`widgetry-gpu--border').
    (when (and (not deco) (widgetry-button--focused-p widget disabled))
      (setq deco (list :border 'solid :border-color (widgetry-theme-colour 'link))))
    (widgetry-hover-parts
     (append
     ;; The tag takes only the image-wide decorations of DECO; a `:bare'
     ;; button (an icon alone) has none.
     (when (and tag (not (widget-get widget :bare)))
      (list (list tag tag-face nil nil
                  (cl-loop for (k v) on deco by #'cddr
                           when (memq k '(:border :border-color))
                           append (list k v)))))
     (list (list (if (eq disabled 'hidden)
                     (make-string (string-width (widgetry-button--label widget)) ?\s)
                   (widgetry-button--label widget))
                 face fill fill-face deco)))
     (if (or disabled inactive) 0.0
       (widgetry-hover-phase (or (widget-get widget :group) widget)
                             (if (widget-get widget :group) widget t))))))

(defvar widgetry-button-hold-map
  (let ((map (make-sparse-keymap)))
    (define-key map [touchscreen-begin] #'widgetry-button-touch)
    (set-keymap-parent map widgetry-button-map)
    map)
  "Keymap of a hold button: `widgetry-button-map' and the touch hold.")

(defun widgetry-button--create (widget)
  "Insert WIDGET; the pointer lights it, and slides a drag button's hint."
  (widgetry-insert widget)
  (when-let* ((overlay (widget-get widget :widgetry-overlay)))
    (when (eq (widgetry-button--kind widget) 'hold)
      (overlay-put overlay 'keymap widgetry-button-hold-map))
    (overlay-put overlay 'help-echo
                 (lambda (&rest _)
                   (widgetry-hover-enter widget)
                   (widgetry-button--hover widget)
                   nil))))

(defcustom widgetry-button-motion-time 0.4
  "Seconds of the slide a drag button shows as the pointer enters it."
  :type 'number
  :group 'widgetry)

(defun widgetry-button--hover (widget)
  "Run the slide hint on WIDGET, if it is a drag button in the `motion' style.
Called as the pointer moves over it; a running animation is left alone,
so it costs a timer only while it plays."
  (when (and (eq (widgetry-button--style widget) 'motion)
             (eq (widgetry-button--kind widget) 'drag)
             (not (widget-get widget :motion-timer))
             (not widgetry-active-gesture))
    (let ((start (float-time))
          (span widgetry-button-motion-time))
      (widget-put widget :motion-timer
                  (run-with-timer
                   0 0.04
                   (lambda ()
                     (let ((phase (/ (- (float-time) start) span)))
                       (when (or (>= phase 1.0) widgetry-active-gesture)
                         (cancel-timer (widget-get widget :motion-timer))
                         (widget-put widget :motion-timer nil)
                         (setq phase 0.0))
                       (widget-put widget :motion phase)
                       (widgetry-redraw widget))))))))

(defun widgetry-button--ease-stop (widget)
  "Stop easing the fill of WIDGET."
  (when-let* ((timer (widget-get widget :ease)))
    (cancel-timer timer)
    (widget-put widget :ease nil)))

(defun widgetry-button--ease (widget)
  "Ease the fill of WIDGET from where it is to full in `widgetry-button-ease-time'."
  (widgetry-button--ease-stop widget)
  (let ((from (widget-get widget :fill))
        (start (float-time)))
    (widget-put widget :ease
                (run-with-timer
                 0 0.02
                 (lambda ()
                   (let* ((tt (min 1.0 (/ (- (float-time) start)
                                          (max 0.001 widgetry-button-ease-time))))
                          (eased (- 1 (expt (- 1 tt) 3))))
                     (widget-put widget :fill (+ from (* eased (- (if (< from 0) -1.0 1.0) from))))
                     (when (>= tt 1.0) (widgetry-button--ease-stop widget))
                     (widgetry-redraw widget)))))))

(defun widgetry-button--arm (widget ready fill)
  "Set WIDGET to READY with FILL; on arming, ease the fill in to full."
  (cond ((and ready (not (widget-get widget :ready)))
         (widgetry-button--ease widget))
        ((not ready)
         (widgetry-button--ease-stop widget)
         (widget-put widget :fill fill)))
  (widget-put widget :ready ready))

(defun widgetry-button--fill (distance width &optional lead)
  "The fraction, 0.0 to 1.0, of a button of WIDTH pixels filled by DISTANCE pixels.
The fill is complete LEAD pixels (one character by default) before the
confirm point, so the full fill shows before the tag turns armed."
  (let ((span (max 1 (- (or widgetry-button-confirm-distance width)
                        (or lead (frame-char-width))))))
    (max 0.0 (min 1.0 (/ (float distance) span)))))

(defun widgetry-button--confirmed-p (distance width)
  "Non-nil if dragging DISTANCE pixels confirms a button of WIDTH pixels."
  (>= distance (or widgetry-button-confirm-distance width)))

(defun widgetry-button--width (widget)
  "The drag length of WIDGET in pixels: its value's full width, so the fill's
edge stays under the pointer."
  (* (string-width (format "%s" (widget-value widget))) (frame-char-width)))

(defun widgetry-button--redraw (widget)
  "Draw WIDGET again."
  (widgetry-redraw widget))

(defun widgetry-button--hit-p (position widget)
  "Non-nil if buffer POSITION is on WIDGET: its node and part
\(`widgetry-on-target-p')."
  (widgetry-on-target-p position widget))

(defun widgetry-button--over-p (event widget)
  "Non-nil if the mouse EVENT is over WIDGET.
A widget drawn as part of a bigger image has an `:over-function', called
with WIDGET and EVENT; otherwise the buffer position decides.
A WIDGET a redraw replaced counts as the one now in its place."
  (setq widget (widgetry-live widget))
  (if-let* ((over (widget-get widget :over-function)))
      (funcall over widget event)
    (let* ((position (widgetry-button--event-position event))
           (overlay (widget-get widget :widgetry-overlay))
           (inside (and position overlay (<= (overlay-start overlay) position)
                        (< position (overlay-end overlay)))))
      ;; A position on the overlay decides (a row's segments share one);
      ;; else a surface-drawn button asks its pixels.
      (if inside
          (widgetry-button--hit-p position widget)
        (widgetry-button--over-surface-p event widget)))))

(defun widgetry-button--release (widget)
  "Look pressed for `widgetry-button-press-time', then normal again."
  (widget-put widget :pressed nil)
  (widgetry-button--redraw widget))

(defun widgetry-button--hint-end (widget)
  "Stop showing the hint of WIDGET."
  (when-let* ((timer (widget-get widget :hint)))
    (cancel-timer timer)
    (widget-put widget :hint nil)
    (widgetry-button--redraw widget)))

(defun widgetry-button--hint (widget)
  "Show the hint on WIDGET for `widgetry-button-hint-time'."
  (widget-put widget :hint
              (run-with-timer widgetry-button-hint-time nil
                              #'widgetry-button--hint-end widget))
  (widgetry-button--redraw widget))

(defun widgetry-button--press (widget)
  "Press WIDGET from the keyboard or a click.
A :confirm button shows its hint first, and presses if it shows already.
Return non-nil if it was pressed."
  (unless (or (widget-get widget :disabled) (widgetry-inert-p widget))
    (cond ((widget-get (widgetry-live widget) :pressed)
           ;; A fast second press while the first still shows: ignored
           (message "Already pressed")
           nil)
          ((not (widget-get widget :confirm))
           (widgetry-button--do-press widget)
           t)
          ((widget-get widget :hint)
           (widgetry-button--hint-end widget)
           (widgetry-button--do-press widget)
           t)
          (t (widgetry-button--hint widget)
             nil))))

(defun widgetry-button--do-press (widget)
  "Look pressed, then tell the `:notify' of WIDGET (the live one: `widgetry-live')."
  (setq widget (widgetry-live widget))
  (widgetry-answer-gate
   widget (lambda ()
            (widget-put widget :pressed t)
            (widget-put widget :ripple
                        (append (or (widget-get widget :ripple-at) '(0.5 0.5)) (list (float-time))))
            (widget-put widget :ripple-at nil)
            (widgetry-flash widget)
            (run-with-timer widgetry-button-press-time nil #'widgetry-button--release widget)
            (widget-apply widget :notify widget))))

(defun widgetry-button-press (&optional event)
  "Press the button at point, or under the mouse EVENT.
A :confirm button shows a hint; pressing again within
`widgetry-button-hint-time' confirms it."
  (interactive (list last-nonmenu-event))
  (widgetry-button--press (widgetry-widget-at event 'button)))

(defun widgetry-button--event-position (event)
  "The buffer position under the mouse EVENT, or nil."
  (and (mouse-event-p event)
       (posn-point (event-end event))))

(defun widgetry-button--over-surface-p (event widget)
  "Non-nil if the mouse EVENT is inside the shader surface drawing WIDGET.
Over a Neomacs surface a movement event can carry no buffer position, or
one beside the overlay, so the pixels decide: the surface's box from
where its overlay starts."
  (when-let* (((mouse-event-p event))
              (display (or (widget-get widget :gpu-display)
                           (widget-get (widget-get widget :group) :gpu-display)))
              (posn (event-end event))
              (xy (posn-x-y posn))
              (overlay (widget-get widget :widgetry-overlay))
              ((windowp (posn-window posn)))
              (start (posn-at-point (overlay-start overlay) (posn-window posn)))
              (x0 (car-safe (posn-x-y start)))
              (y0 (cdr-safe (posn-x-y start))))
    (let ((w (plist-get (cdr display) :width))
          (h (max (plist-get (cdr display) :height)
                  (frame-char-height (window-frame (posn-window posn))))))
      (and (<= x0 (car xy) (+ x0 w)) (<= (- y0 h) (cdr xy) (+ y0 (* 2 h)))))))

(defun widgetry-button--event-x (event)
  "The x pixel of the mouse EVENT in its window, or nil."
  (and (mouse-event-p event)
       (car-safe (posn-x-y (event-end event)))))

(defun widgetry-button--event-share (event widget)
  "Where the mouse EVENT is on the surface of WIDGET, as (X Y) shares, or nil."
  (when-let* ((x (widgetry-button--event-x event))
              (display (widget-get widget :gpu-display))
              (overlay (widget-get widget :widgetry-overlay))
              (start (posn-at-point (overlay-start overlay) (posn-window (event-end event))))
              (x0 (car-safe (posn-x-y start))))
    (list (min 1.0 (max 0.0 (/ (float (- x x0)) (plist-get (cdr display) :width)))) 0.5)))

(defvar widgetry-button--touch nil
  "Non-nil while `widgetry-button--hold' follows a finger instead of a mouse.")

(defun widgetry-button--hold (widget)
  "Fill WIDGET while the mouse is held; return non-nil if released armed.
Moving off the button restarts the hold when the pointer comes back, so a
jittering pointer never cancels it for good; only the release decides."
  (let ((start (float-time))
        (armed nil)
        (off nil)
        (shown -1)
        (widgetry-active-gesture widget))
    (setq cursor-type nil)
    (unwind-protect
        (track-mouse
          (while (let ((next (if widgetry-button--touch
                                 (read-event nil nil 0.02)
                               (widgetry-read-event 0.02))))
                   (cond ((null next)
                          (let ((fill (min 1.0 (/ (- (float-time) start)
                                                  (max 0.01 widgetry-button-hold-time)))))
                            ;; Redraw only when the track grew a visible step.
                            (unless (or off (= (setq fill (/ (floor (* fill 24)) 24.0)) shown))
                              (setq armed (>= fill 1.0) shown fill)
                              (widget-put widget :glow (cons fill (- (float-time) start)))
                              (widget-put widget :ready (and armed 'hold))
                              (widgetry-button--redraw widget)))
                          t)
                         ((eq (car-safe next) 'mouse-movement)
                          ;; A movement that names no buffer position (Neomacs sends
                          ;; such over a surface) says nothing: it never cancels.
                          (if (or (widgetry-button--over-p next widget)
                                  (not (integerp (widgetry-button--event-position next))))
                              (when off (setq off nil start (float-time)))
                            (unless off
                              (setq off t armed nil shown -1)
                              (widget-put widget :glow nil)
                              (widget-put widget :ready nil)
                              (widgetry-button--redraw widget)))
                          t)
                         ((eq (car-safe next) 'touchscreen-update) t)
                         ;; A touch the system cancelled (its third element) arms nothing.
                         ((eq (car-safe next) 'touchscreen-end)
                          (when (nth 2 next) (setq armed nil))
                          nil)
                         ((and (mouse-event-p next) (memq 'down (event-modifiers next))) t)
                         ((mouse-event-p next) nil)
                         ((memq (car-safe next) '(switch-frame select-window help-echo
                                                  focus-in focus-out))
                          t)
                         (t nil)))))
      (setq cursor-type t)
      (widget-put widget :fill 0.0)
      (widget-put widget :glow nil)
      (widget-put widget :ready nil))
    armed))

(defun widgetry-button-drag (event &optional widget)
  "Follow the mouse pressed on the button under EVENT.
Releasing it on the button presses it; releasing elsewhere cancels.  On a
:confirm button, drag left to fill it, and release full to confirm; a
click only shows the hint.  WIDGET is the button, by default the one
under EVENT."
  (interactive "e")
  (let ((widget (or widget (widgetry-widget-at event 'button))))
    (if (not (widgetry-button-active-p widget))
        ;; The first click on an inactive button only selects its window
        (when-let* ((window (posn-window (event-start event)))
                    ((window-live-p window)))
          (select-window window))
      (widget-put widget :ripple-at (widgetry-button--event-share event widget))
      (if (eq (widget-get widget :confirm) 'hold)
          (if (and (widgetry-button--hold widget) (not (widget-get widget :disabled)))
              (widgetry-button--do-press widget)
            (widgetry-button--redraw widget)
            (widgetry-button--hold-hint widget event))
        (widgetry-button--drag-confirm event widget)))))

(defun widgetry-button--hold-hint (widget event)
  "Show the hint on WIDGET after a hold that ended unarmed, at EVENT's end.
EVENT nil is a touch, which cannot leave the button."
  (when (and (not (widget-get widget :disabled))
             (or (not (mouse-event-p event)) (widgetry-button--over-p event widget)))
    (widgetry-button--hint widget)))

(defun widgetry-button-touch (event &optional segment)
  "Follow the finger that touched a hold button at EVENT, a `touchscreen-begin'.
SEGMENT is the button of a group the touch landed on, if any.
Android turns a long press into a selection, never into the mouse press that
`widgetry-button-drag' follows, so a hold button reads the touch itself:
holding it for `widgetry-button-hold-time' and lifting confirms, lifting
earlier shows the hint."
  (interactive "e")
  (let* ((posn (cdr (cadr event)))
         (widget (or segment
                     (and (windowp (posn-window posn)) (integerp (posn-point posn))
                          (with-current-buffer (window-buffer (posn-window posn))
                            (get-char-property (posn-point posn) 'button))))))
    (when (and widget (widgetry-button-active-p widget))
      (let ((armed (let ((widgetry-button--touch t)) (widgetry-button--hold widget))))
        (if (and armed (not (widget-get widget :disabled)))
            (widgetry-button--do-press widget)
          (widgetry-button--redraw widget)
          (widgetry-button--hold-hint widget nil))))))

(defun widgetry-button--drag-confirm (event widget)
  "Follow a drag on the button WIDGET pressed by EVENT; see `widgetry-button-drag'."
  (let* ((confirm (widget-get widget :confirm))
         (width (widgetry-button--width widget))
         (start (widgetry-button--event-x event))
         (last event)
         (release nil)
         (moved nil)
         (armed nil)
         (dirty nil)
         (drawn 0.0)
         (drawn-armed nil)
         (widgetry-active-gesture widget))
    (setq cursor-type nil)
    (unwind-protect
        (track-mouse
          (while (let ((next (if dirty
                                           (widgetry-read-event widgetry-button-drag-interval)
                                         (widgetry-read-event))))
                   (cond ((null next)
                          ;; A pause after throttled motion: draw where it stopped.
                          (when dirty
                            (setq dirty nil drawn (float-time))
                            (widgetry-button--redraw widget))
                          t)
                         ((eq (car-safe next) 'mouse-movement)
                          (setq last next)
                          (when (and confirm start (widgetry-button--event-x next))
                            (setq moved t)
                            ;; Drag left, toward the tag: the fill grows from the right.
                            (let* ((distance (- start (widgetry-button--event-x next)))
                                   (now-armed (widgetry-button--confirmed-p distance width)))
                              (setq armed now-armed)
                              (widgetry-button--arm
                               widget now-armed
                               (- (widgetry-button--fill distance width 0)))
                              ;; The state is set per event, the image drawn at most once
                              ;; an interval (a redraw renders the SVG), and at once when
                              ;; the tag arms or disarms.
                              (if (or (not (eq now-armed drawn-armed))
                                      (>= (- (float-time) drawn) widgetry-button-drag-interval))
                                  (setq dirty nil drawn (float-time) drawn-armed now-armed)
                                (setq dirty t))
                              (unless dirty (widgetry-button--redraw widget))))
                          t)
                         ;; Only a button release ends the drag; focus,
                         ;; help-echo and other events in between do not.
                         ((and (mouse-event-p next)
                               (memq 'down (event-modifiers next)))
                          t)
                         ((mouse-event-p next) (setq release next) nil)
                         ((memq (car-safe next) '(switch-frame select-window help-echo
                                                  focus-in focus-out))
                          t)
                         (t (setq release next) nil)))))
      (setq cursor-type t))
    (let* ((end (if (mouse-event-p release) release last))
           (x (widgetry-button--event-x end)))
      (cond ((not confirm)
             (when (widgetry-button--over-p end widget)
               (widgetry-button--press widget)))
            (t
             (widgetry-button--arm widget nil 0.0)
             ;; Armed by the last movement confirms, even if the release
             ;; lands outside the window, where it has no x.
             (if (and moved start (not (widget-get widget :disabled))
                      (if x (widgetry-button--confirmed-p (- start x) width) armed))
                 (widgetry-button--do-press widget)
               (widgetry-button--redraw widget)
               (when (and (not moved) (not (widget-get widget :disabled))
                          (widgetry-button--over-p end widget))
                 (widgetry-button--hint widget))))))))

(provide 'widgetry-button)
;;; widgetry-button.el ends here
