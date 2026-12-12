;;; neomoon-stage-kit-scene-test.el --- ERT for the stage's scene node and scene charts -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -L container/emacs/widgetry -l tests/el/neomoon-stage-kit-scene-test.el -f ert-run-tests-batch-and-exit
(require 'ert)
(require 'neomoon-stage-kit-scene)

(ert-deftest neomoon-stage-kit-scene-node-text ()
  (let ((node '((type . "scene") (source . "(scene (bar :label \"Build\" :value 0.5 :width 4))"))))
    (neomoon-stage-validate node)
    (should (equal "Build ▰▰▱▱  50%" (neomoon-stage-text node))))
  (should (equal "(not a scene)" (neomoon-stage-text '((type . "scene") (source . "(nope)"))))))

(ert-deftest neomoon-stage-kit-scene-spark-chart-is-a-scene-in-neomacs ()
  (let ((node '((type . "chart") (kind . "spark") (data . (2 4 6 4)))))
    (with-temp-buffer
      (let ((widgetry-scene-backend 'gpu) (widgetry-scene--bound (make-hash-table :test #'equal)))
        (cl-letf (((symbol-function 'widgetry-scene--redraw) #'ignore))
          (neomoon-stage-insert node 200)))
      (should (string-match-p "▃▆█▆ +4\n" (buffer-string)))
      (should (widget-at (point-min))))
    (let ((widgetry-scene-backend 'svg))
      (should-not (neomoon-stage-kit-scene-chart node nil)))
    (let ((widgetry-scene-backend 'gpu))
      (should-not (neomoon-stage-kit-scene-chart '((type . "chart") (kind . "pie") (data . (1 2))) nil)))))

(ert-deftest neomoon-stage-kit-scene-bar-and-hist-charts-are-scene-bars ()
  (dolist (case '((((type . "chart") (kind . "bar") (data . (2 4 8))) . "▃▅█")
                  (((type . "chart") (kind . "hist") (bins . 2) (data . (1 1 1 9))) . "█▃")))
    (with-temp-buffer
      (let ((widgetry-scene-backend 'gpu) (widgetry-scene--bound (make-hash-table :test #'equal)))
        (cl-letf (((symbol-function 'widgetry-scene--redraw) #'ignore))
          (neomoon-stage-insert (car case) 200)))
      (should (string-match-p (regexp-quote (cdr case)) (buffer-string)))
      (should (eq (widgetry-scene-node-kind (widget-get (widget-at (point-min)) :node)) 'bars)))))
