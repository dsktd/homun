;;; neomoon-diagram.el --- Native flowchart diagrams, no mmdr -*- lexical-binding: t -*-

;; Parses a small Mermaid flowchart subset, lays it out in layers (longest path, then
;; barycentric ordering) and draws it in Elisp: an SVG built with svg.el and themed from
;; faces, box-drawing text on a tty, or in Neomacs cards of real text (a wash, a rounded box
;; label and a shader chip a node) joined by box-drawing edges.  The transcript (claude-transcript-diagram.el) uses it
;; by default for ```mermaid blocks; syntax outside the subset signals `user-error', which the
;; caller turns into a fallback.

;;; Code:

(require 'homun-obsolete)
(require 'cl-lib)
(require 'subr-x)
(require 'svg)
(require 'image)
(require 'widgetry-scene)

(defgroup neomoon-diagram nil "Native flowchart diagrams." :group 'applications)

(defcustom neomoon-diagram-max-nodes 120
  "Diagrams with more nodes than this are not drawn (the layout is too slow)."
  :type 'natnum)

(defface neomoon-diagram-edge '((t (:inherit shadow))) "Edges and arrow heads.")
(defface neomoon-diagram-node '((t (:inherit default))) "Node outlines and labels.")
(defface neomoon-diagram-group '((t (:inherit shadow))) "Subgraph frames.")

;;;; Parsing

(cl-defstruct (neomoon-diagram (:constructor neomoon-diagram--make) (:copier nil))
  dir nodes edges groups)
;; nodes: list of (ID LABEL SHAPE) in order of appearance; SHAPE is `box', `round' or `diamond'.
;; edges: list of (FROM TO LABEL).  groups: list of (TITLE ID...).

(defconst neomoon-diagram--brackets
  '(("((" "))" round) ("([" "])" round) ("[" "]" box) ("(" ")" round) ("{" "}" diamond))
  "Opening and closing text of a node label, and the shape.")

(defun neomoon-diagram-kind (source)
  "The diagram type of Mermaid SOURCE: its first word, as graph."
  (catch 'kind
    (dolist (raw (split-string source "\n"))
      (let ((line (string-trim (replace-regexp-in-string "%%.*" "" raw))))
        (unless (string-empty-p line)
          (throw 'kind (car (split-string line "[ \t;]" t))))))
    ""))

(defun neomoon-diagram-supported-p (source)
  "Non-nil when SOURCE is a kind of diagram this file can draw."
  (member (neomoon-diagram-kind source) '("graph" "flowchart")))

(defun neomoon-diagram--clean (s)
  "S trimmed, without surrounding double quotes."
  (let ((s (string-trim s)))
    (if (string-match "\\`\"\\(.*\\)\"\\'" s) (match-string 1 s) s)))

(defun neomoon-diagram--node-at (line pos)
  "Parse a node at POS of LINE: (ID LABEL SHAPE END EXPLICIT), or nil."
  (when (string-match "[ \t]*\\([A-Za-z0-9_]+\\)" line pos)
    (let ((id (match-string 1 line)) (end (match-end 0)) label (shape 'box))
      (dolist (b neomoon-diagram--brackets)
        (when (and (not label) (string-prefix-p (car b) (substring line end)))
          (let* ((from (+ end (length (car b)))) (close (string-search (cadr b) line from)))
            (when close
              (setq label (neomoon-diagram--clean (substring line from close))
                    shape (nth 2 b)
                    end (+ close (length (cadr b))))))))
      (list id (or label id) shape end (and label t)))))

(defun neomoon-diagram--edge-at (line pos)
  "Parse an edge operator at POS of LINE: (LABEL END), or nil."
  (cond ((and (string-match "[ \t]*--[ \t]+\\([^-|>][^|>]*?\\)[ \t]+\\(?:-->\\|---\\)" line pos)
              (= (match-beginning 0) pos))
         (list (match-string 1 line) (match-end 0)))
        ((and (string-match "[ \t]*\\(?:-->\\|---\\|-\\.->\\|==>\\)\\(?:|\\([^|]*\\)|\\)?" line pos)
              (= (match-beginning 0) pos))
         (list (and (match-string 1 line) (neomoon-diagram--clean (match-string 1 line)))
               (match-end 0)))))

(defun neomoon-diagram-parse (source)
  "Parse the Mermaid flowchart SOURCE into a `neomoon-diagram'.
Signal `user-error' on bad input."
  (let ((nodes nil) (edges nil) (groups nil) (open nil) (dir 'TB) (seen nil))
    (cl-flet ((note (n)
                (let ((old (assoc (car n) nodes)))
                  (cond ((null old) (push (list (car n) (nth 1 n) (nth 2 n)) nodes))
                        ((nth 4 n) (setf (nth 1 old) (nth 1 n) (nth 2 old) (nth 2 n))))
                  (dolist (g open)
                    (unless (member (car n) (cdr g)) (setcdr (last g) (list (car n))))))))
      (dolist (raw (split-string source "\n"))
        (let ((line (string-trim (replace-regexp-in-string "%%.*" "" raw))))
          (cond
           ((string-empty-p line))
           ((not seen)
            (unless (string-match "\\`\\(?:graph\\|flowchart\\)[ \t]+\\(LR\\|RL\\|TB\\|TD\\|BT\\)" line)
              (user-error "Not a flowchart: %s" line))
            (setq seen t dir (if (equal (match-string 1 line) "TD") 'TB (intern (match-string 1 line)))))
           ((string-match "\\`subgraph[ \t]+\\(.*\\)" line)
            (let ((g (list (neomoon-diagram--clean
                            (replace-regexp-in-string "\\`[A-Za-z0-9_]+[ \t]*\\[\\(.*\\)\\]\\'" "\\1"
                                                      (match-string 1 line))))))
              (push g open) (push g groups)))
           ((equal line "end") (pop open))
           ((string-match-p "\\`\\(?:direction\\|style\\|classDef\\|class\\|linkStyle\\|click\\)\\b" line))
           (t
            (let ((pos 0) (n (length line)) prev label)
              (while (< pos n)
                (let ((node (neomoon-diagram--node-at line pos)))
                  (unless node (user-error "Cannot read: %s" line))
                  (note node)
                  (when prev (push (list prev (car node) label) edges))
                  (setq pos (nth 3 node) prev (car node) label nil)
                  (let ((e (neomoon-diagram--edge-at line pos)))
                    (cond (e (setq label (car e) pos (nth 1 e)))
                          ((string-match-p "\\`[ \t;]*\\'" (substring line pos)) (setq pos n))
                          (t (user-error "Cannot read: %s" line))))))))))))
    (unless seen (user-error "Empty diagram"))
    (when (> (length nodes) neomoon-diagram-max-nodes) (user-error "Too large: %d nodes" (length nodes)))
    (neomoon-diagram--make :dir dir :nodes (nreverse nodes) :edges (nreverse edges)
                         :groups (nreverse groups))))

;;;; Layout

(defun neomoon-diagram--layers (d)
  "Hash of node id to layer: longest path from the sources, back edges ignored."
  (let ((state (make-hash-table :test 'equal)) (order nil) (forward nil)
        (layer (make-hash-table :test 'equal)))
    (cl-labels ((visit (id)
                  (unless (gethash id state)
                    (puthash id 'open state)
                    (dolist (e (neomoon-diagram-edges d))
                      (when (and (equal (car e) id) (not (eq (gethash (cadr e) state) 'open)))
                        (push e forward)
                        (visit (cadr e))))
                    (puthash id 'done state)
                    (push id order))))
      (dolist (n (neomoon-diagram-nodes d)) (visit (car n))))
    (dolist (id order) (puthash id 0 layer))
    (dolist (id order)                  ; reverse postorder: a topological order of FORWARD
      (dolist (e forward)
        (when (equal (car e) id)
          (puthash (cadr e) (max (gethash (cadr e) layer) (1+ (gethash id layer))) layer))))
    layer))

(defun neomoon-diagram--order (d layer)
  "Vector of lists of node ids, one per layer, ordered by barycenter sweeps."
  (let* ((depth (1+ (apply #'max 0 (hash-table-values layer))))
         (rows (make-vector depth nil)) (pos (make-hash-table :test 'equal)))
    (dolist (n (neomoon-diagram-nodes d))
      (let ((l (gethash (car n) layer))) (aset rows l (append (aref rows l) (list (car n))))))
    (cl-flet ((reindex ()
                (dotimes (l depth)
                  (cl-loop for id in (aref rows l) for i from 0 do (puthash id i pos))))
              (neighbours (id up)
                (cl-loop for e in (neomoon-diagram-edges d)
                         for other = (cond ((and up (equal (cadr e) id)) (car e))
                                           ((and (not up) (equal (car e) id)) (cadr e)))
                         when (and other (= (gethash other layer)
                                            (+ (gethash id layer) (if up -1 1))))
                         collect other)))
      (reindex)
      (dotimes (_ 4)
        (dolist (up '(t nil))
          (dolist (l (if up (number-sequence 1 (1- depth)) (number-sequence (- depth 2) 0 -1)))
            (aset rows l (cl-stable-sort
                          (copy-sequence (aref rows l)) #'<
                          :key (lambda (id)
                                 (let ((ns (neighbours id up)))
                                   (if ns
                                       (/ (float (apply #'+ (mapcar (lambda (o) (gethash o pos)) ns)))
                                          (length ns))
                                     (float (gethash id pos)))))))
            (reindex)))))
    rows))

(defun neomoon-diagram-layout (d size layer-gap cross-gap)
  "Place the nodes of D.  SIZE maps a node to (WIDTH . HEIGHT).
Return (BOXES WIDTH HEIGHT), BOXES an alist of id to (X Y W H)."
  (let* ((layer (neomoon-diagram--layers d)) (rows (neomoon-diagram--order d layer))
         (dir (neomoon-diagram-dir d)) (horizontal (memq dir '(LR RL)))
         (sizes (mapcar (lambda (n) (cons (car n) (funcall size n))) (neomoon-diagram-nodes d)))
         (along (lambda (id) (let ((s (cdr (assoc id sizes)))) (if horizontal (car s) (cdr s)))))
         (cross (lambda (id) (let ((s (cdr (assoc id sizes)))) (if horizontal (cdr s) (car s)))))
         (spans (mapcar (lambda (row)
                          (+ (apply #'+ (mapcar cross row)) (* cross-gap (max 0 (1- (length row))))))
                        (append rows nil)))
         (total-cross (apply #'max 1 spans)) (offset 0) (boxes nil))
    (cl-loop for row across rows for span in spans
             for depth = (apply #'max 1 (mapcar along row))
             do (let ((c (/ (- total-cross span) 2)))
                  (dolist (id row)
                    (let* ((a-size (funcall along id)) (c-size (funcall cross id))
                           (a (+ offset (/ (- depth a-size) 2))))
                      (push (cons id (if horizontal (list a c a-size c-size) (list c a c-size a-size)))
                            boxes)
                      (setq c (+ c c-size cross-gap))))
                (setq offset (+ offset depth layer-gap))))
    (let* ((total-along (- offset layer-gap))
           (w (if horizontal total-along total-cross))
           (h (if horizontal total-cross total-along)))
      (cond ((eq dir 'RL)
             (setq boxes (mapcar (pcase-lambda (`(,id ,x ,y ,bw ,bh)) (list id (- w x bw) y bw bh)) boxes)))
            ((eq dir 'BT)
             (setq boxes (mapcar (pcase-lambda (`(,id ,x ,y ,bw ,bh)) (list id x (- h y bh) bw bh)) boxes))))
      (list (mapcar (lambda (b) (cons (car b) (cdr b))) boxes) w h))))

(defun neomoon-diagram--horizontal-p (d)
  (memq (neomoon-diagram-dir d) '(LR RL)))

(defun neomoon-diagram--forward-p (d a b)
  "Non-nil when box B lies after box A along the direction of D."
  (pcase-let ((`(,ax ,ay ,aw ,ah) a) (`(,bx ,by ,_bw ,_bh) b))
    (if (neomoon-diagram--horizontal-p d) (<= (+ ax aw) bx) (<= (+ ay ah) by))))

(defun neomoon-diagram--back-edges (d boxes)
  "The edges of D whose target lies before the source (loops), minus self loops."
  (cl-loop for e in (neomoon-diagram-edges d)
           for a = (cdr (assoc (car e) boxes)) for b = (cdr (assoc (cadr e) boxes))
           when (and a b (not (equal (car e) (cadr e))) (not (neomoon-diagram--forward-p d a b)))
           collect e))

;;;; SVG

(defun neomoon-diagram--hex (face attribute fallback)
  "The ATTRIBUTE colour of FACE as #rrggbb, or FALLBACK."
  (let* ((name (face-attribute face attribute nil t))
         (rgb (and (stringp name) (not (string-prefix-p "unspecified" name))
                   (color-name-to-rgb name))))
    (if rgb (apply #'color-rgb-to-hex (append rgb '(2))) fallback)))

(defun neomoon-diagram--rect (box)
  "BOX (X Y W H) as (X0 Y0 X1 Y1)."
  (list (car box) (cadr box) (+ (car box) (nth 2 box)) (+ (cadr box) (nth 3 box))))

(defun neomoon-diagram--overlap-p (a b)
  "Non-nil when rectangles A and B, each (X0 Y0 X1 Y1), overlap."
  (and (< (car a) (nth 2 b)) (< (car b) (nth 2 a))
       (< (cadr a) (nth 3 b)) (< (cadr b) (nth 3 a))))

(defun neomoon-diagram--ends(d a b)
  "Points (X1 Y1 X2 Y2) of a forward edge from box A to box B (X Y W H) of D."
  (pcase-let ((`(,ax ,ay ,aw ,ah) a) (`(,bx ,by ,bw ,bh) b))
    (if (neomoon-diagram--horizontal-p d)
        (list (+ ax aw) (+ ay (/ ah 2.0)) bx (+ by (/ bh 2.0)))
      (list (+ ax (/ aw 2.0)) (+ ay ah) (+ bx (/ bw 2.0)) by))))

(defun neomoon-diagram--loop-ends (d a b lane)
  "Points (X1 Y1 X2 Y2 C1 C2) of a back edge A to B of D, on LANE.
C1 and C2 are the control points of the curve."
  (pcase-let ((`(,ax ,ay ,aw ,ah) a) (`(,bx ,by ,bw ,bh) b))
    (if (neomoon-diagram--horizontal-p d)
        (let* ((y (+ (max (+ ay ah) (+ by bh)) lane)) (x1 (+ ax (/ aw 2.0))) (x2 (+ bx (/ bw 2.0))))
          (list x1 (+ ay ah) x2 (+ by bh) (list x1 y) (list x2 y)))
      (let* ((x (+ (max (+ ax aw) (+ bx bw)) lane)) (y1 (+ ay (/ ah 2.0))) (y2 (+ by (/ bh 2.0))))
        (list (+ ax aw) y1 (+ bx bw) y2 (list x y1) (list x y2))))))

(defun neomoon-diagram--bezier-at (p0 p1 p2 p3 tt)
  "The point (X . Y) at TT (0 to 1) of the cubic curve P0 P1 P2 P3, each (X Y)."
  (let ((u (- 1 tt)))
    (cl-flet ((at (i) (+ (* u u u (nth i p0)) (* 3 u u tt (nth i p1))
                         (* 3 u tt tt (nth i p2)) (* tt tt tt (nth i p3)))))
      (cons (at 0) (at 1)))))

(defun neomoon-diagram--label-spot (candidates width ch taken)
  "The first of CANDIDATES (points) where a label WIDTH wide is clear of TAKEN.
A candidate is (X . Y), TAKEN a list of (X0 Y0 X1 Y1); else the first candidate."
  (or (cl-find-if (lambda (p)
                    (let ((r (list (- (car p) (/ width 2.0) 3) (- (cdr p) (* 0.6 ch))
                                   (+ (car p) (/ width 2.0) 3) (+ (cdr p) (* 0.6 ch)))))
                      (not (cl-some (lambda (o) (neomoon-diagram--overlap-p r o)) taken))))
                  candidates)
      (car candidates)))

(defun neomoon-diagram-svg (d &optional frame colors)
  "An SVG object of diagram D, sized from FRAME's font.
COLORS is (FOREGROUND BACKGROUND DIM) as hex strings, else the faces."
  (let* ((gui (display-graphic-p frame))
         (cw (if gui (frame-char-width frame) 9)) (ch (if gui (frame-char-height frame) 20))
         (fg (or (nth 0 colors) (neomoon-diagram--hex 'neomoon-diagram-node :foreground "#d0d0d0")))
         (bg (or (nth 1 colors) (neomoon-diagram--hex 'default :background "#202020")))
         (dim (or (nth 2 colors) (neomoon-diagram--hex 'neomoon-diagram-edge :foreground "#808080")))
         (grp (or (nth 2 colors) (neomoon-diagram--hex 'neomoon-diagram-group :foreground "#808080")))
         (pad (* 2 cw)) (fs (* ch 0.8)) (margin (* 2 ch))
         (lay (neomoon-diagram-layout
               d (lambda (n) (cons (+ (* cw (string-width (nth 1 n))) (* 3 cw)) (* 2.2 ch)))
               (if (neomoon-diagram--horizontal-p d)
                   ;; room for the widest edge label between two layers
                   (max (* 3 ch) (* cw (+ 4 (apply #'max 0 (mapcar (lambda (e) (string-width (or (nth 2 e) "")))
                                                                   (neomoon-diagram-edges d))))))
                 (* 3 ch))
               (if (neomoon-diagram--horizontal-p d) (* 1.6 ch) (* 2 cw))))
         (boxes (car lay))
         (loops (neomoon-diagram--back-edges d boxes))
         (room (* (* 2.5 ch) (length loops)))
         (horiz (neomoon-diagram--horizontal-p d))
         (taken nil)                    ; label rectangles placed, in layout coordinates
         (svg(svg-create (+ (nth 1 lay) (* 2 margin) (if horiz 0 room))
                          (+ (nth 2 lay) (* 2 margin) (if horiz room 0))
                          :stroke-width (* ch 0.07))))
    (cl-flet ((mx (v) (+ v margin)))
      (let (drawn)
        (dolist (g (neomoon-diagram-groups d))
          (when-let* ((bs (delq nil (mapcar (lambda (id) (cdr (assoc id boxes))) (cdr g)))))
            (let* ((x0 (- (apply #'min (mapcar #'car bs)) pad))
                   (y0 (- (apply #'min (mapcar #'cadr bs)) pad (* 1.2 ch)))
                   (x1 (+ (apply #'max (mapcar (lambda (b) (+ (car b) (nth 2 b))) bs)) pad))
                   (y1 (+ (apply #'max (mapcar (lambda (b) (+ (cadr b) (nth 3 b))) bs)) pad))
                   (rect (list x0 y0 x1 y1))
                   ;; Drawn only when it holds no foreign node and overlaps
                   ;; no other box; otherwise only the label stays.
                   (clean (and (not (cl-some (lambda (b) (and (not (memq b bs))
                                                              (neomoon-diagram--overlap-p
                                                               rect (neomoon-diagram--rect b))))
                                             (mapcar #'cdr boxes)))
                               (not (cl-some (lambda (r) (neomoon-diagram--overlap-p rect r)) drawn)))))
              (when clean
                (push rect drawn)
                (svg-rectangle svg (mx x0) (mx y0) (- x1 x0) (- y1 y0) :rx 6 :fill "none"
                               :stroke-color grp :stroke-dasharray "4 3"))
              (let* ((tx (if clean (+ x0 6) (car (car bs))))
                     (ty (if clean (+ y0 (* 0.9 ch)) (- (cadr (car bs)) (* 0.3 ch))))
                     (tw (* cw 0.9 (string-width (car g))))
                     ;; Up off a node or another label, a line at a time
                     (ty (cl-loop for dy from 0 to (* 6 ch) by ch
                                  for y = (- ty dy)
                                  for r = (list tx (- y (* 0.9 ch)) (+ tx tw) (+ y (* 0.3 ch)))
                                  unless (cl-some (lambda (o) (neomoon-diagram--overlap-p r o))
                                                  (append taken (mapcar (lambda (b) (neomoon-diagram--rect (cdr b)))
                                                                        boxes)))
                                  return y
                                  finally return ty)))
                (push (list tx (- ty (* 0.9 ch)) (+ tx tw) (+ ty (* 0.3 ch))) taken)
                (svg-text svg (car g) :x (mx tx) :y (mx ty)
                          :fill grp :font-size (* fs 0.9)))))))
      (dolist (e (neomoon-diagram-edges d))
        (let ((a (cdr (assoc (car e) boxes))) (b (cdr (assoc (cadr e) boxes))))
          (when (and a b (not (equal (car e) (cadr e))))
            (pcase-let* ((loop (memq e loops))
                         (`(,x1 ,y1 ,x2 ,y2 ,l1 ,l2)
                          (if loop
                              (neomoon-diagram--loop-ends
                               d a b (* 1.5 ch (- (length loops) (length loop) -1)))
                            (neomoon-diagram--ends d a b)))
                         (k (/ (if horiz (- x2 x1) (- y2 y1)) 2.0))
                         (c1 (or l1 (if horiz (list (+ x1 k) y1) (list x1 (+ y1 k)))))
                         (c2 (or l2 (if horiz (list (- x2 k) y2) (list x2 (- y2 k)))))
                         (ang (atan (- y2 (cadr c2)) (- x2 (car c2)))) (s (* 0.6 ch)))
              (svg-path svg `((moveto ((,(mx x1) . ,(mx y1))))
                              (curveto ((,(mx (car c1)) ,(mx (cadr c1))
                                         ,(mx (car c2)) ,(mx (cadr c2))
                                         ,(mx x2) ,(mx y2)))))
                        :fill "none" :stroke-color dim)
              (svg-polygon svg (list (cons (mx x2) (mx y2))
                                     (cons (mx (- x2 (* s (cos (- ang 0.4))))) (mx (- y2 (* s (sin (- ang 0.4))))))
                                     (cons (mx (- x2 (* s (cos (+ ang 0.4))))) (mx (- y2 (* s (sin (+ ang 0.4)))))))
                           :fill dim :stroke-color dim)
              (when (and (nth 2 e) (not (string-empty-p (nth 2 e))))
                (let* ((lw (* cw (string-width (nth 2 e))))
                       (spot (neomoon-diagram--label-spot
                              (append
                               (and loop (list (if horiz
                                                   (cons (/ (+ x1 x2) 2.0) (cadr c1))
                                                 (cons (car c1) (/ (+ y1 y2) 2.0)))))
                               (mapcar (lambda (tt) (neomoon-diagram--bezier-at (list x1 y1) c1 c2 (list x2 y2) tt))
                                       '(0.5 0.4 0.6 0.3 0.7 0.2 0.8)))
                              lw ch (append taken (mapcar (lambda (b) (neomoon-diagram--rect (cdr b))) boxes))))
                       (lx (mx (car spot))) (ly (mx (cdr spot))))
                  (push (list (- (car spot) (/ lw 2.0) 3) (- (cdr spot) (* 0.6 ch))
                              (+ (car spot) (/ lw 2.0) 3) (+ (cdr spot) (* 0.6 ch)))
                        taken)
                  (svg-rectangle svg (- lx (/ lw 2.0) 3) (- ly (* 0.6 ch)) (+ lw 6) (* 1.2 ch)
                                 :fill bg :stroke "none")
                  (svg-text svg (nth 2 e) :x lx :y (+ ly (* 0.3 ch)) :fill fg :text-anchor "middle"
                            :font-size (* fs 0.9))))))))
      (dolist (n (neomoon-diagram-nodes d))
        (pcase-let ((`(,x ,y ,w ,h) (cdr (assoc (car n) boxes))))
          (if (eq (nth 2 n) 'diamond)
              (svg-polygon svg (list (cons (mx (+ x (/ w 2))) (mx y)) (cons (mx (+ x w)) (mx (+ y (/ h 2))))
                                     (cons (mx (+ x (/ w 2))) (mx (+ y h))) (cons (mx x) (mx (+ y (/ h 2)))))
                           :fill bg :stroke-color fg)
            (svg-rectangle svg (mx x) (mx y) w h :rx (if (eq (nth 2 n) 'round) (/ h 2) 5)
                           :fill bg :stroke-color fg))
          (svg-text svg (nth 1 n) :x (mx (+ x (/ w 2))) :y (mx (+ y (/ h 2) (* 0.3 ch)))
                    :fill fg :text-anchor "middle" :font-size fs))))
    svg))

;;;; Text

(defun neomoon-diagram-text (d &optional cards)
  "Diagram D drawn in box-drawing characters, as a string.
With CARDS each node is a card of real text instead (Neomacs): a wash of
the accent colour over its box, its label in a rounded box face after a
shader chip, the edges box-drawing text in `neomoon-diagram-edge'."
  (let* ((horiz (neomoon-diagram--horizontal-p d))
         (lay (neomoon-diagram-layout d (lambda (n) (cons (+ 4 (string-width (nth 1 n))) 3))
                                    (if horiz 8 3) (if horiz 1 3)))
         (boxes (mapcar (lambda (b) (cons (car b) (mapcar #'round (cdr b)))) (car lay)))
         (loops (neomoon-diagram--back-edges d boxes))
         (room (+ (* 2 (length loops))
                  (apply #'max 0 (mapcar (lambda (e) (string-width (or (nth 2 e) ""))) loops))))
         (w (+ 2 (round (nth 1 lay)) (if horiz 0 room)))
         (h (+ 1 (round (nth 2 lay)) (if horiz room 0)))
         (grid (make-vector h nil)))
    (dotimes (i h) (aset grid i (make-vector w ?\s)))
    (cl-labels ((put (x y c) (when (and (>= x 0) (< x w) (>= y 0) (< y h)) (aset (aref grid y) x c)))
                (at (x y) (if (and (>= x 0) (< x w) (>= y 0) (< y h)) (aref (aref grid y) x) ?\s))
                (seg (x1 y1 x2 y2)
                  (if (= y1 y2)
                      (cl-loop for x from (min x1 x2) to (max x1 x2)
                               do (put x y1 (if (memq (at x y1) '(?│ ?┼)) ?┼ ?─)))
                    (cl-loop for y from (min y1 y2) to (max y1 y2)
                             do (put x1 y (if (memq (at x1 y) '(?─ ?┼)) ?┼ ?│)))))
                (corner (x y a b)
                  (put x y (pcase (sort (list a b) #'string<)
                             ('("e" "s") ?┌) ('("s" "w") ?┐) ('("e" "n") ?└) ('("n" "w") ?┘) (_ ?┼))))
                (label (text x y)
                  (cl-loop for c across text for i from 0 do (put (+ x i) y c))))
      (dolist (e (neomoon-diagram-edges d))
        (let ((a (cdr (assoc (car e) boxes))) (b (cdr (assoc (cadr e) boxes))))
          (when (and a b (not (equal (car e) (cadr e))))
            (pcase-let ((`(,ax ,ay ,aw ,ah) a) (`(,bx ,by ,bw ,bh) b)
                        (loop (memq e loops)))
              (cond
               ;; A loop goes round the outside, on a lane of its own, so no box is crossed
               (loop
                (let ((lane (* 2 (- (length loops) (length loop) -1))))
                  (if horiz
                      (let* ((y (+ (max (+ ay ah) (+ by bh)) lane -1))
                             (x1 (+ ax (/ aw 2))) (x2 (+ bx (/ bw 2))))
                        (seg x1 (+ ay ah) x1 y) (seg x1 y x2 y) (seg x2 y x2 (+ by bh))
                        (corner x1 y "n" (if (> x2 x1) "e" "w")) (corner x2 y "n" (if (> x2 x1) "w" "e"))
                        (put x2 (+ by bh) ?▴)
                        (when (nth 2 e) (label (nth 2 e) (1+ (min x1 x2)) (1+ y))))
                    (let* ((x (+ (max (+ ax aw) (+ bx bw)) lane))
                           (y1 (+ ay (/ ah 2))) (y2 (+ by (/ bh 2))))
                      (seg (+ ax aw) y1 x y1) (seg x y1 x y2) (seg (+ bx bw) y2 x y2)
                      (corner x y1 "w" (if (> y2 y1) "s" "n")) (corner x y2 "w" (if (> y2 y1) "n" "s"))
                      (put (+ bx bw) y2 ?◂)
                      (when (nth 2 e) (label (nth 2 e) (1+ x) (/ (+ y1 y2) 2)))))))
               (horiz
                (let* ((x1 (+ ax aw)) (y1 (+ ay (/ ah 2)))
                       (x2 (1- bx)) (y2 (+ by (/ bh 2)))
                       (xm (/ (+ x1 x2) 2)))
                  (seg x1 y1 xm y1) (unless (= y1 y2) (seg xm y1 xm y2)) (seg xm y2 x2 y2)
                  (unless (= y1 y2)
                    (corner xm y1 "w" (if (> y2 y1) "s" "n"))
                    (corner xm y2 (if (> y2 y1) "n" "s") "e"))
                  (put x2 y2 ?▸)
                  ;; The label sits above the first leg, cut to the gap so it never runs into a box
                  (when (nth 2 e)
                    (label (truncate-string-to-width (nth 2 e) (max 1 (- x2 x1)))
                           (1+ x1) (1- y1)))))
               (t
                (let* ((x1 (+ ax (/ aw 2))) (y1 (+ ay ah))
                       (x2 (+ bx (/ bw 2))) (y2 (1- by))
                       (ym (/ (+ y1 y2) 2)))
                  (seg x1 y1 x1 ym) (unless (= x1 x2) (seg x1 ym x2 ym)) (seg x2 ym x2 y2)
                  (unless (= x1 x2)
                    (corner x1 ym "n" (if (> x2 x1) "e" "w"))
                    (corner x2 ym (if (> x2 x1) "w" "e") "s"))
                  (put x2 y2 ?▾)
                  ;; Beside the stem of the source, on the row of the arrow's start: off the bar
                  (when (nth 2 e) (label (nth 2 e) (1+ x1) y1)))))))))
      (dolist (n (neomoon-diagram-nodes d))
        (pcase-let* ((`(,x ,y ,bw ,bh) (cdr (assoc (car n) boxes)))
                     (`(,tl ,tr ,bl ,br) (if (eq (nth 2 n) 'box) '(?┌ ?┐ ?└ ?┘) '(?╭ ?╮ ?╰ ?╯))))
          (dotimes (j bh)
            (dotimes (i bw)
              (put (+ x i) (+ y j)
                   (cond ((and (= j 0) (= i 0)) tl) ((and (= j 0) (= i (1- bw))) tr)
                         ((and (= j (1- bh)) (= i 0)) bl) ((and (= j (1- bh)) (= i (1- bw))) br)
                         ((or (= j 0) (= j (1- bh))) ?─) ((or (= i 0) (= i (1- bw))) ?│) (t ?\s)))))
          (label (nth 1 n) (+ x 2) (+ y (/ bh 2))))))
    (if cards (neomoon-diagram--cards d boxes grid)
      (mapconcat (lambda (row) (string-trim-right (concat row))) grid "\n"))))

(defun neomoon-diagram--cards (d boxes grid)
  "The rows of GRID, the text drawing of D with BOXES, with each node a card."
  (let ((rows (mapcar (lambda (row) (propertize (concat row) 'face 'neomoon-diagram-edge))
                      (append grid nil))))
    (dolist (n (neomoon-diagram-nodes d))
      (pcase-let* ((`(,x ,y ,bw ,bh) (cdr (assoc (car n) boxes)))
                   (group (list 'neomoon-diagram (car n)))
                   (wash (widgetry-scene-card-face 'accent t 'plasma group))
                   (body (widgetry-scene-card-body 'accent 'plasma group))
                   (chip (widgetry-scene-chip-string 'accent nil t))
                   (title (concat chip (propertize (concat (nth 1 n) " ") 'face (list 'bold wash)))))
        (dotimes (j bh)
          (let ((row (nth (+ y j) rows)))
            (when row
              (setf (nth (+ y j) rows)
                    (concat (substring row 0 x)
                            (if (= j (/ bh 2))
                                (let ((s (truncate-string-to-width
                                          (concat (if (string-empty-p chip) "  " "") title)
                                          bw nil ?\s)))
                                  (add-face-text-property 0 (length s) body t s)
                                  s)
                              (propertize (make-string bw ?\s)
                                          'face body))
                            (substring row (min (length row) (+ x bw))))))))))
    ;; trimmed only of the spaces after the last card or edge, never of a card's wash
    (mapconcat (lambda (row)
                 (let ((end (length row)))
                   (while (and (> end 0) (eq (aref row (1- end)) ?\s)
                               (eq (get-text-property (1- end) 'face row) 'neomoon-diagram-edge))
                     (setq end (1- end)))
                   (substring row 0 end)))
               rows "\n")))

;;;; Preview

(defun neomoon-diagram--block-at-point ()
  "The source of the ```mermaid block around point."
  (save-excursion
    (let ((here (point)))
      (end-of-line)
      (unless (re-search-backward "^[ \t]*```[ \t]*mermaid[ \t]*$" nil t)
        (user-error "No mermaid block at point"))
      (forward-line 1)
      (let ((start (point)))
        (unless (and (re-search-forward "^[ \t]*```[ \t]*$" nil t) (>= (point) here))
          (user-error "Point is not inside a mermaid block"))
        (buffer-substring-no-properties start (match-beginning 0))))))

;;;###autoload
(defun neomoon-diagram-preview ()
  "Draw the ```mermaid block at point in the side buffer *neomoon-diagram*: cards
of real text in Neomacs, an SVG where images show, else box-drawing text."
  (interactive)
  (let ((d (neomoon-diagram-parse (neomoon-diagram--block-at-point)))
        (buf (get-buffer-create "*neomoon-diagram*")))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (erase-buffer)
        (cond ((widgetry-scene-cards-p) (insert (neomoon-diagram-text d t)))
              ((and (display-graphic-p) (image-type-available-p 'svg))
               (insert-image (svg-image (neomoon-diagram-svg d) :ascent 'center) "[diagram]"))
              (t (insert (neomoon-diagram-text d))))
        (insert "\n")
        (special-mode)))
    (display-buffer-in-side-window buf '((side . right) (window-width . 0.4)))))

(provide 'neomoon-diagram)
;;; neomoon-diagram.el ends here
