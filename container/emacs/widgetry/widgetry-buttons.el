;;; widgetry-buttons.el --- A row of touching buttons -*- lexical-binding: t; -*-

;; This is free and unencumbered software released into the public domain.

;; Package-Requires: ((emacs "29.1"))

;;; Commentary:

;; A `widget' for related buttons drawn as one row, touching, in one image
;; like `widgetry-chips'.  Each segment is a `widgetry-button' of its own,
;; with an optional :tag, hover, hold track and activation
;; flash; :buttons lists them as plists of a :label and any button
;; keyword (:notify, :confirm, :disabled ...).  RET or SPC presses the
;; segment at point; h and l (or left and right) move between segments.
;;
;;   (widget-create 'widgetry-buttons
;;                  :buttons '((:label "Compact" :confirm hold
;;                              :notify (lambda (&rest _) (message "compact")))
;;                             (:label "Settings"
;;                              :notify (lambda (&rest _) (message "settings")))))
;;
;; A flash or an armed outline surrounds the whole row, since the row is
;; one image.

;;; Code:

(require 'cl-lib)
(require 'widgetry-core)
(require 'widgetry-button)

(defvar widgetry-buttons-map
  (let ((map (make-sparse-keymap)))
    (define-key map [down-mouse-1] #'widgetry-buttons-drag)
    (define-key map (kbd "RET") #'widgetry-buttons-press)
    (define-key map (kbd "SPC") #'widgetry-buttons-press)
    (dolist (key (list "h" [left]))
      (define-key map key #'widgetry-buttons-previous))
    (dolist (key (list "l" [right]))
      (define-key map key #'widgetry-buttons-next))
    ;; Only a hold segment takes the touch; the filter gives nil for any other,
    ;; so the key stays unbound there and Emacs emulates the tap as before.
    (define-key map [touchscreen-begin]
                '(menu-item "" widgetry-buttons-touch
                            :filter widgetry-buttons--touch-filter))
    map)
  "Keymap for button groups.")
(widgetry-click-bind widgetry-buttons-map)

(define-widget 'widgetry-buttons-segment 'widgetry-button
  "One button of a `widgetry-buttons' row, drawn as part of the row."
  ;; The row it belongs to.
  :group nil
  :parts (lambda (segment)
           (widgetry-buttons--parts (widget-get segment :group)))
  :over-function #'widgetry-buttons--over-p)

(define-widget 'widgetry-buttons 'item
  "A row of touching buttons."
  :buttons nil
  ;; The segment widgets, made on creation.
  :segments nil
  :keymap widgetry-buttons-map
  :hover-own t
  :hover-key #'widgetry-buttons--hover-key
  :widgetry-type '(buttons)
  :value-create #'widgetry-buttons--create
  :value-set #'widgetry-value-set
  :parts #'widgetry-buttons--parts
  :suppress-face t
  :format "%v")

(defun widgetry-buttons--segment (group spec)
  "A segment widget of GROUP from its SPEC, a plist with :label."
  (let ((args (copy-sequence spec)))
    (apply #'widget-convert 'widgetry-buttons-segment
           :group group
           :value (format " %s " (plist-get args :label))
           (cl-loop for (k v) on args by #'cddr
                    unless (eq k :label) append (list k v)))))

(defun widgetry-buttons-measure (window)
  "Plist of how the newest button row of WINDOW's buffer is drawn, for
troubleshooting: the window's columns and body pixels, each segment's and the
row's pixel width, the row's height in lines, the label's face and font."
  (with-current-buffer (window-buffer window)
    (let* ((group (cl-loop for o in (sort (overlays-in (point-min) (point-max))
                                          (lambda (a b) (> (overlay-start a) (overlay-start b))))
                           for w = (overlay-get o 'button)
                           when (and (consp w) (eq (widget-type w) 'widgetry-buttons))
                           return w))
           (overlay (and group (widget-get group :widgetry-overlay)))
           (start (and overlay (overlay-start overlay)))
           (end (and overlay (overlay-end overlay)))
           (font (and start (font-at (min (1+ start) (1- end)) window)))
           (drawn (lambda (from to) (car (window-text-pixel-size window from to)))))
      (list :cols (window-body-width window) :px (window-body-width window t)
            :drawn (and start
                        (let ((at start))
                          (mapcar (lambda (n) (prog1 (funcall drawn at (+ at n)) (setq at (+ at n))))
                                  (widgetry-buttons--widths group))))
            :row-px (and start (funcall drawn start end))
            :lines (and start (/ (cdr (window-text-pixel-size window start end))
                                 (max 1 (default-line-height))))
            :face (and start (get-text-property (min (1+ start) (1- end)) 'face))
            :font (and font (let ((q (query-font font)))
                              (list :name (aref q 0) :size (aref q 1) :space (aref q 6))))))))

(defun widgetry-buttons--segment-parts (_group segment)
  "The parts of SEGMENT, their spaces no-break ones: `word-wrap' breaks a row
only at the plain space between two segments, so a button never splits and a
row too wide for its window wraps between buttons, at any width."
  (mapcar (lambda (part) (cons (string-replace " " "\u00a0" (car part)) (cdr part)))
          (widgetry-button--parts segment)))

(defun widgetry-buttons--parts (group)
  "The look of GROUP: the parts of each segment in turn, a divider between."
  (cl-loop for segment in (widget-get group :segments)
           for first = t then nil
           for parts = (widgetry-buttons--segment-parts group segment)
           append (if first parts
                    (cons (widgetry-part-divided (car parts)) (cdr parts)))))

(defun widgetry-buttons--widths (group)
  "The characters each segment of GROUP shows."
  (let ((gap (if (widgetry-graphic-p (widgetry--frame (current-buffer))) 0 1)))
    (cl-loop for segment in (widget-get group :segments)
             for first = t then nil
             collect (+ (if first 0 gap)
                        (cl-loop for part in (widgetry-buttons--segment-parts group segment)
                                 sum (length (car part)))))))

(defun widgetry-buttons--index (group offset)
  "Index of the segment of GROUP at OFFSET into its text."
  (let ((end 0) (index 0))
    (cl-loop for width in (widgetry-buttons--widths group)
             for i from 0
             do (setq end (+ end width))
             when (< offset end) return (setq index i)
             finally (setq index (max 0 (1- (length (widget-get group :segments))))))
    index))

(defun widgetry-buttons--segment-at (group offset)
  "The segment of GROUP at OFFSET into its text."
  (nth (widgetry-buttons--index group offset) (widget-get group :segments)))

(defun widgetry-buttons--event-segment (group event)
  "The segment of GROUP under the mouse EVENT, or nil if it is not over GROUP."
  (let* ((posn (event-start event))
         (overlay (widget-get group :widgetry-overlay)))
    (when (and (integerp (posn-point posn)) overlay (overlay-buffer overlay)
               (<= (overlay-start overlay) (posn-point posn)) (< (posn-point posn) (overlay-end overlay)))
      (widgetry-buttons--segment-at group (widgetry-click-offset group event)))))

(defun widgetry-buttons--over-p (segment event)
  "Non-nil if the mouse EVENT is over SEGMENT."
  (eq segment (ignore-errors
                (widgetry-buttons--event-segment (widget-get segment :group) event))))

(defun widgetry-buttons--point-offset (group)
  "Offset of point into the text of GROUP."
  (- (point) (overlay-start (widget-get group :widgetry-overlay))))

(defun widgetry-buttons--pointer-segment (group)
  "The segment of GROUP under the mouse pointer, from its pixel position."
  (let* ((overlay (widget-get group :widgetry-overlay))
         (window (get-buffer-window (overlay-buffer overlay)))
         (pointer (mouse-pixel-position))
         (start (and window (posn-at-point (overlay-start overlay) window))))
    (when (and start (eq (car pointer) (window-frame window)) (cadr pointer))
      (let ((column (floor (- (cadr pointer)
                              (car (window-inside-pixel-edges window))
                              (car (posn-x-y start)))
                           (frame-char-width (car pointer)))))
        (cl-loop for segment in (widget-get group :segments)
                 for width in (mapcar (lambda (w) (widgetry--cells (make-string w ?x) nil))
                                      (widgetry-buttons--widths group))
                 do (setq column (- column width))
                 when (< column 0) return segment)))))

(defun widgetry-buttons--hover-key (group)
  "The segment of GROUP under the pointer, or nil."
  (and (widgetry-pointer-offset group)
       (ignore-errors (widgetry-buttons--pointer-segment group))))

(defun widgetry-buttons--create (group)
  "Insert GROUP, and make the `motion' style of its segments follow the pointer."
  (widget-put group :segments
              (mapcar (lambda (spec) (widgetry-buttons--segment group spec))
                      (widget-get group :buttons)))
  ;; the no-break spaces of the labels (see `widgetry-buttons--segment-parts') show plain
  (setq-local nobreak-char-display nil)
  (widgetry-insert group)
  (when-let* ((overlay (widget-get group :widgetry-overlay)))
    (dolist (segment (widget-get group :segments))
      (widget-put segment :widgetry-overlay overlay))
    (overlay-put overlay 'help-echo
                 (lambda (&rest _)
                   (widgetry-hover-enter group)
                   (when-let* ((segment (ignore-errors (widgetry-buttons--pointer-segment group))))
                     (widgetry-button--hover segment))
                   nil))))

(defun widgetry-buttons-segment-at (&optional event)
  "The segment at point, or under the mouse EVENT."
  (let* ((group (widgetry-widget-at event 'buttons)))
    (widgetry-buttons--segment-at
     group (if (mouse-event-p event)
               (widgetry-click-offset group event)
             (widgetry-buttons--point-offset group)))))

(defun widgetry-buttons-press (&optional event)
  "Press the segment at point, or under the mouse EVENT."
  (interactive (list last-nonmenu-event))
  (widgetry-button--press (widgetry-buttons-segment-at event)))

(defun widgetry-buttons-drag (event)
  "Follow the mouse pressed on the segment under EVENT, as a button does."
  (interactive "e")
  (widgetry-button-drag event (widgetry-buttons-segment-at event)))

(defun widgetry-buttons--touch-segment (event)
  "The hold segment under the touch EVENT, a `touchscreen-begin', or nil."
  (when-let* ((posn (cdr-safe (car-safe (cdr-safe event))))
              ((windowp (posn-window posn)))
              ((integerp (posn-point posn)))
              (group (with-current-buffer (window-buffer (posn-window posn))
                       (get-char-property (posn-point posn) 'button)))
              ((eq (widget-type group) 'widgetry-buttons))
              (segment (ignore-errors
                         (widgetry-buttons--event-segment group (list 'mouse-1 posn))))
              ((eq (widgetry-button--kind segment) 'hold)))
    segment))

(defun widgetry-buttons--touch-filter (command)
  "COMMAND when the touch being read lands on a hold segment, else nil."
  (and (widgetry-buttons--touch-segment last-input-event) command))

(defun widgetry-buttons-touch (event)
  "Run the touch hold of the hold segment under EVENT, a `touchscreen-begin'."
  (interactive "e")
  (when-let* ((segment (widgetry-buttons--touch-segment event)))
    (widgetry-button-touch event segment)))

(defun widgetry-buttons--move(steps)
  "Move point STEPS segments along the group at point, stopping at its ends."
  (let* ((group (widgetry-widget-at nil 'buttons))
         (widths (widgetry-buttons--widths group))
         (index (max 0 (min (1- (length widths))
                            (+ steps (widgetry-buttons--index
                                      group (widgetry-buttons--point-offset group)))))))
    (goto-char (+ (overlay-start (widget-get group :widgetry-overlay))
                  (apply #'+ (seq-take widths index))))))

(defun widgetry-buttons-next ()
  "Move point to the next segment."
  (interactive)
  (widgetry-buttons--move 1))

(defun widgetry-buttons-previous ()
  "Move point to the previous segment."
  (interactive)
  (widgetry-buttons--move -1))

(defun widgetry-buttons-width (group)
  "Cells the image of GROUP takes in the frame showing this buffer."
  (let ((frame (widgetry--frame (current-buffer))))
    (apply #'+ (mapcar (lambda (p)
                         (+ (widgetry--cells (car p) frame)
                            (if (and (plist-get (nth 4 p) :divider) (not (widgetry-graphic-p frame))) 1 0)))
                       (widgetry-buttons--parts group)))))

(provide 'widgetry-buttons)
;;; widgetry-buttons.el ends here
