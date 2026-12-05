;;; neomoon-stage-anim.el --- Tweens of animate ops, driven by neomoon-clock -*- lexical-binding: t -*-

;; A patch op {"path":"/g/nodes/mgr/x","animate":{"to":N,"ms":400,"ease":"out"}} stores `to' at
;; once (the scene is always the truth), and also starts a tween: until it ends, the Stage
;; draws `neomoon-stage-anim-view' of the scene, its animated numbers part-way from the old
;; value.  One `neomoon-clock' client advances every tween; a snapping frame (the clock over
;; budget) ends them all.  A non-number, a missing old value and a stepper's `current' (an index) just snap.

;;; Code:

(require 'homun-obsolete)

(require 'cl-lib)
(require 'neomoon-clock)
(require 'neomoon-expr)
(require 'neomoon-stage-store)

(defvar neomoon-stage-anim--tweens nil
  "Alist of scene id to its tweens, each (PATH FROM TO START SECONDS EASE).")

(defun neomoon-stage-anim--ease (name x)
  "X in 0..1 eased by NAME: linear in out inout (default inout)."
  (pcase name
    ("linear" x) ("in" (* x x)) ("out" (- 1 (* (- 1 x) (- 1 x))))
    (_ (neomoon-expr--ease x))))

(defun neomoon-stage-anim--cell (root path)
  "The alist cell holding the value at PATH (/node/field or /node/list/item/field)
of ROOT."
  (let* ((segs (split-string (substring path 1) "/")) (hit (neomoon-stage--find root (car segs))))
    (when-let* ((node (car hit)))
      (pcase (length segs)
        (2 (assq (intern (cadr segs)) node))
        (4 (when-let* ((item (cl-find-if (lambda (x) (and (neomoon-stage--obj-p x) (equal (alist-get 'id x) (nth 2 segs))))
                                         (alist-get (intern (nth 1 segs)) node))))
             (assq (intern (nth 3 segs)) item)))))))

(defun neomoon-stage-anim-start (id old-root ops)
  "Start a tween for each animate op of OPS (applied to OLD-ROOT) of scene ID that
can tween."
  (dolist (op ops)
    (let ((a (alist-get 'animate op)) (path (alist-get 'path op)))
      (when (and a (stringp path) (numberp (alist-get 'ms a)) (> (alist-get 'ms a) 0)
                 (numberp (alist-get 'to a)) (not (string-suffix-p "/current" path)))
        (let ((from (cdr (ignore-errors (neomoon-stage-anim--cell old-root path)))))
          (when (numberp from)
            (setf (alist-get id neomoon-stage-anim--tweens nil nil #'equal)
                  (cons (list path from (alist-get 'to a) (funcall neomoon-clock-time-function)
                              (/ (alist-get 'ms a) 1000.0) (alist-get 'ease a))
                        (cl-remove path (alist-get id neomoon-stage-anim--tweens nil nil #'equal)
                                   :key #'car :test #'equal)))
            (neomoon-clock-register "stage-anim" #'neomoon-stage-anim--tick 0.05)))))))

(defun neomoon-stage-anim--value (tw now)
  (pcase-let ((`(,_ ,from ,to ,start ,secs ,ease) tw))
    (let ((x (min 1.0 (/ (- now start) secs))))
      (+ from (* (- to from) (neomoon-stage-anim--ease ease x))))))

(defun neomoon-stage-anim-active-p (id)
  "Non-nil while scene ID has a tween."
  (and (alist-get id neomoon-stage-anim--tweens nil nil #'equal) t))

(defun neomoon-stage-anim-view (id root)
  "ROOT, or a copy of it with the animated numbers of scene ID at their current
value."
  (if-let* ((tws (alist-get id neomoon-stage-anim--tweens nil nil #'equal)))
      (let ((copy (copy-tree root)) (now (funcall neomoon-clock-time-function)))
        (dolist (tw tws copy)
          (when-let* ((cell (neomoon-stage-anim--cell copy (car tw))))
            (setcdr cell (neomoon-stage-anim--value tw now)))))
    root))

(defun neomoon-stage-anim--tick (snap)
  "The clock client: redraw the scenes with tweens; end the finished ones (all when
SNAP)."
  (let ((now (funcall neomoon-clock-time-function)) (any nil) (old neomoon-stage-anim--tweens))
    (setq neomoon-stage-anim--tweens nil)
    (pcase-dolist (`(,id . ,tws) old)
      (let ((live (and (not snap) (cl-remove-if (lambda (tw) (>= (- now (nth 3 tw)) (nth 4 tw))) tws))))
        (when live (push (cons id live) neomoon-stage-anim--tweens) (setq any t))
        (when-let* ((s (gethash id neomoon-stage-scenes))) (neomoon-stage-render s))))
    any))

(provide 'neomoon-stage-anim)
;;; neomoon-stage-anim.el ends here
