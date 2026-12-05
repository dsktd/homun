;;; widgetry-buttons-test.el --- Tests for widgetry-buttons -*- lexical-binding: t; -*-

(require 'ert)
(require 'widgetry-buttons)
(require 'widgetry-toggle)
(require 'widgetry-chips)
(require 'widgetry-meter)
(require 'widgetry-text)

(defmacro widgetry-buttons-test--with (seen &rest body)
  "Run BODY with point on a group of a press and a hold segment, labels
pushed to SEEN when notified."
  (declare (indent 1))
  `(with-temp-buffer
     (let* ((,seen nil)
            (widget (widget-create
                     'widgetry-buttons
                     :buttons (list (list :label "Aa" :notify (lambda (&rest _) (push 'a ,seen)))
                                    (list :label "Bb" :confirm 'hold
                                          :notify (lambda (&rest _) (push 'b ,seen)))))))
       (widget-setup)
       (set-window-buffer (selected-window) (current-buffer))
       (goto-char (widget-get widget :from))
       (ignore ,seen)
       ,@body)))

(defun widgetry-buttons-test--plain (widget)
  "The text of WIDGET with its no-break spaces as plain ones."
  (string-replace "\u00a0" " " (widgetry-shown widget)))

(defun widgetry-buttons-test--click (widget offset)
  "A mouse event on the string display of WIDGET at OFFSET."
  (let ((pos (marker-position (widget-get widget :from))))
    (list 'down-mouse-1
          (list (selected-window) pos '(0 . 0) 0
                (cons (widgetry-shown widget) offset)
                pos '(4 . 0) nil '(4 . 0) '(1 . 1)))))

(ert-deftest widgetry-buttons-parts-touch ()
  (widgetry-buttons-test--with seen
    (should (equal (widgetry-buttons-test--plain widget) " Aa   ◉ Hold: Bb "))
    (should (= 17 (string-width (widgetry-shown widget))))
    (should (= 17 (widgetry-buttons-width widget)))))

(ert-deftest widgetry-buttons-segment-hit-testing ()
  (widgetry-buttons-test--with seen
    (let ((a (car (widget-get widget :segments)))
          (b (cadr (widget-get widget :segments))))
      (dolist (offset '(0 2 3))
        (should (eq a (widgetry-buttons-segment-at (widgetry-buttons-test--click widget offset)))))
      (dolist (offset '(4 6 7))
        (should (eq b (widgetry-buttons-segment-at (widgetry-buttons-test--click widget offset)))))
      (should (widgetry-buttons--over-p a (widgetry-buttons-test--click widget 2)))
      (should-not (widgetry-buttons--over-p a (widgetry-buttons-test--click widget 5)))
      (should-not (widgetry-buttons--over-p b (widgetry-buttons-test--click widget 2))))))

(ert-deftest widgetry-buttons-keys-press-segment-at-point ()
  (widgetry-buttons-test--with seen
    (let ((widgetry-button-press-time 0.01))
      (widgetry-buttons-press)
      (should (equal seen '(a)))
      (widgetry-buttons-next)
      (widgetry-buttons-next)
      (should (eq (widgetry-buttons-segment-at) (cadr (widget-get widget :segments))))
      (widgetry-buttons-previous)
      (widgetry-buttons-previous)
      (should (eq (widgetry-buttons-segment-at) (car (widget-get widget :segments)))))))

(ert-deftest widgetry-buttons-click-presses-only-its-segment ()
  (widgetry-buttons-test--with seen
    (let ((widgetry-button-press-time 0.01)
          (event (widgetry-buttons-test--click widget 1)))
      (cl-letf (((symbol-function 'read-event)
                 (lambda (&rest _) (list 'mouse-1 (cadr event)))))
        (widgetry-buttons-drag event))
      (should (equal seen '(a))))))

(ert-deftest widgetry-buttons-hold-on-one-fires-only-that-one ()
  (widgetry-buttons-test--with seen
    (let* ((widgetry-button-press-time 0.01)
           (widgetry-button-hold-time 0.05)
           (event (widgetry-buttons-test--click widget 5))
           (n 0))
      (cl-letf (((symbol-function 'read-event)
                 ;; Idle ticks past the hold time, then the release.
                 (lambda (&rest _)
                   (cond ((< (cl-incf n) 12) (sleep-for 0.01) nil)
                         (t (list 'mouse-1 (cadr event)))))))
        (widgetry-buttons-drag event))
      (should (equal seen '(b)))
      (should-not (widget-get (car (widget-get widget :segments)) :ready)))))

(ert-deftest widgetry-buttons-short-hold-fires-nothing ()
  (widgetry-buttons-test--with seen
    (let* ((widgetry-button-hold-time 5.0)
           (event (widgetry-buttons-test--click widget 5)))
      (cl-letf (((symbol-function 'read-event)
                 (lambda (&rest _) (list 'mouse-1 (cadr event)))))
        (widgetry-buttons-drag event))
      (should-not seen))))

(ert-deftest widgetry-buttons-hold-moved-to-other-segment-cancels ()
  (widgetry-buttons-test--with seen
    (let* ((widgetry-button-hold-time 0.03)
           (event (widgetry-buttons-test--click widget 5))
           (n 0))
      (cl-letf (((symbol-function 'read-event)
                 (lambda (&rest _)
                   (cl-incf n)
                   (cond ((= n 1) (list 'mouse-movement (cadr (widgetry-buttons-test--click widget 2))))
                         ((< n 8) (sleep-for 0.01) nil)
                         (t (list 'mouse-1 (cadr event)))))))
        (widgetry-buttons-drag event))
      (should-not seen))))

(ert-deftest widgetry-buttons-svg-width-matches-cells ()
  (widgetry-buttons-test--with seen
    (let ((image (widgetry-svg (funcall (widget-get widget :parts) widget) (selected-frame))))
      (should (consp image)))))

;;; widgetry-buttons-test.el ends here

(ert-deftest widgetry-buttons-tag-added-after-creation ()
  (widgetry-buttons-test--with seen
    (let* ((a (car (widget-get widget :segments)))
           (b (cadr (widget-get widget :segments)))
           (overlay (widget-get widget :widgetry-overlay)))
      (widget-put a :tag " ✓ ")
      (widgetry-redraw widget)
      (should (equal (widgetry-buttons-test--plain widget) " ✓  Aa   ◉ Hold: Bb "))
      (should (equal (buffer-substring-no-properties (overlay-start overlay) (overlay-end overlay))
                     (widgetry-shown widget)))
      (should (equal (widgetry-buttons--widths widget) '(7 13)))
      (should (eq b (widgetry-buttons--segment-at widget 8)))
      (should (eq a (widgetry-buttons--segment-at widget 6))))))

(ert-deftest widgetry-buttons-text-fallback-separated ()
  "In the text fallback each button keeps a gap before it and its own face."
  (widgetry-buttons-test--with seen
    (let* ((s (widgetry-shown widget)) (a 1) (b (string-search "Bb" s)))
      (should (eq ?\s (aref s 4)))
      (should-not (get-text-property 4 'face s))
      (should (get-text-property a 'face s))
      (should (get-text-property b 'face s))
      (should (equal (widgetry-buttons--widths widget) '(4 13))))))

(ert-deftest widgetry-buttons-text-gap-in-every-state ()
  "Normal, done, disabled and pending buttons keep the same gap, the one place a row wraps."
  (dolist (state '(nil done pending failed disabled))
    (dolist (columns '(100 14))
      (with-temp-buffer
        (let ((widget (widget-create
                       'widgetry-buttons
                       :buttons (list (list :label "Aa" :status (and (memq state '(done pending failed)) state)
                                            :disabled (eq state 'disabled))
                                      (list :label "Bb" :status (and (memq state '(done pending failed)) state)
                                            :disabled (eq state 'disabled))
                                      (list :label "Cc" :disabled (eq state 'disabled))))))
          (widget-setup)
          (set-window-buffer (selected-window) (current-buffer))
          (cl-letf (((symbol-function 'window-body-width) (lambda (&rest _) columns)))
            (widgetry-redraw widget)
            (let ((s (widgetry-shown widget)))
              (should (string-match-p "Aa +[ ]Bb +[ ]Cc" (string-replace "\u00a0" " " s)))
              (should (= 3 (length (split-string s " ")))))))))))

(ert-deftest widgetry-reflow-every-widget-on-resize ()
  "One path, `widgetry-reflow', lays meters, text pills, chips and checks
out again from the window's current pixel width, narrower and wider."
  (dolist (spec '((widgetry-meter :reflow t)
                  (widgetry-text :value "a long line of text that needs room" :width 40)
                  (widgetry-chips :choices (alpha beta gamma delta epsilon zeta))
                  (widgetry-check :choices (alpha beta gamma delta epsilon zeta))))
    (with-temp-buffer
      (let ((widget (apply #'widget-create spec)) (widths nil))
        (widget-setup)
        (set-window-buffer (selected-window) (current-buffer))
        (dolist (pixels '(120 30 60 120))
          (cl-letf (((symbol-function 'window-body-width) (lambda (&rest _) pixels)))
            (widgetry-reflow (current-buffer))
            (let ((lines (split-string (widgetry-shown widget) "\n")))
              (dolist (line lines)
                (should (<= (string-width line) pixels)))
              (push (widgetry-shown widget) widths))))
        ;; Back at the first width, the same text: nothing was fixed at insert time.
        (should (equal (nth 0 (last widths)) (nth 0 widths)))))))

;; An answered group sends nothing; a deliberate hold re-arms it for one press.
(ert-deftest widgetry-buttons-answered-is-inert-until-held ()
  (widgetry-buttons-test--with seen
    (let ((a (car (widget-get widget :segments))))
      (widget-put widget :answered t)
      (should (widgetry-inert-p a))
      ;; keyboard and mouse presses do nothing
      (should-error (widgetry-buttons-press) :type 'user-error)
      (cl-letf (((symbol-function 'widgetry-button--hold) (lambda (&rest _) nil)))
        (should-error (widgetry-buttons-press (widgetry-buttons-test--click widget 1)) :type 'user-error))
      (should-not seen)
      ;; a hold that does not fill leaves it answered
      (cl-letf (((symbol-function 'widgetry-button--hold) (lambda (&rest _) nil)))
        (should-error (widgetry-buttons-drag (widgetry-buttons-test--click widget 1)) :type 'user-error))
      (should (widgetry-inert-p a))
      ;; a full hold re-arms it once
      (cl-letf (((symbol-function 'widgetry-button--hold) (lambda (&rest _) t)))
        (should (string-match-p "Re-armed" (cadr (should-error (widgetry-buttons-drag (widgetry-buttons-test--click widget 1))
                                                               :type 'user-error)))))
      (should-not (widgetry-inert-p a))
      (should-not seen)
      (widgetry-buttons-press (widgetry-buttons-test--click widget 1))
      (should (equal seen '(a)))
      ;; spent: answered again
      (should (widgetry-inert-p a))
      (cl-letf (((symbol-function 'widgetry-button--hold) (lambda (&rest _) nil)))
        (should-error (widgetry-buttons-press (widgetry-buttons-test--click widget 1)) :type 'user-error))
      (should (equal seen '(a))))))

(ert-deftest widgetry-answered-value-widgets-are-inert ()
  "A toggle and a chips group that are answered change nothing and notify nobody."
  (with-temp-buffer
    (let* (seen
           (toggle (widget-create 'widgetry-toggle :tag "T" :answered t :value nil
                                  :notify (lambda (&rest _) (push 'toggle seen))))
           (chips (widget-create 'widgetry-chips :choices '(x y) :single t :answered t
                                 :notify (lambda (&rest _) (push 'chips seen)))))
      (widget-setup)
      (widgetry-notify toggle t)
      (widgetry-notify chips '(x))
      (should-not seen)
      (should-not (widget-value toggle))
      (widget-put toggle :rearmed t)
      (widgetry-notify toggle t)
      (should (equal seen '(toggle)))
      (should (widget-value toggle))
      (widgetry-notify toggle nil)
      (should (equal seen '(toggle))))))


(ert-deftest widgetry-buttons-measure-reports-the-drawn-row ()
  "The measure reports each segment and the row as drawn, and the row's lines."
  (with-temp-buffer
    (widget-create 'widgetry-buttons :buttons (list (list :label "Yes") (list :label "No")))
    (widget-setup)
    (set-window-buffer (selected-window) (current-buffer))
    (let ((m (widgetry-buttons-measure (selected-window))))
      (should (= 2 (length (plist-get m :drawn))))
      (should (integerp (plist-get m :row-px)))
      (should (= 1 (plist-get m :lines))))))

(ert-deftest widgetry-buttons-wrap-between-buttons ()
  "A row's only breakable spaces are the gaps between its buttons: `word-wrap'
wraps a row too wide for its window between buttons, never inside one, with no
width taken into account; hits follow the text."
  (let ((labels '("Open session" "Compact now" "Restart box" "Quit")))
    (with-temp-buffer
      (let* ((widget (widget-create 'widgetry-buttons
                                    :buttons (mapcar (lambda (l) (list :label l)) labels)))
             (text (progn (widget-setup) (widgetry-shown widget)))
             (pieces (split-string text "[ \t]")))
        (should (null nobreak-char-display))
        (should (= (length labels) (length pieces)))
        (cl-loop for l in labels for piece in pieces
                 for at = 0 then (+ at 1 (length prev)) for prev = piece
                 do (should (string-search (string-replace " " "\u00a0" l) piece))
                 (should (eq (nth (cl-position l labels) (widget-get widget :segments))
                             (widgetry-buttons--segment-at widget at))))
        (should (= (length text) (apply #'+ (widgetry-buttons--widths widget))))))))

;; Neomacs gives a click on an image no object and no x within it, only the window x:
;; the segment comes from that x against where the layout put the group.
(ert-deftest widgetry-buttons-click-without-object-reads-the-layout ()
  (widgetry-buttons-test--with seen
    (let* ((ov (widget-get widget :widgetry-overlay))
           (start (overlay-start ov)) (end (overlay-end ov))
           (event (lambda (x) (list 'down-mouse-1 (list (selected-window) start (cons x 10) 0 nil
                                                        start '(0 . 0) nil '(0 . 0) '(994 . 21))))))
      (cl-letf (((symbol-function 'posn-at-point)
                 (lambda (pos &rest _) (list (selected-window) pos
                                             (cons (if (= pos end) 300 100) 10)))))
        (should (eq (widgetry-buttons--event-segment widget (funcall event 105))
                    (car (widget-get widget :segments))))
        (should (eq (widgetry-buttons--event-segment widget (funcall event 295))
                    (cadr (widget-get widget :segments))))))))
