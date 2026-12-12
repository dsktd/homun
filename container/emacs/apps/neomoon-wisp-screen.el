;;; neomoon-wisp-screen.el --- Wisps feel the screen: edge friction, ledges, layout and scroll -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: Unlicense

;; Serves MISSION principles 7 (agents present), 9 (light at rest) and 12 (calm).

;;; Commentary:

;; Design.  A wisp lives over the windows, so the windows are its world: their edges are
;; friction, the top of a mode line is a ledge, the cursor is the user's and the text under a
;; resting wisp is what it sits on.  Three behaviours, chosen for value against cost:
;;
;; 1. Edges are friction, not walls (Cal).  A fling (a right-button drag let go,
;;    `neomoon-wisp--release') glides on along its line; each window edge it crosses keeps only
;;    `neomoon-wisp-screen--edge-keep' of the distance still ahead, so it slows into the next
;;    window and stops sooner, and never turns back.  The end stays on the fling's line, so the
;;    shader's one decelerating hop draws it smoothly.  The frame's edges hold it in.
;; 2. Ledges and the cursor.  Where a wisp comes to rest (a fling's end, a drop, the manager's
;;    idle rest) goes through `neomoon-wisp-rest-function': within
;;    `neomoon-wisp-screen--ledge-reach' pixels above a mode line (or on it) the wisp sits on
;;    its top; a rest point on the cursor's line within a few columns of it moves sideways off
;;    it, so a wisp never covers what is being typed.
;; 3. Layout and scroll.  `window-configuration-change-hook' and `window-scroll-functions' only
;;    schedule one look (`neomoon-sched', 0.15 s, one pending at a time) while a wisp is out.
;;    The look compares each window's edges, start and buffer with the last look: a wisp at
;;    rest in a window that was resized keeps its place as a fraction of the window; one in a
;;    window that scrolled is carried with the text (the screen lines between the two starts)
;;    and held inside the window, so text scrolled away leaves it on the ledge or at the top;
;;    one whose window was deleted or switched to another buffer startles: a pulse and a short
;;    springy hop.  A frame resize is left to `neomoon-wisp--resized'.  Wisps in flight (hopped
;;    under a second ago), held, fading, playing, waiting at the cursor, reading or steered by
;;    a recipe or mood are left alone.
;;
;; Cost: no Lisp per frame, no timer of its own; per layout change or scroll burst one walk over
;; the windows (edges, start) and one move per wisp that has to follow; the shader does the
;; motion.  With reduced motion (`neomoon-neomacs-fx' nil) no wisp is out, so nothing runs; calm
;; everyone stops recipes, and a wisp without one follows its window again.
;; `neomoon-wisp-screen' nil turns all three off.
;;
;; Next steps, not built: an idle wisp glances at a streaming transcript, a scrolling buffer or a
;; board row that changed; a busy agent's wisp works over the region its agent edits; a wisp on a
;; header line or a divider walks along it; the pointer's push stops at window walls; a wisp
;; steps off the cursor as point moves into it while typing; a switch in SPC t v.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'neomoon-sched)
(require 'neomoon-wisp)

(defcustom neomoon-wisp-screen t
  "Whether wisps feel the windows: walls, ledges, the cursor, layout and scroll."
  :type 'boolean :group 'neomoon-wisp)

(defconst neomoon-wisp-screen--edge-keep 0.35
  "Fraction of a fling's remaining distance left after it crosses a window edge.")
(defconst neomoon-wisp-screen--ledge-reach 48.0
  "Pixels above a mode line within which a wisp coming to rest sits on it.")
(defconst neomoon-wisp-screen--ledge-lift 4.0 "Pixels above the mode line's top a wisp on it sits.")
(defconst neomoon-wisp-screen--cursor-cols 4 "Columns from the cursor within which a wisp steps off it.")
(defconst neomoon-wisp-screen--off-cursor 6 "Columns a wisp steps sideways off the cursor.")
(defconst neomoon-wisp-screen--startle 18.0 "Pixels of a startled wisp's hop.")
(defconst neomoon-wisp-screen--in-flight 1.0 "Seconds after a hop during which a wisp is not made to follow.")
(defconst neomoon-wisp-screen--far 20000 "Characters of a scroll past which the text is carried off-screen.")
(defvar neomoon-wisp-screen--seen nil
  "The last look at the wisps' frame: (:size (W . H) :wins ALIST), WINDOW -> plist.")

;;; Geometry

(defun neomoon-wisp-screen--inside-p (pos edges)
  "Non-nil when POS (X . Y) is within EDGES (LEFT TOP RIGHT BOTTOM)."
  (and (<= (nth 0 edges) (car pos) (nth 2 edges)) (<= (nth 1 edges) (cdr pos) (nth 3 edges))))

(defun neomoon-wisp-screen--box (win)
  "WIN's geometry: whole and body pixel edges, cursor, start, buffer, sizes."
  (let ((f (window-frame win)))
    (list :edges (window-pixel-edges win) :body (window-inside-pixel-edges win)
          :cursor (ignore-errors (neomoon-wisp--at win (window-point win)))
          :start (window-start win) :buffer (window-buffer win)
          :line (frame-char-height f) :col (frame-char-width f))))

(defun neomoon-wisp-screen--look ()
  "The wisps' frame now: its size and every window's box."
  (list :size (neomoon-wisp--frame-size)
        :wins (mapcar (lambda (w) (cons w (neomoon-wisp-screen--box w))) (neomoon-wisp--windows))))

(defun neomoon-wisp-screen--host (pos wins)
  "The (WINDOW . BOX) of WINS whose edges hold POS, or nil."
  (seq-find (lambda (e) (neomoon-wisp-screen--inside-p pos (plist-get (cdr e) :edges))) wins))

(defun neomoon-wisp-screen--hold (pos edges)
  "POS kept inside EDGES with the wisps' margin (the middle of a narrower one)."
  (let ((m neomoon-wisp--margin))
    (cl-flet ((in (v lo hi) (if (< (- hi lo) (* 2 m)) (/ (+ lo hi) 2.0) (max (+ lo m) (min (- hi m) v)))))
      (cons (in (float (car pos)) (nth 0 edges) (nth 2 edges))
            (in (float (cdr pos)) (nth 1 edges) (nth 3 edges))))))

;;; 1 and 2: walls, ledges, the cursor

(defun neomoon-wisp-screen--ledge (box)
  "The y of the ledge on top of BOX's mode line (its body's bottom)."
  (- (nth 3 (plist-get box :body)) neomoon-wisp-screen--ledge-lift))

(defun neomoon-wisp-screen--settle (pos box)
  "POS at rest in BOX's window: on its ledge when near, off its cursor."
  (let* ((ledge (neomoon-wisp-screen--ledge box))
         (x (float (car pos)))
         (y (if (and (> (cdr pos) (- ledge neomoon-wisp-screen--ledge-reach))
                     (<= (cdr pos) (nth 3 (plist-get box :edges))))
                ledge (float (cdr pos))))
         (cur (plist-get box :cursor))
         (col (or (plist-get box :col) 8)) (line (or (plist-get box :line) 16)))
    (when (and cur (< (abs (- y (cdr cur))) line)
               (< (abs (- x (car cur))) (* neomoon-wisp-screen--cursor-cols col)))
      (let* ((body (plist-get box :body)) (step (* neomoon-wisp-screen--off-cursor col))
             (right (+ (car cur) step)) (left (- (car cur) step)))
        ;; the side it was on, unless that leaves the window
        (setq x (if (or (and (>= x (car cur)) (< right (- (nth 2 body) neomoon-wisp--margin)))
                        (< left (+ (nth 0 body) neomoon-wisp--margin)))
                    right left))))
    (neomoon-wisp-screen--hold (cons x y) (plist-get box :edges))))

(defun neomoon-wisp-screen--crossings (pos dir edges-list)
  "Distances along DIR (unit) from POS at which the line crosses a window edge.
EDGES-LIST holds (LEFT TOP RIGHT BOTTOM) per window; sorted, nearest first."
  (let ((ts nil) (dx (car dir)) (dy (cdr dir)) (x0 (car pos)) (y0 (cdr pos)))
    (dolist (e edges-list)
      (pcase-let ((`(,l ,tp ,r ,b) e))
        (unless (< (abs dx) 1e-9)
          (dolist (x (list l r))
            (let* ((tt (/ (- x x0) dx)) (y (+ y0 (* tt dy))))
              (when (and (> tt 1.0) (<= tp y b)) (push tt ts)))))
        (unless (< (abs dy) 1e-9)
          (dolist (y (list tp b))
            (let* ((tt (/ (- y y0) dy)) (x (+ x0 (* tt dx))))
              (when (and (> tt 1.0) (<= l x r)) (push tt ts)))))))
    ;; a shared edge of two windows is one crossing
    (let (out) (dolist (tt (sort ts #'<)) (unless (and out (< (- tt (car out)) 2.0)) (push tt out)))
         (nreverse out))))

(defun neomoon-wisp-screen--glide (pos vel edges-list)
  "Where a fling from POS at VEL stops when window edges are friction.
The free distance is friction's (as `neomoon-wisp--rest-point'); past each
edge in EDGES-LIST only `neomoon-wisp-screen--edge-keep' of what is left
remains.  The point is on the fling's line, held inside the frame."
  (let* ((sp (sqrt (+ (* (car vel) (car vel)) (* (cdr vel) (cdr vel)))))
         (d (/ (max 0.0 (- sp neomoon-wisp--fling-stop)) neomoon-wisp--friction)))
    (if (< sp 1e-6) (cons (float (car pos)) (float (cdr pos)))
      (let ((dir (cons (/ (car vel) sp) (/ (cdr vel) sp))) (at 0.0) (left d))
        (cl-loop for tt in (neomoon-wisp-screen--crossings pos dir edges-list)
                 while (< tt (+ at left))
                 do (setq left (* (- (+ at left) tt) neomoon-wisp-screen--edge-keep) at tt))
        (pcase-let ((`(,fw . ,fh) (neomoon-wisp--frame-size)))
          (neomoon-wisp-screen--hold (cons (+ (car pos) (* (car dir) (+ at left)))
                                           (+ (cdr pos) (* (cdr dir) (+ at left))))
                                     (list 0 0 fw fh)))))))

(defun neomoon-wisp-screen-rest (_w pos vel)
  "Where a wisp comes to rest from POS (flung at VEL, or nil).
A fling glides through window edges as friction (`neomoon-wisp-screen--glide'),
then settles in the window it ends over.  The value of
`neomoon-wisp-rest-function'; nil (the default rest) over no window or with
`neomoon-wisp-screen' off."
  (when neomoon-wisp-screen
    (let* ((wins (plist-get (neomoon-wisp-screen--look) :wins))
           (end (if vel (neomoon-wisp-screen--glide
                         pos vel (mapcar (lambda (e) (plist-get (cdr e) :edges)) wins))
                  pos)))
      (when-let* ((host (neomoon-wisp-screen--host end wins)))
        (neomoon-wisp-screen--settle end (cdr host))))))

;;; 3: layout and scroll

(defun neomoon-wisp-screen--lines (win s0 s1)
  "Screen lines the text of WIN moved up when its start went from S0 to S1."
  (with-current-buffer (window-buffer win)
    (let ((a (min s0 s1 (point-max))) (b (min (max s0 s1) (point-max))))
      (* (if (> s1 s0) 1 -1)
         (if (> (- b a) neomoon-wisp-screen--far) 1000
           (count-screen-lines a b nil win))))))

(defun neomoon-wisp-screen--refit (pos old new)
  "POS at the same fraction of the edges NEW as it had of OLD."
  (cl-flet ((at (v lo0 hi0 lo1 hi1)
              (if (<= hi0 lo0) (/ (+ lo1 hi1) 2.0)
                (+ lo1 (* (/ (- v lo0) (float (- hi0 lo0))) (- hi1 lo1))))))
    (cons (at (car pos) (nth 0 old) (nth 2 old) (nth 0 new) (nth 2 new))
          (at (cdr pos) (nth 1 old) (nth 3 old) (nth 1 new) (nth 3 new)))))

(defun neomoon-wisp-screen--startled (pos box)
  "A startled hop from POS in the window of BOX: a little up, or down at its top."
  (let* ((p (neomoon-wisp-screen--hold pos (plist-get box :edges)))
         (up (- (cdr p) neomoon-wisp-screen--startle)))
    (neomoon-wisp-screen--hold
     (cons (car p) (if (> up (+ (nth 1 (plist-get box :edges)) neomoon-wisp--margin)) up
                     (+ (cdr p) neomoon-wisp-screen--startle)))
     (plist-get box :edges))))

(defun neomoon-wisp-screen--follow-spot (pos old new &optional lines)
  "Where a wisp at rest at POS goes after the windows went from OLD to NEW.
OLD and NEW are alists WINDOW -> box (`neomoon-wisp-screen--box'); LINES is
the function (WINDOW S0 S1) counting a scroll, `neomoon-wisp-screen--lines'
by default.  Returns (SPOT . HOW), HOW `startle' or `carry', or nil when it
stays."
  (when-let* ((o (neomoon-wisp-screen--host pos old)))
    (let* ((win (car o)) (ob (cdr o)) (nb (cdr (assq win new))))
      (cond
       ((null nb)                       ; its window was deleted: whoever took the place
        (when-let* ((host (or (neomoon-wisp-screen--host pos new) (car new))))
          (cons (neomoon-wisp-screen--startled pos (cdr host)) 'startle)))
       ((not (eq (plist-get ob :buffer) (plist-get nb :buffer)))
        (cons (neomoon-wisp-screen--startled pos nb) 'startle))
       (t
        (let* ((p (if (equal (plist-get ob :edges) (plist-get nb :edges)) pos
                    (neomoon-wisp-screen--refit pos (plist-get ob :edges) (plist-get nb :edges))))
               ;; over the text, not on the ledge: the text carries it
               (text (< (cdr pos) (- (neomoon-wisp-screen--ledge ob) 1)))
               (n (if (and text (not (eql (plist-get ob :start) (plist-get nb :start))))
                      (funcall (or lines #'neomoon-wisp-screen--lines)
                               win (plist-get ob :start) (plist-get nb :start))
                    0))
               (q (if (zerop n) (cons (float (car p)) (float (cdr p)))
                    (let ((body (plist-get nb :body)))
                      (cons (float (car p))
                            (max (+ (nth 1 body) neomoon-wisp--margin)
                                 (min (neomoon-wisp-screen--ledge nb)
                                      (- (cdr p) (* n (or (plist-get nb :line) 16))))))))))
          (unless (< (neomoon-wisp--gap q pos) 2.0)
            (cons (neomoon-wisp-screen--hold q (plist-get nb :edges)) 'carry))))))))

(defun neomoon-wisp-screen--free-p (w now)
  "Non-nil when wisp W, at shader time NOW, may be made to follow its window."
  (and (not neomoon-wisp--play)
       (not (seq-some (lambda (k) (plist-get w k)) '(:fade :pos :persona :ask :reading :play)))
       (not (and neomoon-wisp--held (equal (plist-get w :id) neomoon-wisp--manager-id)))
       (plist-get w :to)
       (> (- now (or (plist-get w :hop) 0)) neomoon-wisp-screen--in-flight)))

(defun neomoon-wisp-screen--follow ()
  "The layout settled or a window scrolled: each wisp at rest follows its window."
  (let ((old neomoon-wisp-screen--seen)
        (new (neomoon-wisp-screen--look))
        (now (neomoon-wisp--now)))
    (setq neomoon-wisp-screen--seen new)
    (when (and old neomoon-wisp-screen (equal (plist-get old :size) (plist-get new :size)))
      (dolist (w neomoon-wisp--wisps)
        (when-let* (((neomoon-wisp-screen--free-p w now))
                    (go (neomoon-wisp-screen--follow-spot
                         (plist-get w :to) (plist-get old :wins) (plist-get new :wins))))
          (let ((resting (plist-get w :resting)) (mv (or (plist-get w :mv) 0))
                (startle (eq (cdr go) 'startle)))
            (when startle (plist-put w :pulse now))
            (neomoon-wisp--because (if startle 'layout 'scroll)
                (if startle "its window went away or changed buffer: startled"
                  "carried with its window's text or size")
              (neomoon-wisp--move w (cons (round (caar go)) (round (cdar go)))
                                  (and startle (memql mv '(0 7)) 7)))
            (plist-put w :resting resting)))))))

(defun neomoon-wisp-screen--changed (&rest _)
  "A window's layout or start changed: look when settled, while a wisp is out."
  (if (not (and neomoon-wisp-screen neomoon-wisp--wisps))
      (setq neomoon-wisp-screen--seen nil)
    (if neomoon-wisp-screen--seen
        (neomoon-sched-after-idle 0 #'neomoon-wisp-screen--follow 'wisp-screen :wait 0.15 :always t)
      ;; the first look: nothing to compare with yet
      (setq neomoon-wisp-screen--seen (neomoon-wisp-screen--look)))))

(defun neomoon-wisp-screen--rest-and-look (w pos vel)
  "`neomoon-wisp-screen-rest', and remember the windows for the next change."
  (prog1 (neomoon-wisp-screen-rest w pos vel)
    (when neomoon-wisp-screen (setq neomoon-wisp-screen--seen (neomoon-wisp-screen--look)))))

(setq neomoon-wisp-rest-function #'neomoon-wisp-screen--rest-and-look)
(add-hook 'window-configuration-change-hook #'neomoon-wisp-screen--changed)
(add-hook 'window-scroll-functions #'neomoon-wisp-screen--changed)

(provide 'neomoon-wisp-screen)
;;; neomoon-wisp-screen.el ends here
