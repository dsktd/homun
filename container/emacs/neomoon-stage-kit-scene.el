;;; neomoon-stage-kit-scene.el --- The stage's scene node: widgetry scene gauges -*- lexical-binding: t -*-

;; Node type `scene': "source", a widgetry scene as text, `(scene (gauge ...) ...)'.  In a
;; buffer it is the `widgetry-scene' widgets themselves (shader surfaces in Neomacs), one line
;; a node; as text (the phone, a terminal, the tests) each node's label, blocks and amount.
;; Its nodes' `:bind' topics move in place on `neomoon-stage-publish': the stage never redraws
;; the scene for them.

;;; Code:

(require 'cl-lib)
(require 'neomoon-stage)
(require 'neomoon-stage-bind)
(require 'widgetry-scene)

(add-hook 'neomoon-stage-publish-functions #'widgetry-scene-publish)

(defun neomoon-stage-kit-scene--nodes (node)
  "The widgetry scene nodes of the stage NODE, or nil when its source is not one."
  (let ((source (alist-get 'source node)))
    (and (stringp source) (widgetry-scene-read source))))

(defun neomoon-stage-kit-scene--text (node _env)
  "NODE as text: one line a scene node."
  (let ((nodes (neomoon-stage-kit-scene--nodes node)))
    (if (not nodes)
        "(not a scene)"
      (let ((width (apply #'max (mapcar (lambda (n) (string-width (widgetry-scene-node-label n))) nodes))))
        (mapconcat (lambda (n)
                     (string-trim-right
                      (format "%s %s %s" (string-pad (widgetry-scene-node-label n) width)
                              (widgetry-scene-blocks n) (widgetry-scene-amount n))))
                   nodes "\n")))))

(defun neomoon-stage-kit-scene--insert (node env)
  "Insert NODE's scene widgets at point, the last line without its newline."
  (if-let* ((nodes (neomoon-stage-kit-scene--nodes node)))
      (progn (widgetry-scene-insert nodes)
             (when (eq (char-before) ?\n) (delete-char -1)))
    (insert (neomoon-stage-kit-scene--text node env))))

(defun neomoon-stage-kit-scene-chart (node env)
  "Insert the chart NODE as a scene node where scenes are shader surfaces: spark
and line as a spark of its last 24 values, bar as bars of its last 24 values and
hist as bars of its bins, each from 0 to their largest; non-nil when it did.
A bar chart's labels are not drawn there: its text form keeps them."
  (when-let* ((kind (alist-get 'kind node))
              ((member kind '("spark" "line" "bar" "hist")))
              ((eq (widgetry-scene-backend-for) 'gpu))
              (series (seq-filter #'numberp (neomoon-stage--series node env)))
              (vals (last (if (equal kind "hist")
                              (neomoon-stage--bins series (or (alist-get 'bins node) 8))
                            series)
                          24))
              (bars (if (member kind '("bar" "hist")) 'yes 'no))
              ((or (eq bars 'yes) (cdr vals))))
    (let* ((bars (eq bars 'yes))
           (hi (float (max 1e-9 (apply #'max vals))))
           (label (let ((l (alist-get 'label node))) (if (stringp l) (truncate-string-to-width l 40) "")))
           (scene (widgetry-scene-parse
                   `(scene (,(if bars 'bars 'spark)
                            :label ,label :rows ,(if bars 3 2) :max ,hi
                            :width ,(if bars (max 2 (min 24 (* 2 (length vals)))) 24)
                            :values ,(mapcar (lambda (v) (max 0.0 (float v))) vals))))))
      (widgetry-scene-insert scene)
      t)))

(setf (alist-get "scene" neomoon-stage-parts nil nil #'equal)
      (list :fields '(source) :text #'neomoon-stage-kit-scene--text
            :insert #'neomoon-stage-kit-scene--insert))

(provide 'neomoon-stage-kit-scene)
;;; neomoon-stage-kit-scene.el ends here
