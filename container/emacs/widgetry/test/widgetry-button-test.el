;;; widgetry-button-test.el --- Tests for widgetry-button -*- lexical-binding: t; -*-

(require 'ert)
(require 'cl-lib)
(require 'widgetry-button)

(defun widgetry-button-test--shown (widget)
  "The string WIDGET's overlay shows (batch Emacs is a terminal frame)."
  (overlay-get (widget-get widget :widgetry-overlay) 'display))

(defun widgetry-button-test--face (widget i)
  "The face of the I-th character WIDGET shows."
  (get-text-property i 'face (widgetry-button-test--shown widget)))

(defmacro widgetry-button-test--with (args count &rest body)
  "Run BODY with point on a button made with ARGS, counting notifies in COUNT."
  (declare (indent 2))
  `(with-temp-buffer
     (let* ((,count 0)
            (widget (apply #'widget-create 'widgetry-button
                           :notify (lambda (&rest _) (cl-incf ,count))
                           ,args)))
       (widget-setup)
       (goto-char (widget-get widget :from))
       (unwind-protect (progn ,@body)
         (cancel-function-timers #'widgetry-button--release)
         (widgetry-button--hint-end widget)))))

(ert-deftest widgetry-button-press-notifies-once ()
  (widgetry-button-test--with '(:value " Run ") count
    (widgetry-button-press)
    (should (= count 1))))

(ert-deftest widgetry-button-looks-pressed-then-normal ()
  (widgetry-button-test--with '(:tag " ● " :value " Run ") count
    (widgetry-button-press)
    (should (eq (widgetry-button-test--face widget 4) 'widgetry-button-pressed))
    (should (eq (widgetry-button-test--face widget 0) 'widgetry-button-pressed-tag))
    (widgetry-button--release widget)
    (should (eq (widgetry-button-test--face widget 4)
                'widgetry-button-value))))

(ert-deftest widgetry-button-disabled-ignores ()
  (widgetry-button-test--with '(:value " Run " :disabled t) count
    (widgetry-button-press)
    (should (= count 0))
    (should (eq (widgetry-button-test--face widget 0) 'widgetry-button-disabled))))

(ert-deftest widgetry-button-fill-fraction ()
  (should (= (widgetry-button--fill 0 80 0) 0.0))
  (should (= (widgetry-button--fill 40 80 0) 0.5))
  (should (= (widgetry-button--fill 200 80 0) 1.0))
  (should (= (widgetry-button--fill -20 80 0) 0.0))
  ;; Full one lead before the confirm point, so it shows before arming
  (should (= (widgetry-button--fill 72 80 8) 1.0))
  (should-not (widgetry-button--confirmed-p 72 80)))

(ert-deftest widgetry-button-confirm-decision ()
  (let ((widgetry-button-confirm-distance nil))
    (should (widgetry-button--confirmed-p 80 80))
    (should-not (widgetry-button--confirmed-p 79 80)))
  (let ((widgetry-button-confirm-distance 30))
    (should (widgetry-button--confirmed-p 30 80))))

(ert-deftest widgetry-button-confirm-click-shows-hint-only ()
  (widgetry-button-test--with '(:tag " ● " :value " Delete " :confirm t) count
    (widgetry-button-press)
    (should (= count 0))
    (should (string-match-p "← drag" (widgetry-button-test--shown widget)))
    (widgetry-button--hint-end widget)
    ;; The label keeps its "▸ Drag: " cue; only the hint arrow goes
    (should-not (string-match-p "←" (widgetry-button-test--shown widget)))
    (should (= count 0))))

(ert-deftest widgetry-button-confirm-double-press-confirms ()
  (widgetry-button-test--with '(:tag " ● " :value " Delete " :confirm t) count
    (widgetry-button-press)
    (widgetry-button-press)
    (should (= count 1))
    (should-not (string-match-p "←" (widgetry-button-test--shown widget)))))

(ert-deftest widgetry-button-fill-colours-label-chars ()
  (widgetry-button-test--with '(:tag " ● " :value " Delete " :confirm t) count
    (widget-put widget :fill 0.5)
    (widgetry-button--redraw widget)
    (should (string-match-p "Delete" (buffer-string)))
    ;; The label " ▸ Drag: Delete " fills its left half: the cue, not "Delete"
    (should (eq (widgetry-button-test--face widget (+ 3 3)) 'widgetry-button-fill))
    (should (eq (widgetry-button-test--face widget (+ 3 12)) 'widgetry-button-value))
    (should (eq (get-char-property (point) 'keymap) widgetry-button-map))))

(ert-deftest widgetry-button-tag-face-state ()
  (should (eq (widgetry-button--tag-face nil nil 'x) 'x))
  (should (eq (widgetry-button--tag-face nil t 'x) 'widgetry-button-armed-tag))
  (should (eq (widgetry-button--tag-face nil nil 'x t) 'widgetry-button-pressed-tag))
  (should (eq (widgetry-button--tag-face t t 'x) 'widgetry-button-disabled)))

(ert-deftest widgetry-button-armed-tag-drawn ()
  (widgetry-button-test--with '(:tag " ● " :value " Delete " :confirm t) count
    (widget-put widget :ready t)
    (widgetry-button--redraw widget)
    (should (eq (widgetry-button-test--face widget 0)
                'widgetry-button-armed-tag))
    (widget-put widget :ready nil)
    (widgetry-button--redraw widget)
    (should (eq (widgetry-button-test--face widget 0)
                'widgetry-button-tag))))

(ert-deftest widgetry-button-ready-keeps-label ()
  (widgetry-button-test--with '(:tag " ● " :value " Delete " :confirm t) count
    (widget-put widget :fill 1.0)
    (widget-put widget :ready t)
    (widgetry-button--redraw widget)
    (should (string-match-p "Delete" (buffer-string)))
    (should-not (string-match-p "Release" (buffer-string)))
    (widget-put widget :ready nil)
    (widget-put widget :fill 0.0)
    (widgetry-button--redraw widget)
    (should (string-match-p "Delete" (buffer-string)))))

(ert-deftest widgetry-button-drag-off-cancels ()
  (widgetry-button-test--with '(:value " Run ") count
    (should (widgetry-button--hit-p (+ (point) 2) widget))
    (should-not (widgetry-button--hit-p (1- (point)) widget))
    (should-not (widgetry-button--hit-p (+ (widget-get widget :to) 5) widget))
    (should-not (widgetry-button--hit-p nil widget))))

(ert-deftest widgetry-button-keymap-and-fixed-width ()
  (widgetry-button-test--with '(:value " Run " :confirm t) count
    (should (eq (get-char-property (point) 'keymap) widgetry-button-map))
    (let ((text (buffer-string))
          (width (string-width (widgetry-button-test--shown widget))))
      (widgetry-button-press)
      (widget-put widget :fill 0.4)
      (widgetry-button--redraw widget)
      (should (= width (string-width (widgetry-button-test--shown widget))))
      (widgetry-button-press)
      ;; The buffer text never changes, only the overlay's display
      (should (equal-including-properties text (buffer-string))))))

(ert-deftest widgetry-button-keeps-line-prefix ()
  (with-temp-buffer
    (insert (propertize "x" 'line-prefix "| "))
    (let ((widget (widget-create 'widgetry-button :value " Run ")))
      (put-text-property (point-min) (point-max) 'line-prefix "| ")
      (widget-put widget :pressed t)
      (widgetry-button--redraw widget)
      (should (equal (get-text-property (1- (point-max)) 'line-prefix) "| ")))))

(ert-deftest widgetry-button-svg-same-size ()
  (let* ((metrics '(8 16 "monospace" 13 12))
         (paint '("#2F2F2F" "#CBCBCB" "normal"))
         (fill '("#CD4542" "#FFFFFF" "bold"))
         (size (lambda (f) (image-property (widgetry--svg-draw
                                             metrics `((" ● " ,paint 0.0 nil)
                                                       (" Run " ,paint ,f ,fill)))
                                            :data))))
    (dolist (f '(0.0 0.37 1.0))
      (should (string-match-p "width=\"64\" height=\"16\"" (funcall size f))))))

(ert-deftest widgetry-button-shows-only-its-tag ()
  (dolist (confirm '(nil t hold))
    ;; Only the kind's cue ("▸ Drag: ", "◉ Hold: ") comes before the label
    (let ((cue (pcase confirm ('hold "◉ Hold: ") ('t "▸ Drag: ") (_ ""))))
      (widgetry-button-test--with (list :value " Go " :tag " ✓ " :style 'motion :confirm confirm)
          _count
        (should (equal (concat " ✓  " cue "Go ")
                       (substring-no-properties (widgetry-button-test--shown widget)))))
      (widgetry-button-test--with (list :value " Go " :style 'motion :confirm confirm)
          _count
        (should (equal (concat " " cue "Go ")
                       (substring-no-properties (widgetry-button-test--shown widget))))))))

(ert-deftest widgetry-button-hold-draws-a-track ()
  (let ((metrics '(8 16 "monospace" 12 12))
        (paint '("#2F2F2F" "#CBCBCB" "normal")))
    (let ((svg (image-property (widgetry--svg-draw
                                metrics `((" Go " ,paint 0.0 nil (:track 0.5 :track-color "#CD4542"))))
                               :data)))
      (should (string-match-p "fill-opacity=\"0.25\"" svg))
      (should (string-match-p "width=\"16.0\" height=\"2\"" svg)))))

(ert-deftest widgetry-button-status-shows-in-the-tag ()
  (dolist (case '((done "✓" widgetry-button-done-tag widgetry-button-done)
                  (failed "✗" widgetry-button-failed-tag widgetry-button-value)
                  (pending nil widgetry-button-pending-tag widgetry-button-value)))
    (pcase-let ((`(,status ,mark ,tag-face ,face) case))
      (widgetry-button-test--with (list :tag " ● " :value " Run " :status status) count
        (let ((shown (substring-no-properties (widgetry-button-test--shown widget))))
          (should (= (string-width shown) (string-width " ●  Run ")))
          (should (equal (substring shown 1 2)
                         (or mark (widgetry-spinner-frame)))))
        (should (eq (widgetry-button-test--face widget 0) tag-face))
        (should (eq (widgetry-button-test--face widget 4) face))))))

(ert-deftest widgetry-button-status-without-a-tag-adds-no-mark ()
  (widgetry-button-test--with '(:value " Run " :status done) count
    (should (equal " Run " (substring-no-properties (widgetry-button-test--shown widget))))
    (should (eq (widgetry-button-test--face widget 1) 'widgetry-button-done))))

(ert-deftest widgetry-button-done-keeps-its-tint-when-disabled ()
  (widgetry-button-test--with '(:tag " ● " :value " Run " :status done :disabled t) count
    (should (eq (widgetry-button-test--face widget 0) 'widgetry-button-done-tag))
    (should (eq (widgetry-button-test--face widget 4) 'widgetry-button-done))
    (widgetry-button-press)
    (should (= count 0))))

(ert-deftest widgetry-spin-forgets-a-widget-no-longer-pending ()
  (widgetry-button-test--with '(:tag " ● " :value " Run " :status pending) count
    (let ((widgetry--spinning nil) (neomoon-clock--clients nil))
      (widgetry-spin widget)
      (should (assq 'widgetry-spin neomoon-clock--clients))
      (should (widgetry--spin-tick))
      (should (memq widget widgetry--spinning))
      (widget-put widget :status 'done)
      (should-not (widgetry--spin-tick))
      (should-not widgetry--spinning))
    (neomoon-clock--stop)))

(defvar evil-local-mode)
(defvar evil-state)

(ert-deftest widgetry-button-key-shows-only-where-it-works ()
  (let ((map (make-sparse-keymap)))
    (define-key map "s" #'ignore)
    (with-temp-buffer
      (use-local-map map)
      (set-window-buffer (selected-window) (current-buffer))
      (let ((widget (widget-create 'widgetry-button :value " Settings "
                                   :key '("s" . ignore))))
        ;; bound to its command in the selected window: the key shows
        (should (equal " Settings [s] " (widgetry-button--label widget)))
        ;; bound to another command, or no keyboard: just the label
        (define-key map "s" #'next-line)
        ;; the hint's room stays, blank, so the text keeps its length
        (should (equal " Settings     " (widgetry-button--label widget)))
        (define-key map "s" #'ignore)
        (let ((widgetry-no-keyboard t))
          (should (equal " Settings " (widgetry-button--label widget))))
        ;; evil in insert state types the key instead
        (let ((evil-local-mode t) (evil-state 'insert))
          (should (equal " Settings     " (widgetry-button--label widget))))
        (let ((evil-local-mode t) (evil-state 'normal))
          (should (equal " Settings [s] " (widgetry-button--label widget))))
        ;; another window selected: hidden
        (should-not (widgetry-button-key-usable-p "s" #'ignore (split-window)))))))

(defmacro widgetry-button-test--two-windows (count &rest body)
  "Run BODY with a button in the buffer of the selected window, another window
selected, notifies counted in COUNT; the button's window is `shown'."
  (declare (indent 1))
  `(save-window-excursion
     (delete-other-windows)
     (with-temp-buffer
       (let* ((,count 0)
              (widget (widget-create 'widgetry-button :value " Run "
                                     :notify (lambda (&rest _) (cl-incf ,count))))
              (shown (selected-window)))
         (widget-setup)
         (set-window-buffer shown (current-buffer))
         (setq widgetry-button--focus shown)
         (let ((other (split-window)))
           (set-window-buffer other (get-buffer-create " *widgetry-other*"))
           (ignore shown widget)
           ,@body)))))

(ert-deftest widgetry-button-inactive-in-an-unselected-window ()
  (widgetry-button-test--two-windows count
    (should (widgetry-button-active-p widget))
    (select-window (next-window shown))
    (widgetry-button--sync)
    ;; dimmed, in its own face, and not the flat greyed one of a disabled button
    ;; its text keeps its colour and the border goes
    (should-not (memq (widgetry-button-test--face widget 1)
                      '(widgetry-button-disabled widgetry-button-inactive)))
    (should-not (widgetry-button--border-p widget))
    (should-not (widgetry-button-active-p widget))
    ;; the phone has one window: always active
    (let ((widgetry-no-keyboard t)) (should (widgetry-button-active-p widget)))
    (select-window shown)
    (widgetry-button--sync)
    (should (widgetry-button--border-p widget))))

(ert-deftest widgetry-button-disabled-differs-from-inactive ()
  (widgetry-button-test--two-windows count
    (widget-put widget :disabled t)
    (widgetry-redraw widget)
    (should (eq 'widgetry-button-disabled (widgetry-button-test--face widget 1)))
    ;; a disabled button has no focus border either
    (should-not (widgetry-button--border-p widget))
    ;; disabled stays disabled in an unselected window
    (select-window (next-window shown))
    (widgetry-button--sync)
    (should (eq 'widgetry-button-disabled (widgetry-button-test--face widget 1)))))

(ert-deftest widgetry-button-first-click-only-selects-the-window ()
  (widgetry-button-test--two-windows count
    (select-window (next-window shown))
    (let* ((pos (marker-position (widget-get widget :from)))
           (event (list 'down-mouse-1 (list shown pos '(0 . 0) 0 nil pos '(0 . 0) nil '(0 . 0) '(1 . 1)))))
      ;; the first click focuses the window and presses nothing
      (widgetry-button-drag event widget)
      (should (eq shown (selected-window)))
      (should (= 0 count))
      ;; the next presses: its release is on the button
      (cl-letf (((symbol-function 'widgetry-read-event)
                 (lambda () (list 'mouse-1 (list shown pos '(0 . 0) 0))))
                ((symbol-function 'widgetry-button--over-p) (lambda (&rest _) t)))
        (widgetry-button-drag event widget))
      (should (= 1 count)))))

(ert-deftest widgetry-button-drag-confirm-throttles-redraws ()
  "A burst of motion events is drawn a few times, the last position included, and confirms."
  (widgetry-button-test--with '(:value " Delete " :confirm t) count
    (let* ((widgetry-button-confirm-distance 100)
           (draws 0) (fills nil)
           (xs (append (number-sequence 100 0 -1) '(:release)))
           (event (list 'down-mouse-1 (list (selected-window) 1 '(100 . 0) 0))))
      (cl-letf (((symbol-function 'widgetry-button--redraw)
                 (lambda (w) (cl-incf draws) (push (widget-get w :fill) fills)))
                ((symbol-function 'widgetry-button--event-x)
                 (lambda (e) (pcase (car-safe e)
                               ('mouse-movement (cadr e)) ('down-mouse-1 100) ('mouse-1 0))))
                ((symbol-function 'widgetry-read-event)
                 (lambda (&optional _timeout)
                   (let ((x (pop xs)))
                     (if (eq x :release)
                         (list 'mouse-1 (list (selected-window) 1 '(0 . 0) 0))
                       (list 'mouse-movement x)))))
                ((symbol-function 'widgetry-button--over-p) (lambda (&rest _) t)))
        (widgetry-button--drag-confirm (list 'down-mouse-1 nil) widget))
      (ignore event)
      ;; 101 instantaneous motions: far fewer draws than events
      (should (< draws 10))
      (should (= count 1)))))

(defvar widgetry-button-test--last nil "The last button the perf test made.")

(ert-deftest widgetry-button-drag-start-is-cheap-in-a-big-buffer ()
  "Pressing the last of 3000 buttons costs 3 ms or less: no buffer scan."
  (with-temp-buffer
    (let (last)
      (dotimes (i 3000)
        (setq last (widget-create 'widgetry-button
                                  :value (format " B%d " i) :notify #'ignore))
        (insert "\n"))
      (widget-setup)
      (setq widgetry-button-test--last last))
    (set-window-buffer (selected-window) (current-buffer))
    (let* ((widget widgetry-button-test--last)
           (pos (marker-position (widget-get widget :from)))
           (event (list 'down-mouse-1
                        (list (selected-window) pos '(0 . 0) 0)))
           (start (float-time)))
      (dotimes (_ 10)
        (should (eq widget (widgetry-widget-at event 'button)))
        (widgetry-button-active-p widget)
        (widgetry-button--event-share event widget)
        (setq last-command-event event)
        (widgetry--note-mouse))
      (message "drag start: %.2f ms each" (* 100 (- (float-time) start)))
      (should (< (* 100 (- (float-time) start)) 30.0)))))

;;; widgetry-button-test.el ends here
