;;; widgetry-gpu-test.el --- Tests for widgetry-gpu -*- lexical-binding: t; -*-

;; The GPU path with `neomacs-surface' stubbed: what is made, set and destroyed.

(require 'ert)
;; Never a stale widgetry-gpu.elc beside a newer source (a run once passed on one)
(setq load-prefer-newer t)
(require 'widgetry-gpu)
(require 'widgetry-toggle)
(require 'widgetry-selector)

(defvar widgetry-gpu-test--log nil "Calls to the stubbed surface functions, newest first.")

(defvar widgetry-gpu-test--timers nil "Timers asked for in a test, as (SECONDS . THUNK), newest first.")

(defmacro widgetry-gpu-test--with (gpu &rest body)
  "Run BODY with `widgetry-gpu' GPU, a graphic frame and surfaces stubbed.
No surface of another test is known and no timer outlives BODY: one that fired
later would destroy a surface of the next test, or a real one in a live Emacs."
  (declare (indent 1))
  `(let ((widgetry-gpu ,gpu) (widgetry-gpu-test--log nil) (widgetry-gpu-test--timers nil)
         (widgetry-gpu--surfaces nil) (n 0))
     (cl-letf (((symbol-function 'widgetry-graphic-p) (lambda (&rest _) t))
               ((symbol-function 'run-with-timer)
                (lambda (secs _repeat fn &rest args)
                  (push (cons secs (lambda () (apply fn args))) widgetry-gpu-test--timers)
                  (timer-create)))
               ((symbol-function 'widgetry-svg)
                (lambda (parts _frame) (list 'image :type 'svg :data (format "%S" (mapcar #'car parts)))))
               ((symbol-function 'neomacs-surface-create)
                (lambda (&rest args) (push (cons 'create args) widgetry-gpu-test--log) (cl-incf n)))
               ((symbol-function 'neomacs-surface-set-uniform)
                (lambda (id k v) (push (list 'set id k v) widgetry-gpu-test--log)))
               ((symbol-function 'neomacs-surface-destroy)
                (lambda (id) (push (list 'destroy id) widgetry-gpu-test--log))))
       (with-temp-buffer ,@body))))

(defun widgetry-gpu-test--count (op)
  (seq-count (lambda (e) (eq (car e) op)) widgetry-gpu-test--log))

(defun widgetry-gpu-test--display (widget)
  (overlay-get (widget-get widget :widgetry-overlay) 'display))

(defun widgetry-gpu-test--kind (type &rest args)
  "Check a TYPE widget made with ARGS: a surface with the GPU, an image without."
  (dolist (gpu '(t nil))
    (widgetry-gpu-test--with gpu
      (let ((w (apply #'widget-create type args)))
        (should (eq (car (widgetry-gpu-test--display w)) (if gpu 'surface 'image)))
        (should (= (if gpu 1 0) (widgetry-gpu-test--count 'create)))))))

(ert-deftest widgetry-gpu-link ()
  (widgetry-gpu-test--kind 'widgetry-link :value " Docs " :url "https://example.org"))

(ert-deftest widgetry-gpu-secret ()
  (widgetry-gpu-test--kind 'widgetry-secret :value " Token "))

(ert-deftest widgetry-gpu-text ()
  (widgetry-gpu-test--kind 'widgetry-text :value "main" :placeholder "branch"))

(ert-deftest widgetry-gpu-text-new-value-makes-a-new-surface ()
  (widgetry-gpu-test--with t
    (let ((w (widget-create 'widgetry-text :value "a")))
      (widget-value-set w "b")
      (widgetry-redraw w)
      (should (eq (car (widgetry-gpu-test--display w)) 'surface))
      (should (= 2 (widgetry-gpu-test--count 'create))))))

(ert-deftest widgetry-gpu-slider ()
  (widgetry-gpu-test--kind 'widgetry-slider :value 1.5))

(ert-deftest widgetry-gpu-vector-is-one-surface-per-axis ()
  (widgetry-gpu-test--with t
    (let ((w (widget-create 'widgetry-vector :value [1.0 2.0 3.0])))
      (should (= 3 (widgetry-gpu-test--count 'create)))
      (dolist (child (widget-get w :children))
        (should (eq (car (widgetry-gpu-test--display child)) 'surface)))))
  (widgetry-gpu-test--with nil
    (let ((w (widget-create 'widgetry-vector :value [1.0 2.0])))
      (dolist (child (widget-get w :children))
        (should (eq (car (widgetry-gpu-test--display child)) 'image))))))

(ert-deftest widgetry-gpu-meter ()
  (widgetry-gpu-test--kind 'widgetry-meter :value 0.4))

(ert-deftest widgetry-gpu-meter-hover-only-sets-uniforms ()
  (widgetry-gpu-test--with t
    (let ((w (widget-create 'widgetry-meter :value 0.4)))
      (widget-put w :hover-alist '((t . 1.0)))
      (widgetry-redraw w)
      (should (= 1 (widgetry-gpu-test--count 'create))))))

(ert-deftest widgetry-gpu-off-draws-svg ()
  (widgetry-gpu-test--with nil
    (let ((w (widget-create 'widgetry-button :value " Go ")))
      (should (eq (car (widgetry-gpu-test--display w)) 'image))
      (should (zerop (widgetry-gpu-test--count 'create))))))

(ert-deftest widgetry-gpu-button-is-a-surface-over-its-svg ()
  (widgetry-gpu-test--with t
    (let* ((w (widget-create 'widgetry-button :value " Go "))
           (d (widgetry-gpu-test--display w))
           (create (assq 'create widgetry-gpu-test--log)))
      (should (eq (car d) 'surface))
      (should (eq (car (plist-get (cdr create) :channel0)) 'image))
      (should (string-match-p "mainImage" (plist-get (cdr create) :shader))))))

(ert-deftest widgetry-gpu-press-and-hover-only-set-uniforms ()
  (widgetry-gpu-test--with t
    (let* ((w (widget-create 'widgetry-button :value " Go ")) (d (widgetry-gpu-test--display w)))
      (widget-put w :pressed t)
      (widget-put w :hover-alist '((t . 0.5)))
      (widgetry-redraw w)
      (should (= 1 (widgetry-gpu-test--count 'create)))
      (should (eq d (widgetry-gpu-test--display w)))
      (should (seq-find (lambda (e) (equal e (list 'set 1 's [0.5 1.0 0.0 0.0]))) widgetry-gpu-test--log))
      ;; at rest again afterwards: the widget's own state is untouched
      (should (widget-get w :pressed)))))

(ert-deftest widgetry-gpu-hold-fill-is-a-uniform ()
  (widgetry-gpu-test--with t
    (let ((w (widget-create 'widgetry-button :value " Del " :confirm 'hold)))
      (widget-put w :glow '(0.5 . 0.3))
      (widgetry-redraw w)
      (widget-put w :glow '(1.0 . 0.6))
      (widget-put w :ready 'hold)
      (widgetry-redraw w)
      (should (= 1 (widgetry-gpu-test--count 'create)))
      (should (equal (nth 3 (seq-find (lambda (e) (and (eq (car e) 'set) (eq (nth 2 e) 's)))
                                      widgetry-gpu-test--log))
                     [0.0 0.0 1.0 1.0])))))

(ert-deftest widgetry-gpu-new-label-makes-a-new-surface ()
  (widgetry-gpu-test--with t
    (let ((w (widget-create 'widgetry-toggle :value nil)))
      (widget-value-set w t)
      (widgetry-redraw w)
      (should (= 2 (widgetry-gpu-test--count 'create)))
      ;; The old surface is on screen until redisplay shows the new: kept alive a while
      (should-not (assq 'destroy widgetry-gpu-test--log))
      (should (equal (mapcar #'car widgetry-gpu-test--timers) (list widgetry-gpu-retire-time)))
      (should (< 0.05 widgetry-gpu-retire-time 1))
      (funcall (cdar widgetry-gpu-test--timers))
      ;; then it goes, once, and the new one stays
      (should (equal (seq-filter (lambda (e) (eq (car e) 'destroy)) widgetry-gpu-test--log)
                     '((destroy 1))))
      ;; a later redraw that drops nothing destroys nothing more
      (widgetry-redraw (widget-create 'widgetry-button :value " B "))
      (should (= 1 (widgetry-gpu-test--count 'destroy))))))

(ert-deftest widgetry-gpu-theme-change-makes-a-new-surface ()
  (widgetry-gpu-test--with t
    (let ((w (widget-create 'widgetry-button :value " Go ")) (c "#123456"))
      (cl-letf (((symbol-function 'widgetry-theme-colour) (lambda (&rest _) c)))
        (widgetry-redraw w) (setq c "#654321") (widgetry-redraw w))
      (should (= 3 (widgetry-gpu-test--count 'create))))))

(ert-deftest widgetry-gpu-surface-of-a-dropped-overlay-is-destroyed ()
  (widgetry-gpu-test--with t
    (let ((a (widget-create 'widgetry-button :value " A ")))
      (widgetry-redraw a)
      (should (= 0 (widgetry-gpu-test--count 'destroy)))
      (delete-overlay (widget-get a :widgetry-overlay))
      (widgetry-redraw (widget-create 'widgetry-button :value " B "))
      ;; A's surface goes, B's stays
      (should (equal (seq-filter (lambda (e) (eq (car e) 'destroy)) widgetry-gpu-test--log)
                     '((destroy 1))))
      (should (= 1 (length widgetry-gpu--surfaces))))))

(ert-deftest widgetry-gpu-drag-fill-is-a-signed-uniform ()
  (widgetry-gpu-test--with t
    (let ((w (widget-create 'widgetry-button :value " Rm " :confirm t :style 'flat)))
      (should (eq (car (widgetry-gpu-test--display w)) 'surface))
      (widget-put w :fill -0.4)
      (widgetry-redraw w)
      (should (= 1 (widgetry-gpu-test--count 'create)))
      (should (= -0.4 (aref (nth 3 (seq-find (lambda (e) (and (eq (car e) 'set) (eq (nth 2 e) 'r)))
                                             widgetry-gpu-test--log))
                            2)))
      (should (= -0.4 (widget-get w :fill))))))

(ert-deftest widgetry-gpu-off-draws-drag-button-as-svg ()
  (widgetry-gpu-test--with nil
    (let ((w (widget-create 'widgetry-button :value " Rm " :confirm t)))
      (should (eq (car (widgetry-gpu-test--display w)) 'image)))))

(ert-deftest widgetry-gpu-falls-back-for-other-states ()
  (widgetry-gpu-test--with t
    (let ((drag (widget-create 'widgetry-button :value " Rm " :confirm t :status 'pending))
          (busy (widget-create 'widgetry-button :value " Run " :status 'pending))
          (meter (widget-create 'widgetry-selector :value "a" :choices '("a" "b") :fill 0.4)))
      (dolist (w (list drag busy meter))
        (should (eq (car (widgetry-gpu-test--display w)) 'image))))))

(ert-deftest widgetry-gpu-chip-span ()
  (widgetry-gpu-test--with t
    (let ((w (widget-create 'widgetry-chips :choices '("aa" "bb") :value nil)))
      (widget-put w :hover-alist '((1 . 1.0)))
      (widgetry-redraw w)
      (let ((r (nth 3 (seq-find (lambda (e) (and (eq (car e) 'set) (eq (nth 2 e) 'r)))
                                widgetry-gpu-test--log))))
        (should (< 0.5 (aref r 0) (aref r 1)))
        (should (<= (aref r 1) 1.0))))))

(ert-deftest widgetry-gpu-chip-face-colour ()
  (widgetry-gpu-test--with t
    (defface widgetry-gpu-test-red '((t :foreground "#ff0000")) "Test.")
    (let* ((w (widget-create 'widgetry-chips :choices '(aa bb) :value '(bb)
                             :faces '((bb . widgetry-gpu-test-red))))
           (parts (plist-get (widgetry-gpu--chips w) :parts)))
      (should (eq (car (widgetry-gpu-test--display w)) 'surface))
      ;; lit chip: filled with the colour, black text by contrast
      (should (equal "#ff0000" (plist-get (nth 1 (nth 2 parts)) :background)))
      (should (equal "#000000" (plist-get (nth 1 (nth 2 parts)) :foreground))))))

(ert-deftest widgetry-gpu-button-row-is-one-surface ()
  (widgetry-gpu-test--with t
    (let* ((g (widget-create 'widgetry-buttons :buttons '((:label "Now") (:label "Later"))))
           (second (cadr (widget-get g :segments))))
      (should (eq (car (widgetry-gpu-test--display g)) 'surface))
      (widget-put g :hover-alist (list (cons second 1.0)))
      (widgetry-redraw second)
      (should (= 1 (widgetry-gpu-test--count 'create)))
      (let ((r (nth 3 (seq-find (lambda (e) (and (eq (car e) 'set) (eq (nth 2 e) 'r)))
                                widgetry-gpu-test--log))))
        (should (< 0.3 (aref r 0) (aref r 1)))
        (should (<= (aref r 1) 1.0))))))

(ert-deftest widgetry-gpu-ripple-is-a-uniform-that-ends ()
  (widgetry-gpu-test--with t
    (let ((w (widget-create 'widgetry-button :value " Go ")))
      (widget-put w :ripple (list 0.25 0.5 (- (float-time) 0.15)))
      (widgetry-redraw w)
      (let ((v (nth 3 (seq-find (lambda (e) (and (eq (car e) 'set) (eq (nth 2 e) 'w)))
                                widgetry-gpu-test--log))))
        (should (= 0.25 (aref v 0)))
        (should (< 0.3 (aref v 2) 0.8)))
      (widget-put w :ripple (list 0.25 0.5 (- (float-time) 1.0)))
      (setq widgetry-gpu-test--log nil)
      (widgetry-redraw w)
      (should (member '(set 1 w [0.0 0.0 0.0 0.0]) widgetry-gpu-test--log))
      (should (= 0 (widgetry-gpu-test--count 'create))))))

(defmacro widgetry-gpu-test--two-windows (&rest body)
  "Run BODY (WIDGET, SHOWN, OTHER bound) with a button in SHOWN and focus there."
  (declare (indent 0))
  `(save-window-excursion
     (delete-other-windows)
     (widgetry-gpu-test--with t
       (let* ((widget (widget-create 'widgetry-button :value " Toggles "
                                     :key '("s" . ignore)))
              (shown (selected-window)))
         (widget-setup)
         (set-window-buffer shown (current-buffer))
         (setq widgetry-button--focus shown)
         (let ((other (split-window)))
           (set-window-buffer other (get-buffer-create " *widgetry-other*"))
           ,@body)))))

(ert-deftest widgetry-gpu-board-buttons-take-the-gpu-path ()
  (widgetry-gpu-test--two-windows
    (should (eq 'surface (car (widgetry-gpu-test--display widget))))
    (should (= 1 (widgetry-gpu-test--count 'create)))))

(ert-deftest widgetry-gpu-focus-border-is-a-uniform-not-a-new-surface ()
  (widgetry-gpu-test--two-windows
    (let* ((buffer (current-buffer)) (tick (buffer-modified-tick)))
      (setq widgetry-gpu-test--log nil)
      (select-window other)
      (widgetry-button--sync)
      ;; the dimming eases by uniforms; a new surface or buffer change would flicker
      (should (= 0 (widgetry-gpu-test--count 'create)))
      (should (= 0 (widgetry-gpu-test--count 'destroy)))
      (should (= tick (buffer-modified-tick buffer)))
      ;; the focus border (r.w) fades out from 1.0; the text texture is untouched
      (let ((alpha (aref (nth 3 (seq-find (lambda (e) (and (eq (car e) 'set) (eq (nth 2 e) 'r)))
                                          widgetry-gpu-test--log))
                         3)))
        (should (< alpha 1.0))
        (should (> alpha 0.0)))
      ;; a state that did not change redraws nothing
      (setq widgetry-gpu-test--log nil)
      (widgetry-button--sync)
      (should-not widgetry-gpu-test--log))))

(ert-deftest widgetry-gpu-minibuffer-focus-does-not-flap ()
  (widgetry-gpu-test--two-windows
    (let ((widgetry-button--focus shown))
      (cl-letf (((symbol-function 'selected-window) (lambda () (minibuffer-window))))
        (setq widgetry-gpu-test--log nil)
        (widgetry-button--sync)
        (should (widgetry-button-active-p widget))
        (should-not widgetry-gpu-test--log)))))

(ert-deftest widgetry-gpu-failed-shader-is-an-error-warning ()
  "A surface that cannot be made warns once at :error and the widget draws as usual."
  (widgetry-gpu-test--with t
    (let ((widgetry-gpu--failed nil) warnings)
      (cl-letf (((symbol-function 'neomacs-surface-create) (lambda (&rest _) (error "Bad WGSL")))
                ((symbol-function 'display-warning) (lambda (_type _msg &optional level _buf) (push level warnings))))
        (let ((w (widget-create 'widgetry-text :value "a")))
          (widget-value-set w "b")
          (widgetry-redraw w)
          (should (equal warnings '(:error)))
          (should-not (eq (car-safe (widgetry-gpu-test--display w)) 'surface)))))))

(ert-deftest widgetry-gpu-selected-on-a-neomacs-feature-set ()
  "With `neomacs-surface-create' bound the GPU path is on by default and draws a surface."
    (widgetry-gpu-test--with nil
    (should (fboundp (quote neomacs-surface-create)))
    (setq widgetry-gpu (fboundp (quote neomacs-surface-create)))
    (should (eq (car (widgetry-gpu-test--display (widget-create 'widgetry-text :value "a"))) 'surface))))

(provide 'widgetry-gpu-test)
;;; widgetry-gpu-test.el ends here
