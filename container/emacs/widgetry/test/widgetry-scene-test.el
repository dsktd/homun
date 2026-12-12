;;; widgetry-scene-test.el --- Tests for widgetry-scene -*- lexical-binding: t; -*-

(require 'ert)
(require 'widgetry-scene)

(defmacro widgetry-scene-test--with (source widgets &rest body)
  "Run BODY in a buffer with the scene SOURCE inserted as WIDGETS, text backend."
  (declare (indent 2))
  `(with-temp-buffer
     (let* ((widgetry-scene-backend 'text)
            (widgetry-scene--bound (make-hash-table :test #'equal))
            (widgetry-scene--last (make-hash-table :test #'equal))
            (widgetry-scene--moving nil)
            (,widgets (widgetry-scene-insert (widgetry-scene-read ,source))))
       (widget-setup)
       ,@body)))

;;;; Model

(ert-deftest widgetry-scene-reads-a-scene ()
  (let ((nodes (widgetry-scene-read "(scene (bar :label \"Build\" :value 0.42) (ring :value 12 :max 40))")))
    (should (equal (mapcar #'widgetry-scene-node-kind nodes) '(bar ring)))
    (should (= (widgetry-scene-node-to (cadr nodes)) 0.3)))
  (should (= 2 (length (widgetry-scene-read "(bar :value 1) (pulse)")))))

(ert-deftest widgetry-scene-refuses-what-it-does-not-know ()
  (dolist (source '("(scene (bar :value 0.5 :shader \"fn mainImage() { loop {} }\"))"
                    "(scene (canvas :value 1))"
                    "(scene (bar :value \"0.5\"))"
                    "(scene (bar :colour \"#ff0000\"))"
                    "(scene (bar :width 4000))"
                    "(scene (bar :label (format \"%s\" user-full-name)))"
                    "(scene (bar :bind \"a b\"))"
                    "(scene (bar :value 0.0e+NaN))"
                    "(scene)" "(progn (delete-file \"x\"))" "(scene (bar :value 0.5)" ""))
    (should-not (widgetry-scene-read source)))
  (should-not (widgetry-scene-read (format "(scene %s)" (mapconcat (lambda (_) "(bar)") (number-sequence 1 17) " "))))
  (should-not (widgetry-scene-read (format "(scene (spark :values %S))" (number-sequence 1 25))))
  (should-not (widgetry-scene-read (concat "(scene (bar :label \"" (make-string 4000 ?x) "\"))"))))

(ert-deftest widgetry-scene-clamps-numbers ()
  (let ((nodes (widgetry-scene-read "(scene (bar :value 7) (bar :value -3) (bar :value 1e999))")))
    (should (equal (mapcar #'widgetry-scene-node-to nodes) '(1.0 0.0 1.0)))))

(ert-deftest widgetry-scene-target-and-advance-ease ()
  (let ((node (car (widgetry-scene-read "(bar :value 0)"))))
    (should (widgetry-scene-target node 1 100.0))
    (should (widgetry-scene-advance node 100.175 0.35))
    (should (< 0.5 (widgetry-scene-node-value node) 1.0))
    (should-not (widgetry-scene-advance node 100.5 0.35))
    (should (= (widgetry-scene-node-value node) 1.0))
    (should (= (widgetry-scene-node-motion node) 0.0))
    ;; without a time it jumps
    (should-not (widgetry-scene-target node 0.25))
    (should (= (widgetry-scene-node-value node) 0.25))))

(ert-deftest widgetry-scene-spark-keeps-its-width ()
  (let ((node (car (widgetry-scene-read "(spark :values (1 2 3) :max 4 :width 3)"))))
    (widgetry-scene-target node 4)
    (should (equal (widgetry-scene-node-samples node) '(0.5 0.75 1.0)))
    (should (equal (widgetry-scene-amount node) "4"))))

(ert-deftest widgetry-scene-text-forms ()
  (pcase-let ((`(,bar ,ring ,pulse) (widgetry-scene-read "(bar :value 0.5 :width 4) (ring :value 3 :max 4 :unit \"x\") (pulse)")))
    (should (equal (widgetry-scene-blocks bar) "▰▰▱▱"))
    (should (equal (widgetry-scene-amount bar) " 50%"))
    (should (equal (widgetry-scene-blocks ring) "◕"))
    (should (equal (widgetry-scene-amount ring) "3/4x"))
    (should (equal (widgetry-scene-amount pulse) ""))))

(ert-deftest widgetry-scene-shaders-take-nothing-from-a-scene ()
  "The shader of a node is a constant of its kind."
  (should (equal (mapcar #'car widgetry-scene--wgsl) widgetry-scene-kinds)))

(ert-deftest widgetry-scene-svg-has-no-text ()
  (dolist (node (widgetry-scene-read "(bar :label \"<x>\" :value 0.5) (ring :value 0.3) (spark :values (0 1)) (pulse)"))
    (let ((svg (widgetry-scene-svg node 80 20)))
      (should (string-prefix-p "<svg" svg))
      (should-not (string-match-p "<text\\|<x>" svg)))))

;;;; Widget

(ert-deftest widgetry-scene-widget-text-and-publish ()
  (widgetry-scene-test--with "(scene (bar :label \"Build\" :value 0.5 :width 8 :bind \"t.build\")
                                     (spark :label \"fps\" :values (0 30 60) :max 60 :width 8 :bind \"t.fps\"))"
      widgets
    (should (equal (buffer-string) "Build ▰▰▰▰▱▱▱▱  50%\nfps   ▁▅█      60\n"))
    (widgetry-scene-publish "t.build" 1)
    (widgetry-scene-publish "t.fps" 15)
    (widgetry-scene-publish "t.fps" "not a number")
    (should (equal (buffer-string) "Build ▰▰▰▰▰▰▰▰ 100%\nfps   ▁▅█▃     15\n"))
    (should-not widgetry-scene--moving)
    (should (= (length widgets) 2))))

(ert-deftest widgetry-scene-widget-takes-the-last-published-value ()
  (with-temp-buffer
    (let ((widgetry-scene-backend 'text)
          (widgetry-scene--bound (make-hash-table :test #'equal))
          (widgetry-scene--last (make-hash-table :test #'equal)))
      (widgetry-scene-publish "t.p" 0.75)
      (widgetry-scene-insert (widgetry-scene-read "(bar :value 0 :width 4 :bind \"t.p\")"))
      (should (string-match-p "▰▰▰▱  75%" (buffer-string))))))

(ert-deftest widgetry-scene-widget-focus-and-keys ()
  (widgetry-scene-test--with "(scene (ring :label \"Tests\" :value 12 :max 40))" widgets
    (goto-char (point-min))
    (let ((widget (car widgets)))
      (should (eq (widget-at (point)) widget))
      (should (eq (get-char-property (point) 'keymap) widgetry-scene-map))
      (widget-put widget :focus t)
      (widgetry-redraw widget)
      (should (eq (get-text-property (point) 'face) 'widgetry-scene-focus))
      (widget-put widget :focus nil)
      (widgetry-redraw widget)
      (should (eq (get-text-property (point) 'face) 'widgetry-scene-label))
      (let (kill-ring)
        (widgetry-scene-copy)
        (should (equal (car kill-ring) "Tests 12/40")))
      (should (equal (widgetry-shown widget) "Tests ◔ 12/40")))))

(ert-deftest widgetry-scene-dead-widgets-leave-the-topic ()
  (widgetry-scene-test--with "(bar :bind \"t.x\")" widgets
    (ignore widgets)
    (let ((inhibit-read-only t) (inhibit-modification-hooks t)) (erase-buffer))
    (widgetry-scene-publish "t.x" 0.5)
    (should-not (gethash "t.x" widgetry-scene--bound))))

;;;; The gauges

(ert-deftest widgetry-scene-reads-the-gauge-kinds ()
  (let ((nodes (widgetry-scene-read
                "(gauge :value 30 :max 60 :target 45 :rows 3) (arc :value 0.5) (area :values (1 2))
                 (trail :values (1)) (heat :values (0 1)) (slots :values (1 0 1))")))
    (should (equal (mapcar #'widgetry-scene-node-kind nodes) '(gauge arc area trail heat slots)))
    (should (= (widgetry-scene-node-mark (car nodes)) 0.75))
    (should (= (widgetry-scene-node-rows (car nodes)) 3))
    (should (= (widgetry-scene-node-rows (cadr nodes)) 1)))
  (dolist (source '("(gauge :rows 5)" "(gauge :rows 1.5)" "(gauge :target \"x\")"))
    (should-not (widgetry-scene-read source))))

(ert-deftest widgetry-scene-gauge-kinds-as-text ()
  (let ((nodes (widgetry-scene-read
                "(gauge :value 0.5 :width 4) (heat :values (0 1) :width 3) (slots :values (1 0 1) :width 3)")))
    (should (equal (mapcar #'widgetry-scene-blocks nodes) '("▰▰▱▱" " █ " "●○●")))
    (should (equal (widgetry-scene-amount (nth 2 nodes)) "2/3"))))

(ert-deftest widgetry-scene-series-slide-with-a-time ()
  (let ((node (car (widgetry-scene-read "(area :values (0.2 0.4) :width 3)"))))
    (should (widgetry-scene-target node 0.8 10.0))
    (should (= (widgetry-scene-node-motion node) 1.0))
    (should-not (widgetry-scene-advance node 11.0 0.35))
    (should (= (widgetry-scene-node-value node) 0.8))
    (should (equal (widgetry-scene--p node) [3.0 0.0 0.8 3.0]))))

(ert-deftest widgetry-scene-gauge-kinds-draw-svg ()
  (dolist (source '("(gauge :value 0.4)" "(arc :value 0.4)" "(area :values (0.1 0.9))"
                    "(trail :values (0.1 0.9))" "(heat :values (0 1))" "(slots :values (1 0))"
                    "(bars :values (0.2 0.8))"))
    (should (string-prefix-p "<svg" (widgetry-scene-svg (car (widgetry-scene-read source)) 60 20)))))

(ert-deftest widgetry-scene-bars ()
  (let ((node (car (widgetry-scene-read "(bars :values (0 4 8) :max 8 :width 3)"))))
    (should (equal (widgetry-scene-blocks node) "▁▅█"))
    (should (equal (widgetry-scene-amount node) "8"))
    (should (equal (widgetry-scene--p node) [3.0 0.0 0.0 3.0]))
    (should (assq 'bars widgetry-scene--wgsl))))

;;;; Card backdrops

(defmacro widgetry-scene-test--dark (&rest body)
  "Run BODY as a frame with a dark default background (batch has none)."
  `(cl-letf (((symbol-function 'face-background) (lambda (&rest _) "#101010"))) ,@body))

(ert-deftest widgetry-scene-card-face-without-backdrop-is-unchanged ()
  (should-not (featurep 'neomacs-backdrop))
  (widgetry-scene-test--dark
   (let ((face (widgetry-scene-card-face "#cc8800" t 'doing 'g)))
    (should-not (plist-member face :backdrop))
    (should (equal (mapcar #'car (seq-partition face 2)) '(:box :background)))
    (should (equal (widgetry-scene-card-body "#cc8800" 'doing 'g)
                   (list :background (plist-get face :background)))))
   (should-not (plist-member (widgetry-scene-card-face "#cc8800") :backdrop))))

(ert-deftest widgetry-scene-card-face-gets-the-backdrop-of-its-state ()
  (unwind-protect
      (widgetry-scene-test--dark
        (provide 'neomacs-backdrop)
        (let ((face (widgetry-scene-card-face "#cc8800" t 'doing 'g)))
          (should (equal (plist-get (plist-get face :backdrop) :group) 'g))
          (should (equal (plist-get (plist-get face :backdrop) :shader)
                         (widgetry-backdrop-source 'grid)))
          (should (plist-get (widgetry-scene-card-body "#cc8800" 'doing 'g) :backdrop))
          (should-not (plist-member (widgetry-scene-card-body "#cc8800" 'doing 'g) :box)))
        ;; no fill, no backdrop
        (should-not (plist-member (widgetry-scene-card-face "#cc8800") :backdrop)))
    (setq features (delq 'neomacs-backdrop features))))

(ert-deftest widgetry-scene-ring-and-pulse-are-three-rows-square ()
  (widgetry-scene-test--with "(scene (ring :value 1 :max 4) (pulse) (ring :rows 2 :value 1 :max 4))" widgets
    (let ((ch (frame-char-height)))
      (should (equal (mapcar #'widgetry-scene--pixels widgets)
                     (list (cons (* 3 ch) (* 3 ch)) (cons (* 3 ch) (* 3 ch)) (cons (* 2 ch) (* 2 ch))))))))

(provide 'widgetry-scene-test)
;;; widgetry-scene-test.el ends here
