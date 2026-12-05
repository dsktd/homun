;;; neomoon-stage.el --- Stage scenes: model, validator, text and SVG renderers -*- lexical-binding: t -*-

;; A scene is data: a tree of nodes as parsed JSON (alists, lists), each an alist with a `type'
;; of `neomoon-stage-types' and an optional string `id'.  `neomoon-stage-validate' refuses a bad
;; tree by signalling `neomoon-stage-invalid' with the path of the first bad field, so a caller
;; can answer {error, field}.  Values are a literal, {"bind": "topic.path"} (read from
;; `neomoon-stage-bindings') or {"expr": EXPR} (neomoon-expr, over the variables of ENV).
;;
;; Every node type has a text render (`neomoon-stage-text', the one tests compare and the
;; terminal and narrow phone use) and an SVG render (`neomoon-stage-svg').  `neomoon-stage-insert'
;; puts a scene in a buffer as blocks: text nodes as buffer text, every other maximal subtree
;; as one SVG image.
;;
;; A stepper may give each step its own state (`states': done now next failed you) and a note
;; (`notes'); with `layout' "line" it is one line of text, its steps joined by arrows.  A text
;; node may name a `face' (title dim ok warn err accent).  In a buffer, widget nodes are live
;; widgetry controls; a press calls the function `neomoon-stage-actions' holds for the node's id.
;;
;; Presets build the scenes Neomoon itself shows: `neomoon-stage-steps' (a titled list of
;; steps, the Manager's plan) and `neomoon-stage-build' (an image build with its buttons).

(require 'homun-obsolete)
(require 'neomoon-apps)
(require 'cl-lib)
(require 'subr-x)
(require 'svg)
(require 'dom)
(require 'json)
(require 'neomoon-expr)
(require 'neomoon-clock)
(declare-function widgetry-meter-string "widgetry-meter")
(declare-function neomoon-stage-kit-scene-chart "neomoon-stage-kit-scene")
(declare-function neomoon-stage-hover "neomoon-stage-point")
(declare-function neomoon-stage-patch "neomoon-stage-store")
(declare-function neomoon-stage-scene-owner "neomoon-stage-store")
(declare-function widgetry-scene-backend-for "widgetry-scene")
(declare-function widgetry-scene-chip-string "widgetry-scene")
(declare-function widgetry-scene-cards-grid "widgetry-scene")
(declare-function widgetry-scene--linear "widgetry-scene")
(declare-function neomacs-surface-create "neomacs-surface")
(declare-function neomacs-surface-destroy "neomacs-surface")
(defvar neomoon-ask-text-function)
(defvar widgetry-scene--wgsl-common)
(defvar widgetry-scene--wgsl-series)

(define-error 'neomoon-stage-invalid "Invalid scene")

(defconst neomoon-stage-types
  '(("col" children) ("row" children) ("text" text) ("md" text) ("table" rows)
    ("stepper" steps) ("meter" value) ("widget" kind) ("layer" children) ("graph" nodes)
    ("timeline" events) ("chart" data) ("shape" kind) ("diffview" diff))
  "Each node type with its required fields.  The libraries of
`neomoon-stage-part-libraries' add more (`neomoon-stage-parts').")

(defconst neomoon-stage-text-types '("text" "md" "table" "widget" "meter" "diffview")
  "The node types drawn as buffer text, never as SVG.")

(defvar neomoon-stage-parts nil
  "Node types added by a library (neomoon-stage-kit): alist of TYPE to a plist with
:fields (required), :text (NODE ENV -> string) and :insert (NODE ENV, inserts at
point). They are text nodes.")

(defconst neomoon-stage-part-libraries
  '(neomoon-stage-kit neomoon-stage-kit-scene)
  "The libraries that add node types to `neomoon-stage-parts'; apps add more at the
point `stage-part-libraries'.  Every place that needs the full set of types (the
validator, Neomoon, the phone) loads them through `neomoon-stage-load-parts'.")

(defun neomoon-stage-load-parts ()
  "Load every library of `neomoon-stage-part-libraries' and of the apps."
  (dolist (lib (append neomoon-stage-part-libraries (neomoon-apps-data 'stage-part-libraries)))
    (require lib)))

(defun neomoon-stage--part (type) (cdr (assoc type neomoon-stage-parts)))

(defconst neomoon-stage-widget-kinds '("meter" "slider" "toggle" "button" "selector" "chips" "check")
  "The widgetry controls a widget node may embed.")

(defvar neomoon-stage-bindings (make-hash-table :test #'equal)
  "Topic path to its latest value, for {\"bind\": ...} values.")

(defvar neomoon-stage-meter-width 20 "Cells of a meter's bar in the text render.")

(defvar neomoon-stage-actions (make-hash-table :test #'equal)
  "Node id to the function a press of that widget node calls, for Neomoon's own
scenes.")

(defconst neomoon-stage-step-marks
  '(("done" "✓" neomoon-stage-done) ("now" "▸" neomoon-stage-now) ("next" "·" neomoon-stage-next)
    ("failed" "✗" neomoon-stage-failed) ("you" "🔺" neomoon-stage-you))
  "Each step state with its mark and face.")

(defface neomoon-stage-done '((t :inherit shadow)) "A done step." :group 'neomoon-layout)
(defface neomoon-stage-now '((t :inherit (bold highlight))) "The step in progress." :group 'neomoon-layout)
(defface neomoon-stage-next '((t :inherit default)) "A step still to do." :group 'neomoon-layout)
(defface neomoon-stage-failed '((t :inherit error)) "A failed step." :group 'neomoon-layout)
(defface neomoon-stage-you '((t :inherit (bold warning))) "A step waiting for the user." :group 'neomoon-layout)
(defface neomoon-stage-title '((t :inherit bold :height 1.1)) "A text node with face title." :group 'neomoon-layout)

(defconst neomoon-stage-faces
  '(("title" . neomoon-stage-title) ("dim" . shadow) ("ok" . success) ("warn" . warning)
    ("err" . error) ("accent" . font-lock-keyword-face) ("now" . neomoon-stage-now))
  "The faces a text node may name.")

;;; Validation

(defconst neomoon-stage-chart-kinds '("line" "bar" "spark" "hist") "The kinds of a chart node.")
(defconst neomoon-stage-shape-kinds '("circle" "rect" "line" "polygon" "path" "text" "arrow")
  "The kinds of a shape node.")

(defun neomoon-stage--invalid (field fmt &rest args)
  (signal 'neomoon-stage-invalid (list field (apply #'format fmt args))))

(defun neomoon-stage--check-value (v field)
  (when (consp v)
    (cond ((and (consp (car v)) (eq (caar v) 'bind))
           (unless (stringp (cdar v)) (neomoon-stage--invalid field "bind is not a string")))
          ((and (consp (car v)) (eq (caar v) 'expr))
           (when-let* ((why (neomoon-expr-check (cdar v)))) (neomoon-stage--invalid field "expr: %s" why))))))

(defun neomoon-stage--check-vals (v field)
  "Refuse V unless it is a list of values, or one bind or expr that gives a list."
  (cond ((null v))
        ((and (consp v) (consp (car v)) (memq (caar v) '(bind expr)))
         (neomoon-stage--check-value v field))
        ((and (listp v) (not (consp (car v))))
         (cl-loop for x in v for i from 0 do (neomoon-stage--check-value x (format "%s/%d" field i))))
        ((and (listp v) (cl-every (lambda (x) (or (atom x) (memq (car-safe (car-safe x)) '(bind expr)))) v))
         (cl-loop for x in v for i from 0 do (neomoon-stage--check-value x (format "%s/%d" field i))))
        (t (neomoon-stage--invalid field "not a list of values"))))

(defun neomoon-stage--check-graph (node path)
  "Refuse the graph NODE at PATH unless its nodes have ids and its edges join them."
  (let ((ids (mapcar (lambda (n) (and (consp n) (alist-get 'id n))) (alist-get 'nodes node))))
    (unless (and ids (cl-every #'stringp ids))
      (neomoon-stage--invalid (concat path "/nodes") "a list of nodes with an id each"))
    (unless (member (or (alist-get 'layout node) "layered") '("layered"))
      (neomoon-stage--invalid (concat path "/layout") "layered"))
    (cl-loop for e in (alist-get 'edges node) for i from 0
             do (unless (and (consp e) (= (length e) 2) (member (car e) ids) (member (cadr e) ids))
                  (neomoon-stage--invalid (format "%s/edges/%d" path i) "not a pair of node ids")))))

(defun neomoon-stage-validate (node)
  "Return NODE when it is a valid scene tree, else signal
`neomoon-stage-invalid' (FIELD MESSAGE)."
  (neomoon-stage-load-parts)
  (let ((ids (make-hash-table :test #'equal)))
    (cl-labels
        ((walk (node path)
           (unless (and (consp node) (consp (car node)))
             (neomoon-stage--invalid path "not an object"))
           (let* ((type (alist-get 'type node)) (spec (or (assoc type neomoon-stage-types)
                                                                  (when-let* ((p (neomoon-stage--part type)))
                                                                    (cons type (plist-get p :fields))))))
             (unless spec (neomoon-stage--invalid (concat path "/type") "unknown type %S" type))
             (when-let* ((id (alist-get 'id node)))
               (unless (stringp id) (neomoon-stage--invalid (concat path "/id") "not a string"))
               (when (gethash id ids) (neomoon-stage--invalid (concat path "/id") "duplicate id %s" id))
               (puthash id t ids))
             (dolist (field (cdr spec))
               (unless (assq field node)
                 (neomoon-stage--invalid (format "%s/%s" path field) "missing")))
             (dolist (field '(value label current text))
               (neomoon-stage--check-value (alist-get field node) (format "%s/%s" path field)))
             (dolist (var (alist-get 'vars node))
               (neomoon-stage--check-value (cdr var) (format "%s/vars/%s" path (car var))))
             (pcase type
               ((or "col" "row")
                (unless (listp (alist-get 'children node))
                  (neomoon-stage--invalid (concat path "/children") "not a list"))
                (cl-loop for c in (alist-get 'children node) for i from 0
                         do (walk c (format "%s/children/%d" path i))))
               ("stepper"
                (unless (and (consp (alist-get 'steps node)) (cl-every #'stringp (alist-get 'steps node)))
                  (neomoon-stage--invalid (concat path "/steps") "not a list of strings"))
                (when-let* ((states (alist-get 'states node)))
                  (unless (and (= (length states) (length (alist-get 'steps node)))
                               (cl-every (lambda (x) (assoc x neomoon-stage-step-marks)) states))
                    (neomoon-stage--invalid (concat path "/states") "one of done now next failed you per step"))))
               ((or "text" "md")
                (when-let* ((face (alist-get 'face node)))
                  (unless (assoc face neomoon-stage-faces)
                    (neomoon-stage--invalid (concat path "/face") "unknown face %S" face))))
               ("diffview"
                (unless (stringp (alist-get 'diff node))
                  (neomoon-stage--invalid (concat path "/diff") "not a string")))
               ("table"
                (unless (cl-every #'listp (alist-get 'rows node))
                  (neomoon-stage--invalid (concat path "/rows") "not a list of rows")))
               ("layer"
                (unless (listp (alist-get 'children node))
                  (neomoon-stage--invalid (concat path "/children") "not a list"))
                (cl-loop for c in (alist-get 'children node) for i from 0
                         do (walk c (format "%s/children/%d" path i))))
               ("graph" (neomoon-stage--check-graph node path))
               ("timeline"
                (unless (cl-every (lambda (e) (and (consp e) (assq 'at e) (assq 'label e)))
                                  (alist-get 'events node))
                  (neomoon-stage--invalid (concat path "/events") "each event needs at and label")))
               ("chart"
                (unless (member (alist-get 'kind node) neomoon-stage-chart-kinds)
                  (neomoon-stage--invalid (concat path "/kind") "one of line bar spark hist"))
                (neomoon-stage--check-vals (alist-get 'data node) (concat path "/data")))
               ("shape"
                (unless (member (alist-get 'kind node) neomoon-stage-shape-kinds)
                  (neomoon-stage--invalid (concat path "/kind") "unknown shape %S" (alist-get 'kind node)))
                (dolist (f '(x y r w h x2 y2 size opacity))
                  (neomoon-stage--check-value (alist-get f node) (format "%s/%s" path f))))
               ("widget"
                (unless (member (alist-get 'kind node) neomoon-stage-widget-kinds)
                  (neomoon-stage--invalid (concat path "/kind") "unknown widget %S" (alist-get 'kind node)))))
             node)))
      (walk node ""))))

;;; Values

(defun neomoon-stage-binding (topic)
  "The value published under TOPIC; when none is, the field of the object published
under its longest dotted prefix (`a.b.c' reads field c of b of a), else nil."
  (let ((v (gethash topic neomoon-stage-bindings :none)))
    (if (not (eq v :none)) v
      (let* ((parts (split-string topic "\\.")) (i (length parts)) found)
        (while (and (> (setq i (1- i)) 0) (not found))
          (let ((root (gethash (string-join (seq-take parts i) ".") neomoon-stage-bindings :none)))
            (unless (eq root :none)
              (setq found t v root)
              (dolist (key (nthcdr i parts))
                (setq v (cond ((vectorp v) (and (string-match-p "\\`[0-9]+\\'" key)
                                                (< (string-to-number key) (length v))
                                                (aref v (string-to-number key))))
                              ((and (consp v) (consp (car v))) (cdr (assoc-string key v)))
                              ((and (consp v) (string-match-p "\\`[0-9]+\\'" key)) (nth (string-to-number key) v))))))))
        (and found v)))))

(defun neomoon-stage-value (v &optional env)
  "The value of V: a literal, a binding (nil while unpublished) or an expression
over ENV."
  (pcase v
    (`((bind . ,topic)) (neomoon-stage-binding topic))
    (`((expr . ,x)) (neomoon-expr-eval x env))
    (_ v)))

(defun neomoon-stage--str (v)
  (cond ((null v) "…") ((eq v t) "on") ((eq v :false) "off") ((stringp v) v) ((floatp v) (format "%g" v)) (t (format "%s" v))))

(defun neomoon-stage--fraction (node env)
  (let ((v (neomoon-stage-value (alist-get 'value node) env))
        (lo (or (alist-get 'min node) 0)) (hi (or (alist-get 'max node) 1)))
    (and (numberp v) (max 0.0 (min 1.0 (if (= hi lo) 0.0 (/ (- v lo) (float (- hi lo)))))))))

(defun neomoon-stage--states (node env)
  "The state of each step of the stepper NODE: its `states', else from `current'."
  (or (alist-get 'states node)
      (let ((cur (neomoon-stage--current node env)))
        (cl-loop for _ in (alist-get 'steps node) for i from 0
                 collect (cond ((< i cur) "done") ((= i cur) "now") (t "next"))))))

(defun neomoon-stage--stepper-text (node env)
  "The stepper NODE as text, each step with the mark and face of its state."
  (let* ((line (equal (alist-get 'layout node) "line"))
         (notes (alist-get 'notes node))
         (parts (cl-loop for s in (alist-get 'steps node)
                         for state in (neomoon-stage--states node env) for i from 0
                         collect (pcase-let ((`(,_ ,mark ,face) (or (assoc state neomoon-stage-step-marks)
                                                                    (assoc "next" neomoon-stage-step-marks))))
                                   (concat (propertize (concat mark " " s) 'face face)
                                           (when-let* ((n (and (not line) (nth i notes)))
                                                       ((stringp n)) ((not (string-empty-p n))))
                                             (propertize (concat "\n    " n) 'face 'shadow)))))))
    (string-join parts (if line (propertize "  →  " 'face 'shadow) "\n"))))

(defun neomoon-stage--current (node env)
  "The index of NODE's current step: the value of `current', a number or a step
name."
  (let ((c (neomoon-stage-value (alist-get 'current node) env)))
    (if (stringp c) (or (cl-position c (alist-get 'steps node) :test #'equal) 0) (or c 0))))

;;; Environment

(defvar neomoon-stage--t0 (float-time) "When the Stage started: `t' of an expression counts from it.")

(defun neomoon-stage-env (&optional extra w h)
  "The expression environment: EXTRA, then t dt i n w h unless EXTRA gives them."
  (let ((env (copy-sequence extra)))
    (dolist (d `(("t" . ,(- (funcall neomoon-clock-time-function) neomoon-stage--t0))
                 ("dt" . 0.0) ("i" . 0) ("n" . 1) ("w" . ,(or w 0)) ("h" . ,(or h 0))))
      (unless (assoc (car d) env) (setq env (append env (list d)))))
    env))

(defun neomoon-stage--scope (node env)
  "ENV extended with the variables the node NODE declares in `vars'."
  (if-let* ((vars (alist-get 'vars node)))
      (append (mapcar (lambda (v) (cons (symbol-name (car v)) (neomoon-stage-value (cdr v) env))) vars) env)
    env))

(defun neomoon-stage--num (node key env &optional default)
  "The number of field KEY of NODE (a literal, bind or expr), else DEFAULT."
  (let ((v (neomoon-stage-value (alist-get key node) (neomoon-stage-env env))))
    (if (numberp v) v (or default 0))))

(defun neomoon-stage--series (node env)
  "The data of the chart NODE as a list of numbers."
  (let* ((d (alist-get 'data node))
         (d (if (and (consp d) (consp (car d)) (memq (caar d) '(bind expr)))
                (neomoon-stage-value d (neomoon-stage-env env))
              d)))
    (cl-loop for x in (append d nil)
             for v = (neomoon-stage-value x (neomoon-stage-env env))
             when (numberp v) collect v)))

;;; Graph, timeline, chart, shape: text

(defun neomoon-stage--layers (node)
  "An alist (ID . LAYER) of the graph NODE: the longest path from a source, edges
that close a cycle ignored."
  (let ((edges (alist-get 'edges node)) (layer (make-hash-table :test #'equal)) (n (length (alist-get 'nodes node))))
    (dolist (nd (alist-get 'nodes node)) (puthash (alist-get 'id nd) 0 layer))
    (dotimes (_ n)
      (dolist (e edges)
        (when (< (gethash (cadr e) layer) (min (1- n) (1+ (gethash (car e) layer))))
          (puthash (cadr e) (min (1- n) (1+ (gethash (car e) layer))) layer))))
    (mapcar (lambda (nd) (cons (alist-get 'id nd) (gethash (alist-get 'id nd) layer))) (alist-get 'nodes node))))

(defun neomoon-stage--graph-text (node env)
  (let ((layers (neomoon-stage--layers node)) (edges (alist-get 'edges node)))
    (string-join
     (mapcar (lambda (nd)
               (let* ((id (alist-get 'id nd))
                      (mark (cadr (or (assoc (pcase (alist-get 'state nd) ("active" "now") ("pending" "next") (x x))
                                             neomoon-stage-step-marks)
                                      '(nil "○"))))
                      (to (cl-loop for e in edges when (equal (car e) id) collect (cadr e))))
                 (concat (make-string (* 2 (alist-get id layers nil nil #'equal)) ?\s) mark " "
                         (neomoon-stage--str (neomoon-stage-value (or (alist-get 'label nd) id) env))
                         (if to (concat " → " (string-join to ", ")) ""))))
             (alist-get 'nodes node))
     "\n")))

(defun neomoon-stage--timeline-text (node env)
  (let* ((evs (mapcar (lambda (e) (cons (let ((a (neomoon-stage-value (alist-get 'at e) env))) (if (numberp a) a 0))
                                        (neomoon-stage--str (neomoon-stage-value (alist-get 'label e) env))))
                      (alist-get 'events node)))
         (evs (sort evs (lambda (a b) (< (car a) (car b))))))
    (string-join (mapcar (lambda (e) (format "%s ● %s" (neomoon-stage--str (car e)) (cdr e))) evs) "\n")))

(defconst neomoon-stage--blocks "▁▂▃▄▅▆▇█")

(defun neomoon-stage--spark (vals lo hi)
  (mapconcat (lambda (v)
               (string (aref neomoon-stage--blocks
                             (if (= hi lo) 0 (min 7 (floor (* 8 (/ (- v lo) (float (- hi lo))))))))))
             vals ""))

(defun neomoon-stage--bins (vals n)
  (let* ((lo (apply #'min vals)) (hi (apply #'max vals)) (bins (make-list n 0)))
    (dolist (v vals)
      (cl-incf (nth (if (= hi lo) 0 (min (1- n) (floor (* n (/ (- v lo) (float (- hi lo))))))) bins)))
    bins))

(defun neomoon-stage--chart-text (node env)
  (let* ((vals (neomoon-stage--series node env)) (kind (alist-get 'kind node)))
    (if (null vals) "…"
      (let ((lo (apply #'min vals)) (hi (apply #'max vals)))
        (pcase kind
          ("bar" (let ((labels (alist-get 'labels node)))
                   (string-join
                    (cl-loop for v in vals for i from 0
                             collect (format "%s %s %s" (or (nth i labels) i)
                                             (make-string (max 0 (round (* 20 (/ v (float (max hi 1e-9)))))) ?█)
                                             (neomoon-stage--str v)))
                    "\n")))
          ("hist" (let ((b (neomoon-stage--bins vals (or (alist-get 'bins node) 8))))
                    (format "%s %s…%s" (neomoon-stage--spark b 0 (apply #'max b)) (neomoon-stage--str lo) (neomoon-stage--str hi))))
          ("line" (format "%s %s…%s" (neomoon-stage--spark vals lo hi) (neomoon-stage--str lo) (neomoon-stage--str hi)))
          (_ (neomoon-stage--spark vals lo hi)))))))

(defun neomoon-stage--shape-text (node env)
  (let ((kind (alist-get 'kind node)))
    (if (equal kind "text") (neomoon-stage--str (neomoon-stage-value (alist-get 'text node) env))
      (format "(%s)" kind))))


(defun neomoon-stage--pad (s w) (concat s (make-string (max 0 (- w (string-width s))) ?\s)))

(defun neomoon-stage--beside (blocks)
  "Join the multi-line strings BLOCKS side by side, two spaces apart."
  (let* ((cols (mapcar (lambda (b) (split-string b "\n")) blocks))
         (widths (mapcar (lambda (ls) (apply #'max 0 (mapcar #'string-width ls))) cols))
         (height (apply #'max 0 (mapcar #'length cols))))
    (string-join
     (cl-loop for i below height
              collect (string-trim-right
                       (string-join (cl-mapcar (lambda (ls w) (neomoon-stage--pad (or (nth i ls) "") w))
                                               cols widths)
                                    "  ")))
     "\n")))

(defun neomoon-stage--table-text (node env)
  (let* ((rows (mapcar (lambda (r) (mapcar (lambda (c) (neomoon-stage--str (neomoon-stage-value c env))) r))
                       (append (when-let* ((h (alist-get 'header node))) (list h)) (alist-get 'rows node))))
         (n (apply #'max 0 (mapcar #'length rows)))
         (widths (cl-loop for i below n
                          collect (apply #'max 0 (mapcar (lambda (r) (string-width (or (nth i r) ""))) rows))))
         (lines (mapcar (lambda (r)
                          (string-trim-right
                           (string-join (cl-loop for w in widths for i from 0
                                                 collect (neomoon-stage--pad (or (nth i r) "") w))
                                        " │ ")))
                        rows)))
    (when (alist-get 'header node)
      (setcdr lines (cons (string-join (mapcar (lambda (w) (make-string w ?─)) widths) "─┼─")
                          (cdr lines))))
    (string-join lines "\n")))

(defvar neomoon-stage-stale nil "Topics whose binding went silent; nodes bound to one are hatched.")

(defface neomoon-stage-stale '((t :inherit error :strike-through t :underline (:style wave)))
  "A node whose bound topic went silent." :group 'neomoon-layout)

(defun neomoon-stage--stale-node-p (node)
  "Non-nil when a field of NODE is bound to a topic in `neomoon-stage-stale'."
  (and neomoon-stage-stale
       (cl-some (lambda (f) (pcase (cdr f) (`((bind . ,topic)) (member topic neomoon-stage-stale))))
                node)))

(defun neomoon-stage-text (node &optional env)
  "The text render of NODE, with ENV for its expressions; a node bound to a silent
topic is hatched."
  (let ((text (neomoon-stage--text node env)))
    (if (and (stringp text) (neomoon-stage--stale-node-p node))
        (propertize (substring-no-properties text) 'face 'neomoon-stage-stale)
      text)))

(defun neomoon-stage--diff-text (diff)
  "DIFF with its added, removed and hunk lines in diff faces."
  (mapconcat (lambda (line)
               (let ((face (cond ((string-prefix-p "+" line) 'diff-added)
                                 ((string-prefix-p "-" line) 'diff-removed)
                                 ((string-prefix-p "@@" line) 'diff-hunk-header))))
                 (if face (propertize line 'face face) line)))
             (split-string diff "\n") "\n"))

(defun neomoon-stage--text (node &optional env)
  (pcase (alist-get 'type node)
    ("col" (string-join (mapcar (lambda (c) (neomoon-stage-text c env)) (alist-get 'children node)) "\n"))
    ("row" (neomoon-stage--beside (mapcar (lambda (c) (neomoon-stage-text c env)) (alist-get 'children node))))
    ((or "text" "md")
     (let ((text (neomoon-stage--str (neomoon-stage-value (alist-get 'text node) env)))
           (face (cdr (assoc (alist-get 'face node) neomoon-stage-faces))))
       (if face (propertize text 'face face) text)))
    ("table" (neomoon-stage--table-text node env))
    ("diffview" (neomoon-stage--diff-text (alist-get 'diff node)))
    ("stepper" (neomoon-stage--stepper-text node env))
    ("meter"
     (let ((f (neomoon-stage--fraction node env)) (label (alist-get 'label node)))
       (concat (if label (concat (neomoon-stage--str (neomoon-stage-value label env)) " ") "")
               (progn (require 'widgetry-meter) (widgetry-meter-string (or f 0.0) neomoon-stage-meter-width 'widgetry-meter-fill-ok))
               (if f (format " %d%%" (round (* 100 f))) " …"))))
    ("layer" (string-join (mapcar (lambda (c) (neomoon-stage-text c env)) (alist-get 'children node)) "\n"))
    ("graph" (neomoon-stage--graph-text node env))
    ("timeline" (neomoon-stage--timeline-text node env))
    ("chart" (neomoon-stage--chart-text node env))
    ("shape" (neomoon-stage--shape-text node env))
    ((and type (guard (neomoon-stage--part type)))
     (funcall (plist-get (neomoon-stage--part type) :text) node env))
    ("widget"
     (format "[%s: %s]" (neomoon-stage--str (neomoon-stage-value (alist-get 'label node) env))
             (neomoon-stage--str (neomoon-stage-value (alist-get 'value node) env))))))

;;; SVG render

(defconst neomoon-stage-line-px 20 "Pixel height of one text line in an SVG render.")

(defun neomoon-stage--colour (face attr fallback)
  (let ((c (face-attribute face attr nil t))) (if (stringp c) c fallback)))

(defun neomoon-stage-palette ()
  "The theme palette: fg bg accent ok warn err, from the active faces.
The hex values are fallbacks for a face the theme leaves unset (a bare -Q
frame)."
  `((fg . ,(neomoon-stage--colour 'default :foreground "#d0d0d0"))
    (bg . ,(neomoon-stage--colour 'default :background "#101418"))
    (accent . ,(neomoon-stage--colour 'font-lock-keyword-face :foreground "#7aa2f7"))
    (ok . ,(neomoon-stage--colour 'success :foreground "#9ece6a"))
    (warn . ,(neomoon-stage--colour 'warning :foreground "#e0af68"))
    (err . ,(neomoon-stage--colour 'error :foreground "#f7768e"))))

(defun neomoon-stage--draw (svg node x y w env pal)
  "Draw NODE on SVG at X Y, W pixels wide; return its height in pixels."
  (let ((lh neomoon-stage-line-px) (fg (alist-get 'fg pal)))
    (pcase (alist-get 'type node)
      ("col" (let ((h 0))
               (dolist (c (alist-get 'children node) h)
                 (cl-incf h (neomoon-stage--draw svg c x (+ y h) w env pal)))))
      ("row" (let* ((cs (alist-get 'children node)) (cw (/ w (max 1 (length cs)))))
               (cl-loop for c in cs for i from 0
                        maximize (neomoon-stage--draw svg c (+ x (* i cw)) y cw env pal))))
      ("stepper"
       (let ((states (neomoon-stage--states node env)) (steps (alist-get 'steps node)))
         (cl-loop for s in steps for state in states for i from 0
                  for cy = (+ y (* i lh) (/ lh 2))
                  do (svg-circle svg (+ x (/ lh 2)) cy (/ lh 4)
                                 :fill (pcase state
                                         ("done" (alist-get 'ok pal)) ("now" (alist-get 'accent pal))
                                         ("failed" (alist-get 'err pal)) ("you" (alist-get 'warn pal))
                                         (_ "none"))
                                 :stroke fg)
                  (svg-text svg s :x (+ x lh) :y (+ cy (/ lh 4)) :fill fg :font-size (* lh 0.7)))
         (* lh (length steps))))
      ("meter"
       (let ((f (or (neomoon-stage--fraction node env) 0)) (label (alist-get 'label node)) (bx x))
         (when label
           (svg-text svg (neomoon-stage--str (neomoon-stage-value label env))
                     :x x :y (+ y (* lh 0.75)) :fill fg :font-size (* lh 0.7))
           (setq bx (+ x (/ w 3))))
         (svg-rectangle svg bx (+ y 4) (- (+ x w) bx) (- lh 8) :fill "none" :stroke fg)
         (svg-rectangle svg bx (+ y 4) (* f (- (+ x w) bx)) (- lh 8) :fill (alist-get 'accent pal))
         lh))
      ("layer" (let* ((cs (alist-get 'children node)) (n (length cs)) (env (neomoon-stage--scope node env)))
                 (cl-loop for c in cs for i from 0
                          maximize (neomoon-stage--draw svg c x y w
                                                      (append `(("i" . ,i) ("n" . ,n)) env) pal))))
      ("shape" (neomoon-stage--draw-shape svg node x y w env pal))
      ("graph" (neomoon-stage--draw-graph svg node x y w env pal))
      ("timeline" (neomoon-stage--draw-timeline svg node x y w env pal))
      ("chart" (neomoon-stage--draw-chart svg node x y w env pal))
      (_ (let ((lines (split-string (neomoon-stage-text node env) "\n")))
           (cl-loop for l in lines for i from 0
                    do (svg-text svg l :x x :y (+ y (* (1+ i) lh) -5) :fill fg :font-size (* lh 0.7)))
           (* lh (length lines)))))))

(defun neomoon-stage--paint (name pal &optional default)
  "The colour of NAME: a palette name (fg bg accent a b c ok warn err), else NAME
itself."
  (cond ((null name) default)
        ((assq (intern name) pal) (alist-get (intern name) pal))
        ((member name '("a" "b" "c")) (alist-get 'accent pal))
        (t name)))

(defun neomoon-stage--draw-shape (svg node x y _w env pal)
  "Draw the shape NODE at X Y of the svg; return its lowest pixel below Y."
  (let* ((env (neomoon-stage-env (neomoon-stage--scope node env)))
         (num (lambda (k &optional d) (neomoon-stage--num node k env d)))
         (px (+ x (funcall num 'x))) (py (+ y (funcall num 'y)))
         (fill (neomoon-stage--paint (alist-get 'fill node) pal))
         (stroke (neomoon-stage--paint (alist-get 'stroke node) pal))
         (opacity (funcall num 'opacity 1))
         (opts (append (list :fill (or fill "none") :opacity opacity)
                       (when stroke (list :stroke stroke)))))
    (pcase (alist-get 'kind node)
      ("circle" (let ((r (funcall num 'r 5)))
                  (apply #'svg-circle svg px py r opts) (+ (funcall num 'y) r)))
      ("rect" (let ((h (funcall num 'h 10)))
                (apply #'svg-rectangle svg px py (funcall num 'w 10) h opts) (+ (funcall num 'y) h)))
      ((or "line" "arrow")
       (let* ((x2 (+ x (funcall num 'x2))) (y2 (+ y (funcall num 'y2)))
              (ang (atan (- y2 py) (- x2 px))))
         (svg-line svg px py x2 y2 :stroke (or stroke fill (alist-get 'fg pal)) :opacity opacity)
         (when (equal (alist-get 'kind node) "arrow")
           (svg-polygon svg (list (cons x2 y2)
                                  (cons (- x2 (* 8 (cos (- ang 0.4)))) (- y2 (* 8 (sin (- ang 0.4)))))
                                  (cons (- x2 (* 8 (cos (+ ang 0.4)))) (- y2 (* 8 (sin (+ ang 0.4))))))
                        :fill (or stroke fill (alist-get 'fg pal))))
         (max (funcall num 'y) (funcall num 'y2))))
      ("polygon"
       (let ((pts (mapcar (lambda (p) (cons (+ x (neomoon-stage-value (car p) env)) (+ y (neomoon-stage-value (cadr p) env))))
                          (alist-get 'points node))))
         (when (>= (length pts) 3) (apply #'svg-polygon svg pts opts))
         (apply #'max 0 (mapcar (lambda (p) (- (cdr p) y)) pts))))
      ("path" (apply #'svg-node svg 'path :d (alist-get 'd node) opts)
       (funcall num 'h 0))
      ("text" (let ((size (funcall num 'size 14)))
                (svg-text svg (neomoon-stage--str (neomoon-stage-value (alist-get 'text node) env))
                          :x px :y (+ py size) :fill (or fill (alist-get 'fg pal)) :font-size size)
                (+ (funcall num 'y) (* 1.3 size)))))))

(defun neomoon-stage--draw-graph (svg node x y w env pal)
  "Draw the graph NODE in layers left to right; return its height."
  (let* ((layers (neomoon-stage--layers node)) (nl (1+ (apply #'max 0 (mapcar #'cdr layers))))
         (bw (min 120 (/ (float w) (max 1 nl) 1.4))) (gap (if (> nl 1) (/ (- w bw) (1- nl)) 0))
         (rh 36) (seen (make-hash-table)) (pos (make-hash-table :test #'equal)) (rows 0)
         (fg (alist-get 'fg pal)))
    (dolist (nd (alist-get 'nodes node))
      (let* ((l (alist-get (alist-get 'id nd) layers nil nil #'equal)) (r (gethash l seen 0)))
        (puthash l (1+ r) seen) (setq rows (max rows (1+ r)))
        (puthash (alist-get 'id nd) (cons (+ x (* l gap)) (+ y (* r rh))) pos)))
    (dolist (e (alist-get 'edges node))
      (let ((a (gethash (car e) pos)) (b (gethash (cadr e) pos)))
        (svg-line svg (+ (car a) bw) (+ (cdr a) 12) (car b) (+ (cdr b) 12) :stroke fg)))
    (dolist (nd (alist-get 'nodes node))
      (let ((p (gethash (alist-get 'id nd) pos)))
        (svg-rectangle svg (car p) (cdr p) bw 24 :rx 4 :stroke fg
                       :fill (pcase (alist-get 'state nd)
                               ("active" (alist-get 'accent pal)) ("done" (alist-get 'ok pal))
                               ("failed" (alist-get 'err pal)) (_ "none")))
        (svg-text svg (neomoon-stage--str (neomoon-stage-value (or (alist-get 'label nd) (alist-get 'id nd)) env))
                  :x (+ (car p) 6) :y (+ (cdr p) 16) :fill fg :font-size 12)))
    (* rh (max 1 rows))))

(defun neomoon-stage--draw-timeline (svg node x y w env pal)
  "Draw the timeline NODE as an axis with a dot and label per event; return its
height."
  (let* ((evs (mapcar (lambda (e) (cons (let ((a (neomoon-stage-value (alist-get 'at e) env))) (if (numberp a) a 0))
                                        (neomoon-stage--str (neomoon-stage-value (alist-get 'label e) env))))
                      (alist-get 'events node)))
         (lo (apply #'min 0 (mapcar #'car evs))) (hi (apply #'max 1 (mapcar #'car evs)))
         (fg (alist-get 'fg pal)))
    (svg-line svg x (+ y 20) (+ x w) (+ y 20) :stroke fg)
    (cl-loop for e in (sort evs (lambda (a b) (< (car a) (car b)))) for i from 0
             for ex = (+ x 4 (* (- w 8) (/ (- (car e) lo) (float (max 1e-9 (- hi lo))))))
             do (svg-circle svg ex (+ y 20) 4 :fill (alist-get 'accent pal))
             (svg-text svg (cdr e) :x ex :y (+ y (if (cl-oddp i) 44 12)) :fill fg :font-size 11
                       :text-anchor (if (> (- ex x) (/ w 2)) "end" "start")))
    52))

(defun neomoon-stage--draw-chart (svg node x y w env pal)
  "Draw the chart NODE; return its height."
  (let* ((vals (neomoon-stage--series node env)) (h (neomoon-stage--num node 'height env 80))
         (kind (alist-get 'kind node)) (col (alist-get 'accent pal)))
    (when vals
      (let* ((vals (if (equal kind "hist") (neomoon-stage--bins vals (or (alist-get 'bins node) 8)) vals))
             (lo (if (member kind '("bar" "hist")) 0 (apply #'min vals))) (hi (apply #'max vals))
             (n (length vals)) (sy (lambda (v) (- (+ y h) (* h (/ (- v lo) (float (max 1e-9 (- hi lo))))))))
             (sx (lambda (i) (+ x (* w (/ (+ i 0.5) n))))))
        (if (member kind '("bar" "hist"))
            (cl-loop for v in vals for i from 0
                     do (svg-rectangle svg (- (funcall sx i) (/ w n 2.5)) (funcall sy v) (/ w n 1.25)
                                       (- (+ y h) (funcall sy v)) :fill col)
                     (when-let* ((l (and (equal kind "bar") (nth i (alist-get 'labels node)))))
                       (svg-text svg (neomoon-stage--str l) :x (funcall sx i) :y (+ y h 12)
                                 :text-anchor "middle" :fill (alist-get 'fg pal) :font-size 10)))
          (svg-polyline svg (cl-loop for v in vals for i from 0 collect (cons (funcall sx i) (funcall sy v)))
                        :stroke col :fill "none"))))
    (if (and vals (equal kind "bar") (alist-get 'labels node)) (+ h 16) h)))

(defun neomoon-stage-svg (node width &optional env)
  "The SVG render of NODE, WIDTH pixels wide."
  (let* ((pal (neomoon-stage-palette)) (env (neomoon-stage-env env width))
         (probe (svg-create width 1))
         (h (max 1 (neomoon-stage--draw probe node 0 0 width env pal)))
         (svg (svg-create width h)))
    (neomoon-stage--draw svg node 0 0 width env pal)
    svg))

;;; Into a buffer

(defun neomoon-stage--text-only-p (node)
  (or (member (alist-get 'type node) neomoon-stage-text-types)
      (neomoon-stage--part (alist-get 'type node))
      (and (equal (alist-get 'type node) "stepper") (equal (alist-get 'layout node) "line"))
      (and (member (alist-get 'type node) '("col" "row"))
           (cl-every #'neomoon-stage--text-only-p (alist-get 'children node)))))

(defvar neomoon-stage-event-program nil
  "The command that delivers a message on stdin; nil uses `claude-compose-program'.")

(defun neomoon-stage-event-command (scene node kind value)
  "The delivery command for a stage event, its attributes after `meta'."
  (append (or neomoon-stage-event-program
              (and (boundp 'claude-compose-program) (symbol-value 'claude-compose-program)))
          (list "meta" "origin=stage" (format "scene=%s" scene) (format "node=%s" node)
                (format "kind=%s" kind) (format "value=%s" value))))

(defun neomoon-stage-event (scene node kind value &optional text)
  "Send the channel event of a click or change on NODE of SCENE; TEXT is its
message body."
  (when-let* ((command (neomoon-stage-event-command scene node kind value))
              ((car command)))
    (let ((process (make-process :name "neomoon-stage-event" :connection-type 'pipe
                                 :command command :noquery t
                                 :buffer (generate-new-buffer " *neomoon-stage-event*")
                                 :sentinel (lambda (p _)
                                             (unless (process-live-p p)
                                               (kill-buffer (process-buffer p)))))))
      (process-send-string process (or text (format "[stage %s/%s %s %s]" scene node kind value)))
      (process-send-eof process))))

(defun neomoon-stage--press (id)
  "The `:notify' of the widget node ID: its action, when it has one, else the click
is an event."
  (lambda (&rest _)
    (if-let* ((f (and id (gethash id neomoon-stage-actions))))
        (funcall f)
      (when (and id (not (string-prefix-p "ask:" id)))
        (neomoon-stage-event (or (bound-and-true-p neomoon-stage-scene) "stage") id "click" "t")))))

(cl-defun neomoon-stage-button (id label &key role confirm tag action)
  "The button node ID showing LABEL, the one way a view puts a button in a scene.
ROLE is `primary' or `danger' (else secondary), CONFIRM `hold' or nil, TAG a
lead glyph.  ACTION, when given, is stored as the press of ID."
  (when action (puthash id action neomoon-stage-actions))
  `((type . "widget") (kind . "button") (id . ,id) (label . ,label)
    ,@(when tag `((tag . ,tag)))
    ,@(pcase role ('primary '((face . "ok"))) ('danger '((face . "err"))))
    ,@(when confirm '((confirm . "hold")))))

(defun neomoon-stage--button (node env)
  "A `widgetry-buttons' spec of the button NODE."
  (append (list :label (neomoon-stage--str (neomoon-stage-value (alist-get 'label node) env))
                :notify (neomoon-stage--press (alist-get 'id node)))
          (when-let* ((tag (alist-get 'tag node))) (list :tag tag))
          (when-let* ((face (pcase (alist-get 'face node)
                              ("ok" 'neomoon-button-primary) ("err" 'neomoon-button-danger))))
            (list :label-face face))
          (when (equal (alist-get 'confirm node) "hold") (list :confirm 'hold))))

(defun neomoon-stage--insert-widget (node env)
  "Insert the widget NODE as a live widgetry control, else as its text."
  (let ((kind (or (alist-get 'kind node) (alist-get 'type node))))
    (cond ((not (require 'widgetry nil t)) (insert (neomoon-stage-text node env)))
          ((equal kind "meter")
           (let ((f (neomoon-stage--fraction node env)))
             (when-let* ((label (alist-get 'label node)))
               (insert (neomoon-stage--str (neomoon-stage-value label env)) " "))
             (widget-create 'widgetry-meter :read-only t :width (or (alist-get 'width node) 24) :tag ""
                            :value (or f 0.0) :fill-face 'widgetry-meter-fill-ok)))
          ((equal kind "button")
           (widget-create 'widgetry-buttons :buttons (list (neomoon-stage--button node env))))
          ((member kind '("toggle" "slider" "selector" "chips" "check"))
           (neomoon-stage--insert-control node kind env))
          (t (insert (neomoon-stage-text node env))))))

(defun neomoon-stage--changed (id)
  "The `:notify' of the control node ID: its action gets the new value; with none,
the change is an event."
  (lambda (widget &rest _)
    (let ((value (widget-value widget)))
      (if-let* ((f (and id (gethash id neomoon-stage-actions))))
          (funcall f value)
        (when id (neomoon-stage-event (or (bound-and-true-p neomoon-stage-scene) "stage") id "set"
                                    (json-encode value)))))))

(defun neomoon-stage--insert-control (node kind env)
  "Insert the control NODE of KIND (toggle, slider, selector, chips or check) as a
live widget."
  (let ((value (neomoon-stage-value (alist-get 'value node) env))
        (choices (alist-get 'choices node))
        (notify (neomoon-stage--changed (alist-get 'id node))))
    (pcase kind
      ("toggle" (widget-create 'widgetry-toggle :value (and value (not (eq value :false))) :notify notify))
      ("slider" (widget-create 'widgetry-slider :value (or value 0) :notify notify
                               :min (or (alist-get 'min node) 0.0) :max (or (alist-get 'max node) 1.0)
                               :decimals (alist-get 'decimals node) :step (alist-get 'step node)))
      ("selector" (widget-create 'widgetry-selector :value value :choices choices :notify notify))
      ("chips" (widget-create 'widgetry-chips :tag " ◈ " :choices choices :value value :notify notify))
      ;; A check's value is t, :false or "some" (a master box over a partly chosen group)
      ("check" (widget-create 'widgetry-check :value (and (eq value t) '(on)) :partial (equal value "some")
                              :notify notify)))))

(defun neomoon-stage--insert-text (node env)
  "Insert the text-only NODE, tagged with its id."
  (let ((start (point)))
    (neomoon-stage--insert-text-1 node env)
    (when-let* ((id (alist-get 'id node))) (neomoon-stage--tag start id))))

(defun neomoon-stage--insert-text-1 (node env)
  "Insert the text-only NODE: a row on one line, widgets live."
  (pcase (alist-get 'type node)
    ("col" (cl-loop for (c . more) on (alist-get 'children node)
                    do (neomoon-stage--insert-text c env) (when more (insert "\n"))))
    ("row"
     (let ((cs (alist-get 'children node)))
       (if (and cs (cl-every (lambda (c) (and (equal (alist-get 'kind c) "button")
                                              (require 'widgetry nil t)))
                             cs))
           ;; A row of buttons is one segmented group
           (widget-create 'widgetry-buttons :buttons (mapcar (lambda (c) (neomoon-stage--button c env)) cs))
         (cl-loop for (c . more) on cs
                  do (neomoon-stage--insert-text c env) (when more (insert " "))))))
    ((or "widget" "meter") (neomoon-stage--insert-widget node env))
    (type (if-let* ((f (plist-get (neomoon-stage--part type) :insert))) (funcall f node env)
            (insert (neomoon-stage-text node env))))))

(defun neomoon-stage--tag (start id)
  "Mark the text from START to point as node ID where no inner node claimed it:
as `neomoon-stage-node', and as `homun-node' (SCENE/ID, read by the compose
chips) in a scene buffer."
  (let ((pos start) (scene (bound-and-true-p neomoon-stage--id)))
    (while (< pos (point))
      (let ((end (or (next-single-property-change pos 'neomoon-stage-node nil (point)) (point))))
        (unless (get-text-property pos 'neomoon-stage-node)
          (put-text-property pos end 'neomoon-stage-node id)
          (put-text-property pos end 'help-echo #'neomoon-stage-hover)
          (when scene (put-text-property pos end 'homun-node (concat scene "/" id))))
        (setq pos end)))))

(defun neomoon-stage-insert (node width &optional env)
  "Insert NODE at point as blocks: text nodes as text, other subtrees as SVG WIDTH
wide.
Text of a node with an id is tagged with it (see `neomoon-stage--tag'); the
innermost id wins."
  (let ((start (point)))
    (neomoon-stage--insert node width env)
    (when-let* ((id (alist-get 'id node))) (neomoon-stage--tag start id))))

;; Pixel scrolling (`pixel-scroll-precision-mode') only moves within one display line, so a tall
;; image in one line makes upward scrolling jump or stick.  Slices of about a line's height are
;; one line each; the node tag (`neomoon-stage--tag') covers all of them, so a click on any slice
;; still resolves to the node.
(defun neomoon-stage--insert-svg (svg)
  "Insert SVG at point as slices of one line's height each."
  (let* ((h (ceiling (string-to-number (format "%s" (or (dom-attr svg 'height) 0)))))
         (rows (max 1 (ceiling h (max 1 (frame-char-height))))))
    (insert-sliced-image (svg-image svg) " " nil rows 1)))

;;; Neomacs: the GPU form of a node
;; Where scenes are shader surfaces (Neomacs) a node keeps its text as buffer text and gets
;; its graphics from shaders.  GNU Emacs keeps the SVG render, a terminal the text.

(defun neomoon-stage--gpu-p ()
  "Non-nil where scenes are shader surfaces."
  (and (require 'widgetry-scene nil t) (eq (widgetry-scene-backend-for) 'gpu)))

(defconst neomoon-stage--step-colours
  '(("done" . ok) ("now" . accent) ("next" . dim) ("failed" . error) ("you" . warn))
  "Each step state with the scene colour of its chip.")

(defun neomoon-stage--insert-stepper-gpu (node env)
  "Insert the stepper NODE a line a step, each after the shader chip of its
state (the one under way breathes), its note dim under it."
  (let ((notes (alist-get 'notes node)))
    (cl-loop for s in (alist-get 'steps node)
             for state in (neomoon-stage--states node env) for i from 0
             do (let ((face (nth 2 (or (assoc state neomoon-stage-step-marks)
                                       (assoc "next" neomoon-stage-step-marks)))))
                  (insert (widgetry-scene-chip-string
                           (alist-get state neomoon-stage--step-colours 'dim nil #'equal)
                           (and (equal state "now") 'doing))
                          (propertize s 'face face) "\n")
                  (when-let* ((n (nth i notes)) ((stringp n)) ((not (string-empty-p n))))
                    (insert (propertize (concat "    " n) 'face 'shadow) "\n"))))))

(defun neomoon-stage-graph-boxes (node env cols)
  "The cards of the graph NODE on a grid COLS cells wide, as (BOXES . ROWS):
each layer a column of boxes (LABEL X Y BW BH COLOUR SUB), SUB the ids the box
points to."
  (let* ((layers (neomoon-stage--layers node)) (nl (1+ (apply #'max 0 (mapcar #'cdr layers))))
         (cw (max 6 (/ cols nl))) (seen (make-hash-table)) (rows 0) boxes)
    (dolist (nd (alist-get 'nodes node))
      (let* ((id (alist-get 'id nd)) (l (alist-get id layers nil nil #'equal)) (r (gethash l seen 0))
             (to (cl-loop for e in (alist-get 'edges node) when (equal (car e) id) collect (cadr e))))
        (puthash l (1+ r) seen) (setq rows (max rows (* 4 (1+ r))))
        (push (list (neomoon-stage--str (neomoon-stage-value (or (alist-get 'label nd) id) env))
                    (* l cw) (* r 4) (- cw 2) 4
                    (pcase (alist-get 'state nd)
                      ("active" 'accent) ("done" 'ok) ("failed" 'error) (_ 'dim))
                    (and to (concat "→ " (string-join to ", "))))
              boxes)))
    (cons (nreverse boxes) rows)))

(defun neomoon-stage--insert-graph-gpu (node width env)
  "Insert the graph NODE as cards of real text: a box a node, layer by layer,
its state the card's colour, the nodes it points to under its label."
  (let* ((cols (max 20 (/ width (frame-char-width))))
         (drawn (neomoon-stage-graph-boxes node env cols)))
    (insert (string-join (widgetry-scene-cards-grid (car drawn) cols (cdr drawn)) "\n") "\n")))

;; Uniform c is the dot colour (linear), p.x the number of events (up to 24), d0..d5 the
;; place of each on the axis from 0 to 1.
(defconst neomoon-stage--timeline-wgsl
  "fn mainImage(fragCoord: vec2<f32>) -> vec4<f32> {
  let res = u.iResolution.xy;
  let n = i32(u_p().x);
  let mid = res.y * 0.5;
  var col = over(vec4<f32>(0.0), vec3<f32>(0.5), 0.6 * cover(abs(fragCoord.y - mid) - 0.6));
  let r = res.y * 0.2;
  for (var i = 0; i < n; i = i + 1) {
    let o = vec2<f32>(r + 2.0 + sample(i) * (res.x - 2.0 * r - 4.0), mid);
    let d = length(fragCoord - o) - r;
    let fill = cover(d);
    col = over(col, tint(1.0), 0.35 * bloom(d, 1.5) * (1.0 - fill));
    col = over(col, u_c().rgb, fill);
  }
  return col;
}"
  "The fragment shader of a timeline's axis, constant.")

(defvar-local neomoon-stage--surfaces nil
  "Overlays over the text a shader surface of this buffer shows, its id in the
property `surface'.")

(defun neomoon-stage-surfaces-sweep (&optional all)
  "Destroy the surfaces whose text a redraw deleted (their overlay is empty),
every one with ALL."
  (setq neomoon-stage--surfaces
        (seq-filter (lambda (ov)
                      (or (and (not all) (overlay-buffer ov) (< (overlay-start ov) (overlay-end ov)))
                          (progn (ignore-errors (neomacs-surface-destroy (overlay-get ov 'surface)))
                                 (delete-overlay ov)
                                 nil)))
                    neomoon-stage--surfaces)))

(defun neomoon-stage--free-surfaces () (neomoon-stage-surfaces-sweep t))

(defun neomoon-stage--insert-surface (cells props)
  "Insert CELLS spaces showing a new shader surface of PROPS, tied to an overlay
so a redraw that deletes them destroys it; nil, after a warning, when it fails."
  (neomoon-stage-surfaces-sweep)
  (condition-case err
      (let* ((id (apply #'neomacs-surface-create props))
             (start (point)))
        (insert (propertize (make-string cells ?\s) 'display
                            `(surface :id ,id :width ,(plist-get props :width)
                                      :height ,(plist-get props :height))))
        (let ((ov (make-overlay start (point) nil t nil)))
          (overlay-put ov 'surface id)
          (push ov neomoon-stage--surfaces))
        (add-hook 'kill-buffer-hook #'neomoon-stage--free-surfaces nil t)
        t)
    (error (display-warning 'neomoon-stage (format "A stage shader failed, showing text: %S" err) :error)
           nil)))

(defun neomoon-stage-timeline-shares (node env)
  "The events of the timeline NODE sorted, as (SHARE . LABEL), SHARE its place
from 0 to 1 on the axis."
  (let* ((evs (mapcar (lambda (e) (cons (let ((a (neomoon-stage-value (alist-get 'at e) env))) (if (numberp a) a 0))
                                        (neomoon-stage--str (neomoon-stage-value (alist-get 'label e) env))))
                      (alist-get 'events node)))
         (lo (apply #'min 0 (mapcar #'car evs))) (hi (apply #'max 1 (mapcar #'car evs))))
    (mapcar (lambda (e) (cons (/ (- (car e) lo) (float (max 1e-9 (- hi lo)))) (cdr e)))
            (sort evs (lambda (a b) (< (car a) (car b)))))))

(defun neomoon-stage--insert-timeline-gpu (node width env)
  "Insert the timeline NODE as a shader surface of its axis and dots, then its
events as text: the text alone when the shader fails."
  (let* ((cols (max 20 (/ width (frame-char-width))))
         (shares (neomoon-stage-timeline-shares node env))
         (all (vconcat (mapcar #'car (last shares 24)) (make-vector 24 0.0))))
    (when (and shares
               (neomoon-stage--insert-surface
                cols (list :width (* cols (frame-char-width)) :height (frame-char-height)
                           :animate nil
                           :shader (concat widgetry-scene--wgsl-common widgetry-scene--wgsl-series
                                           neomoon-stage--timeline-wgsl)
                           :uniforms `((c . ,(widgetry-scene--linear 'accent))
                                       (p . ,(vector (float (min 24 (length shares))) 0.0 0.0 0.0))
                                       ,@(cl-loop for i below 6
                                                  collect (cons (intern (format "d%d" i))
                                                                (seq-subseq all (* 4 i) (* 4 (1+ i)))))))))
      (insert "\n"))
    (insert (neomoon-stage--timeline-text node env) "\n")))

(defun neomoon-stage--insert-gpu (node width env)
  "Insert the GPU form of NODE; non-nil when it has one."
  (pcase (alist-get 'type node)
    ("stepper" (neomoon-stage--insert-stepper-gpu node env) t)
    ("graph" (neomoon-stage--insert-graph-gpu node width env) t)
    ("timeline" (neomoon-stage--insert-timeline-gpu node width env) t)
    ;; a row of nodes that all have a text or GPU form: each in turn, not one SVG
    ("row" (when (cl-every #'neomoon-stage--gpu-form-p (alist-get 'children node))
             (dolist (c (alist-get 'children node)) (neomoon-stage-insert c width env))
             t))))

(defun neomoon-stage--gpu-form-p (node)
  "Non-nil when NODE is drawn without SVG where scenes are shader surfaces."
  (or (neomoon-stage--text-only-p node)
      (member (alist-get 'type node) '("stepper" "graph" "timeline" "chart"))
      (and (member (alist-get 'type node) '("row" "col"))
           (cl-every #'neomoon-stage--gpu-form-p (alist-get 'children node)))))

(defun neomoon-stage--insert (node width env)
  (cond ((and (equal (alist-get 'type node) "col") (not (neomoon-stage--text-only-p node)))
         (dolist (c (alist-get 'children node)) (neomoon-stage-insert c width env)))
        ((neomoon-stage--text-only-p node) (neomoon-stage--insert-text node env) (insert "\n"))
        ((and (equal (alist-get 'type node) "chart") (fboundp 'neomoon-stage-kit-scene-chart)
              (neomoon-stage-kit-scene-chart node env)))
        ((and (neomoon-stage--gpu-p) (neomoon-stage--insert-gpu node width env)))
        ((and (fboundp 'widgetry-graphic-p) (widgetry-graphic-p)) (neomoon-stage--insert-svg (neomoon-stage-svg node width env)) (insert "\n"))
        (t (insert (neomoon-stage-text node env) "\n"))))

;;; Presets

(defun neomoon-stage-steps (title steps &optional line)
  "A scene of TITLE over STEPS, each (TEXT STATE NOTE); with LINE, the steps on one
line."
  `((type . "col")
    (children . (,@(when title `(((type . "text") (id . "title") (face . "title") (text . ,title))))
                 ((type . "stepper") (id . "steps")
                  (steps . ,(mapcar #'car steps))
                  (states . ,(mapcar (lambda (s) (or (nth 1 s) "next")) steps))
                  ,@(when (cl-some (lambda (s) (nth 2 s)) steps)
                      `((notes . ,(mapcar (lambda (s) (or (nth 2 s) "")) steps))))
                  ,@(when line '((layout . "line"))))))))

(defun neomoon-stage-build (title steps &rest more)
  "A scene of an image build: the TITLE line (a list of text nodes), STEPS
\(see `neomoon-stage-steps') on one line, then MORE: :meter FRACTION,
:info TEXT, :note TEXT
\(an error) and :buttons, a list of `neomoon-stage-button' nodes."
  (let ((meter (plist-get more :meter)) (info (plist-get more :info))
        (note (plist-get more :note)) (buttons (plist-get more :buttons)))
    `((type . "col")
      (children
       ((type . "row") (id . "head") (children . ,title))
       ((type . "text") (text . ""))
       ,(cadr (assq 'children (neomoon-stage-steps nil steps t)))
       ((type . "text") (text . ""))
       ((type . "row") (id . "progress")
        (children . (,@(when meter `(((type . "widget") (id . "meter") (kind . "meter") (label . "build")
                                      (value . ,meter))))
                     ((type . "text") (id . "info") (face . "dim") (text . ,(or info ""))))))
       ,@(when note `(((type . "text") (id . "note") (face . "err") (text . ,note))))
       ((type . "text") (text . ""))
       ((type . "row") (id . "buttons")
        (children . ,buttons))))))

;;; The ask preset

(defun neomoon-ask-answer (id question choices text status &rest more)
  "The answer object of question ID, shared by the ask scene and the Org renderer.
CHOICES is the list of ticked texts, TEXT the free answer, STATUS \"answered\" or
\"na\"; MORE are extra (KEY . VALUE) pairs."
  `((id . ,id) (question . ,question) (choices . ,(vconcat choices)) (text . ,text)
    (status . ,status) ,@more))

(defun neomoon-ask--send (id question choices text)
  "Deliver the answer to question ID as a stage event at once."
  (neomoon-stage-event (or (bound-and-true-p neomoon-stage-scene) "ask") id "answer" "t"
                     (json-serialize (neomoon-ask-answer id question choices text "answered"))))

(defun neomoon-ask--mark (key label on)
  "Redraw the option button KEY of the open scene, LABEL ticked when ON."
  (when-let* ((scene (bound-and-true-p neomoon-stage-scene))
              (s (and (boundp 'neomoon-stage-scenes) (gethash scene neomoon-stage-scenes))))
    (neomoon-stage-patch (neomoon-stage-scene-owner s) scene
                       `(((path . ,(format "/%s/label" key)) (set . ,(if on (concat "☑ " label) label)))))))

(defun neomoon-stage-ask (questions)
  "A scene of QUESTIONS, each (ID TEXT KIND OPTIONS), KIND choice, many or text.
Every question is answered on its own: a choice sends when picked, many sends on
its Send button after the options are ticked, text on its Answer button (a
prompt)."
  (let (children)
    (pcase-dolist (`(,id ,text ,kind ,options) questions)
      (let ((picked (list nil)) (n 0) (buttons nil))
        (push `((type . "text") (id . ,(format "%s-q" id)) (face . "title") (text . ,text)) children)
        (pcase kind
          ("text"
           (puthash (format "ask:%s" id)
                    (lambda ()
                      (if (and (bound-and-true-p neomoon-layout-phone) (bound-and-true-p neomoon-ask-text-function))
                          (funcall neomoon-ask-text-function text (lambda (answer) (neomoon-ask--send id text nil answer)))
                        (neomoon-ask--send id text nil (read-string (concat text " ")))))
                    neomoon-stage-actions)
           (push `((type . "widget") (kind . "button") (id . ,(format "ask:%s" id))
                   (label . "Answer")) buttons))
          (_
           (dolist (opt options)
             (let ((key (format "ask:%s:%d" id (cl-incf n))) (opt opt))
               (puthash key (if (equal kind "many")
                                (lambda () (setcar picked (if (member opt (car picked))
                                                              (remove opt (car picked))
                                                            (append (car picked) (list opt))))
                                  (neomoon-ask--mark key opt (member opt (car picked))))
                              (lambda () (neomoon-ask--send id text (list opt) "")))
                        neomoon-stage-actions)
               (push `((type . "widget") (kind . "button") (id . ,key) (label . ,opt)) buttons)))
           (when (equal kind "many")
             (puthash (format "ask:%s" id)
                      (lambda () (neomoon-ask--send id text (car picked) ""))
                      neomoon-stage-actions)
             (push `((type . "widget") (kind . "button") (id . ,(format "ask:%s" id))
                     (label . "Send") (face . "ok")) buttons))))
        (push `((type . "row") (id . ,(format "%s-a" id)) (children . ,(nreverse buttons))) children)))
    `((type . "col") (children . ,(nreverse children)))))

(provide 'neomoon-stage)
;;; neomoon-stage.el ends here
