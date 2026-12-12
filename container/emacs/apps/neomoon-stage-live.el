;;; neomoon-stage-live.el --- Live rows and sparklines under a scene, on neomoon-clock -*- lexical-binding: t -*-

;; Under a scene of `neomoon-stage-live-scenes' (first "work-map") the Stage draws a strip of
;; sparklines.  The rows themselves belong to the scene's own list (the Items of
;; neomoon-stage-rows.el), which draws each through `neomoon-stage-live-draw-row': one row per task,
;; with the live decorations in its spans.
;; A row is one line of text whose three spans (spinner or mark, elapsed time, progress bar)
;; have a fixed width, so the clock replaces just that span: O(changed) per frame.  A new row
;; slides and fades in over `neomoon-stage-live-fade' seconds (face blending), a row that ended
;; flashes its check mark for `neomoon-stage-live-flash' seconds, then settles and leaves the
;; active list.  Every span is a pure function of the time, so a hidden stage needs no catching
;; up: the clock pauses with the window and the next frame draws the right state.
;; Sparklines (5h budget, agent slots in use, freeze stalls) are SVG bars on a graphic frame
;; with the glyphs ▁▂▃▅▇ as their text; their data refreshes every 30 s in an idle timer.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'color)
(require 'svg)
(require 'neomoon-clock)
(require 'neomoon-sched)
(require 'widgetry-core)
(require 'widgetry-scene)
(declare-function neomacs-surface-set-uniform "neomacs-surface")
(declare-function neomoon-stage-palette "neomoon-stage")
(declare-function neomoon-stage-scene-id "neomoon-stage-store")

(defvar neomoon-stage-live-fade 0.2 "Seconds a new row takes to slide and fade in.")
(defvar neomoon-stage-live-flash 1.0 "Seconds a finished row flashes its check mark.")
(defvar neomoon-stage-live-spark-refresh 30 "Seconds between reads of the sparkline data.")
(defvar neomoon-stage-live-spark-points 16 "Glyphs (bars) of a sparkline.")
(defvar neomoon-stage-live-scenes nil "Ids of the scenes that get the sparkline strip.")
(defvar neomoon-stage-live-spark-sources nil
  "List of (KEY LABEL FUNCTION); FUNCTION returns (VALUES MAX SUFFIX) of a
sparkline, or nil.")

(defface neomoon-stage-live-spin '((t (:inherit font-lock-keyword-face))) "The spinner of a running row." :group 'neomoon-layout)
(defface neomoon-stage-live-flash '((t (:inherit success :weight bold :inverse-video t))) "A check mark just made." :group 'neomoon-layout)

(cl-defstruct (neomoon-stage-live-row (:constructor neomoon-stage-live-row--make) (:copier nil))
  id label state start end progress born
  beg-spin beg-time beg-bar fade-ov (fade -1) (shown (vector nil nil nil)))

(defvar-local neomoon-stage-live--rows nil "Hash of row id to its `neomoon-stage-live-row'.")
(defvar-local neomoon-stage-live--active nil "The rows that still animate.")
(defvar-local neomoon-stage-live--sparks nil "List of (KEY MARKER LENGTH LAST) of the sparklines drawn.")
(defvar neomoon-stage-live--buffers nil "Buffers that hold a strip.")
(defvar neomoon-stage-live--spark-at 0)
(defvar neomoon-stage-live--spark-cache nil "Alist of key to (VALUES MAX SUFFIX).")

;;; Pure pieces

(defun neomoon-stage-live-spinner (now)
  "The `widgetry-spinner-frames' frame at time NOW."
  (aref widgetry-spinner-frames
        (mod (floor now widgetry-spinner-interval) (length widgetry-spinner-frames))))

(defun neomoon-stage-live-elapsed (secs)
  "SECS as 1m 23s, 4s or 2h 05m, six columns wide."
  (format "%6s" (neomoon-work-duration secs)))

(defun neomoon-stage-live-bar (frac)
  "A ten-cell bar and a percentage of FRAC (15 columns), or blanks when FRAC is
nil."
  (if (not (numberp frac)) (make-string 15 ?\s)
    (let* ((f (max 0.0 (min 1.0 frac))) (n (round (* 10 f))))
      (format "%s%s %3d%%" (make-string n ?█) (make-string (- 10 n) ?░) (round (* 100 f))))))

(defun neomoon-stage-live-glyphs (values max)
  "VALUES as glyphs of ▁▂▃▅▇ scaled to MAX (a space for nil)."
  (concat (mapcar (lambda (v) (if v (aref "▁▂▃▅▇" (round (* 4 (min 1.0 (/ (float v) (max max 1e-9)))))) ?\s))
                  values)))

(defun neomoon-stage-live--blend (a b x)
  "The colour X of the way from colour A to B as #rrggbb, or nil when a name is
unknown."
  (let ((ca (color-name-to-rgb a)) (cb (color-name-to-rgb b)))
    (when (and ca cb)
      (apply #'color-rgb-to-hex (append (cl-mapcar (lambda (p q) (+ p (* x (- q p)))) ca cb) '(2))))))

(defun neomoon-stage-live--mark (st now)
  "The one-column mark of the row ST at NOW: (STRING . FACE)."
  (pcase (neomoon-stage-live-row-state st)
    ("running" (cons (neomoon-stage-live-spinner now) 'neomoon-stage-live-spin))
    ("wait" (cons "…" 'warning))
    ("failed" (cons "✗" 'error))
    ("done" (cons "✓" (if (< (- now (or (neomoon-stage-live-row-end st) 0)) neomoon-stage-live-flash)
                          'neomoon-stage-live-flash 'success)))
    (_ (cons "○" 'shadow))))

(defun neomoon-stage-live--view (st now)
  "What the spans of ST show at NOW: [MARK TIME BAR], propertized strings of fixed
width."
  (let* ((mark (neomoon-stage-live--mark st now)) (start (neomoon-stage-live-row-start st))
         (end (or (neomoon-stage-live-row-end st) now)) (state (neomoon-stage-live-row-state st)))
    (vector (propertize (car mark) 'face (cdr mark))
            (if (and start (member state '("running" "done" "failed")))
                (neomoon-stage-live-elapsed (- end start)) (make-string 6 ?\s))
            (neomoon-stage-live-bar (if (equal state "done") (or (neomoon-stage-live-row-progress st) 1.0)
                                    (neomoon-stage-live-row-progress st))))))

;;; Spans

(defun neomoon-stage-live--put (marker len string)
  "Replace LEN characters at MARKER with STRING (the same width) without marking
the buffer modified."
  (with-silent-modifications
    (save-excursion
      (goto-char marker) (insert string) (delete-region (point) (+ (point) len)))))

(defun neomoon-stage-live--fade-step (st now)
  "The fade step 0..6 of ST at NOW (6 is settled)."
  (min 6 (floor (* 6 (/ (- now (neomoon-stage-live-row-born st)) neomoon-stage-live-fade)))))

(defun neomoon-stage-live--fade (st step)
  "Put the slide and fade of STEP on the overlay of ST; end it at 6."
  (let ((ov (neomoon-stage-live-row-fade-ov st)))
    (if (>= step 6)
        (when ov (delete-overlay ov) (setf (neomoon-stage-live-row-fade-ov st) nil))
      (when ov
        (let* ((x (/ step 6.0))
               (c (neomoon-stage-live--blend (face-background 'default nil t) (face-foreground 'default nil t) x)))
          (overlay-put ov 'face (if c `(:foreground ,c) (if (< x 0.5) 'shadow 'default)))
          (overlay-put ov 'before-string
                       (propertize " " 'display `(space :width ,(round (* 3 (- 1 x)))))))))
    (setf (neomoon-stage-live-row-fade st) step)))

(defun neomoon-stage-live--step (st now snap)
  "Bring the spans of ST up to NOW.  Non-nil while ST goes on animating.  SNAP ends
fades and flashes."
  (let ((view (neomoon-stage-live--view st now)) (shown (neomoon-stage-live-row-shown st))
        (begs (list (neomoon-stage-live-row-beg-spin st) (neomoon-stage-live-row-beg-time st)
                    (neomoon-stage-live-row-beg-bar st)))
        (lens (quote (1 6 15))) (step (if snap 6 (neomoon-stage-live--fade-step st now))))
    (dotimes (i 3)
      (unless (equal-including-properties (aref view i) (aref shown i))
        (neomoon-stage-live--put (nth i begs) (nth i lens) (aref view i))
        (aset shown i (aref view i))))
    (unless (= step (neomoon-stage-live-row-fade st)) (neomoon-stage-live--fade st step))
    (or (equal (neomoon-stage-live-row-state st) "running") (< step 6)
        (and (equal (neomoon-stage-live-row-state st) "done") (not snap)
             (< (- now (or (neomoon-stage-live-row-end st) 0)) (+ neomoon-stage-live-flash 0.1))))))

;;; Rows and sparklines in the buffer

(defun neomoon-stage-live--sync-row (spec now)
  "The row of SPEC (ID LABEL STATE START PROGRESS): made if new, ended-at stamped
on a change to done."
  (pcase-let* ((`(,id ,label ,state ,start ,progress) spec)
               (st (or (gethash id neomoon-stage-live--rows)
                       (puthash id (neomoon-stage-live-row--make :id id :born now :state state) neomoon-stage-live--rows))))
    (when (and (equal state "done") (not (equal (neomoon-stage-live-row-state st) "done")))
      (setf (neomoon-stage-live-row-end st) now))
    (when (and (equal state "done") (null (neomoon-stage-live-row-end st)))
      (setf (neomoon-stage-live-row-end st) (- now neomoon-stage-live-flash 1)))
    (setf (neomoon-stage-live-row-state st) state (neomoon-stage-live-row-label st) label
          (neomoon-stage-live-row-progress st) progress
          (neomoon-stage-live-row-start st) (or start (neomoon-stage-live-row-start st)
                                              (and (equal state "running") now)))
    st))

(defun neomoon-stage-live--release (st)
  "Free the overlay and markers of the last drawing of ST: a render erased their
text."
  (when-let* ((ov (neomoon-stage-live-row-fade-ov st))) (delete-overlay ov))
  (dolist (m (list (neomoon-stage-live-row-beg-spin st) (neomoon-stage-live-row-beg-time st)
                   (neomoon-stage-live-row-beg-bar st)))
    (when (markerp m) (set-marker m nil))))

(defun neomoon-stage-live--ensure ()
  "Make the row table of this buffer and register it with the clock."
  (unless neomoon-stage-live--rows (setq neomoon-stage-live--rows (make-hash-table :test #'equal)))
  (cl-pushnew (current-buffer) neomoon-stage-live--buffers)
  (unless (assq 'stage-live neomoon-clock--clients) (neomoon-clock-register 'stage-live #'neomoon-stage-live--tick 0.1))
  (neomoon-clock-dirty 'stage-live))

(defun neomoon-stage-live-draw-row (spec)
  "Insert the line of SPEC (ID LABEL STATE START PROGRESS) at point, without its
newline.
The line is the mark (spinner), the label, the elapsed time and the progress
bar, the decorations in spans the clock redraws in place.  Returns the start of
the line."
  (neomoon-stage-live--ensure)
  (let* ((now (funcall neomoon-clock-time-function)) (st (neomoon-stage-live--sync-row spec now))
         (view (neomoon-stage-live--view st now)) (line (point)))
    (neomoon-stage-live--release st)
    (insert " ")
    (setf (neomoon-stage-live-row-beg-spin st) (copy-marker (point)))
    (insert (aref view 0) " " (or (neomoon-stage-live-row-label st) "") " ")
    (setf (neomoon-stage-live-row-beg-time st) (copy-marker (point)))
    (insert (aref view 1) " ")
    (setf (neomoon-stage-live-row-beg-bar st) (copy-marker (point)))
    (insert (aref view 2))
    (setf (neomoon-stage-live-row-shown st) view (neomoon-stage-live-row-fade st) -1
          (neomoon-stage-live-row-fade-ov st) (make-overlay line (point)))
    (cl-pushnew st neomoon-stage-live--active)
    line))

(defun neomoon-stage-live-prune (ids)
  "Forget the rows whose id is not in IDS, after a render drew the rest."
  (maphash (lambda (id st)
             (unless (member id ids)
               (when-let* ((ov (neomoon-stage-live-row-fade-ov st))) (delete-overlay ov))
               (remhash id neomoon-stage-live--rows)))
           neomoon-stage-live--rows)
  (setq neomoon-stage-live--active
        (cl-delete-if-not (lambda (st) (eq st (gethash (neomoon-stage-live-row-id st) neomoon-stage-live--rows)))
                          neomoon-stage-live--active)))

(defvar neomoon-stage-live--surfaces (make-hash-table :test #'equal)
  "(SPARK COUNT WIDTH HEIGHT) to (NODE . SURFACE): one scene bars shader surface a
sparkline and size; a new value only sets its uniforms.")

(defun neomoon-stage-live--spark-surface (values max spark)
  "The display of VALUES of the sparkline SPARK as a scene bars shader surface,
made once per size and then updated in place; nil when it fails (an error
warning, the glyphs stay)."
  (let* ((n (length values)) (w (* n (frame-char-width))) (h (frame-char-height))
         (key (list spark n w h)) (hit (gethash key neomoon-stage-live--surfaces))
         (node (car (widgetry-scene-parse
                     `(scene (bars :width ,(max 2 (min 24 n)) :max ,(float (max max 1e-9))
                                   :values ,(mapcar (lambda (v) (min (float (max max 1e-9)) (max 0.0 (float (or v 0)))))
                                                    (last values 24))))))))
    (if hit
        (pcase-dolist (`(,name . ,value) (widgetry-scene--slots node))
          (neomacs-surface-set-uniform (cdr hit) name value))
      (setq hit (cons node (condition-case err (widgetry-scene--surface node w h)
                             (error (display-warning 'widgetry-scene
                                                     (format "The live strip's bars shader failed, showing glyphs: %S" err)
                                                     :error)
                                    nil))))
      (puthash key hit neomoon-stage-live--surfaces))
    (when (cdr hit)
      (neomacs-surface-set-uniform (cdr hit) 'p (widgetry-scene--p node))
      `(surface :id ,(cdr hit) :width ,w :height ,h))))

(defun neomoon-stage-live--spark-image (values max &optional key)
  "A picture of bars for VALUES of the sparkline KEY: a shader surface in Neomacs,
else an SVG; nil on a text frame."
  (if (eq (widgetry-scene-backend-for) 'gpu)
      (neomoon-stage-live--spark-surface values max key)
   (when (and (widgetry-graphic-p) (require 'neomoon-stage nil t))
    (let* ((cw (frame-char-width)) (h (frame-char-height)) (svg (svg-create (* cw (length values)) h))
           (fill (alist-get 'accent (neomoon-stage-palette))))
      (cl-loop for v in values for i from 0 when v
               do (let ((bh (max 1 (round (* h (min 1.0 (/ (float v) (max max 1e-9))))))))
                    (svg-rectangle svg (* i cw) (- h bh) (max 1 (- cw 1)) bh :fill fill)))
      (svg-image svg :ascent 'center)))))

(defun neomoon-stage-live--spark-string (data &optional key)
  "The fixed-width span for DATA (VALUES MAX SUFFIX) of the sparkline KEY: bars,
a space, the suffix.  The bars are a picture on graphics, else glyphs."
  (pcase-let* ((`(,values ,max ,suffix) data) (n neomoon-stage-live-spark-points)
               (values (append (make-list (max 0 (- n (length values))) nil) (last values n)))
               (glyphs (neomoon-stage-live-glyphs values max))
               (image (neomoon-stage-live--spark-image values max key)))
    (concat (if image (propertize glyphs 'display image 'rear-nonsticky t) glyphs)
            (format " %-5s" (or suffix "")))))

(defun neomoon-stage-live--insert-spark (key label)
  (let* ((data (alist-get key neomoon-stage-live--spark-cache)) (str (neomoon-stage-live--spark-string (or data '(nil 1 nil)) key)))
    (insert "  " (format "%-10s" label))
    (push (list key (copy-marker (point)) (length str) str) neomoon-stage-live--sparks)
    (insert str "\n")))

(defun neomoon-stage-live--insert-sparks ()
  (dolist (sp neomoon-stage-live--sparks) (set-marker (nth 1 sp) nil))
  (setq neomoon-stage-live--sparks nil)
  (pcase-dolist (`(,key ,label ,_) neomoon-stage-live-spark-sources)
    (neomoon-stage-live--insert-spark key label)))

(defun neomoon-stage-live-insert (s)
  "Hook of `neomoon-stage-render-functions'.
Draw the sparklines of the scene S at the end of the buffer."
  (when (member (neomoon-stage-scene-id s) neomoon-stage-live-scenes)
    (neomoon-stage-live--ensure)
    (goto-char (point-max))
    (insert "\n")
    (neomoon-stage-live--insert-sparks)))

;;; The clock

(defvar neomoon-stage-live-visible-function
  (lambda (buf) (when-let* ((w (get-buffer-window buf t))) (frame-visible-p (window-frame w))))
  "Non-nil for a strip buffer a visible window shows.")

(defun neomoon-stage-live--visible-p (buf) (funcall neomoon-stage-live-visible-function buf))

(defun neomoon-stage-live--refresh-sparks ()
  "Read the sparkline data and redraw the spans whose data changed, in the visible
strips."
  (setq neomoon-stage-live--spark-cache
        (mapcar (lambda (src) (cons (car src) (ignore-errors (funcall (nth 2 src))))) neomoon-stage-live-spark-sources))
  (dolist (buf neomoon-stage-live--buffers)
    (when (and (buffer-live-p buf) (neomoon-stage-live--visible-p buf))
      (with-current-buffer buf
        (dolist (sp neomoon-stage-live--sparks)
          (pcase-let* ((`(,key ,marker ,len ,_) sp)
                       (str (neomoon-stage-live--spark-string (or (alist-get key neomoon-stage-live--spark-cache) '(nil 1 nil)) key)))
            (unless (or (not (marker-position marker)) (equal-including-properties str (nth 3 sp)))
              (neomoon-stage-live--put marker len str)
              (setf (nth 3 sp) str))))))))

(defun neomoon-stage-live--tick (snap)
  "The clock client: step the rows of each visible strip that still animate.
Non-nil while one does; nil when none is visible, so the clock pauses."
  (let ((now (funcall neomoon-clock-time-function)) (any nil))
    (setq neomoon-stage-live--buffers (cl-delete-if-not #'buffer-live-p neomoon-stage-live--buffers))
    (when (> (- now neomoon-stage-live--spark-at) neomoon-stage-live-spark-refresh)
      (setq neomoon-stage-live--spark-at now)
      (neomoon-sched-after-idle 0.05 #'neomoon-stage-live--refresh-sparks 'stage-live-sparks))
    (dolist (buf neomoon-stage-live--buffers)
      (when (neomoon-stage-live--visible-p buf)
        (with-current-buffer buf
          (setq neomoon-stage-live--active
                (cl-delete-if-not (lambda (st) (neomoon-stage-live--step st now snap)) neomoon-stage-live--active))
          (when neomoon-stage-live--active (setq any t)))))
    any))

(defun neomoon-stage-live--wake (&rest _)
  "Window change hook: a strip that became visible gets a frame."
  (when (and neomoon-stage-live--buffers (assq 'stage-live neomoon-clock--clients))
    (neomoon-clock-dirty 'stage-live)))

(add-hook 'window-configuration-change-hook #'neomoon-stage-live--wake)

;;; Sources: the work-map

(defvar neomoon-stage-live--work-rows nil "Rows of the work-map from its last sync.")
(defvar neomoon-stage-live--slots nil "Newest-last counts of running rows, one per sync.")
(declare-function claude-agent--select "claude-agent")
(declare-function neomoon-freeze-watch--read "neomoon-freeze-watch")

(defun neomoon-stage-live-work-refresh (items)
  "Note ITEMS, the (ID LABEL STATE) of the map: a changed set of unfinished rows
adds a point to the slots history."
  (let ((rows (cl-loop for (id label state) in items
                       unless (member state '("todo" "done")) collect (list id label state))))
    (unless (equal rows neomoon-stage-live--work-rows)
      (setq neomoon-stage-live--work-rows rows
            neomoon-stage-live--slots
            (last (append neomoon-stage-live--slots
                          (list (cl-count "running" rows :key #'caddr :test #'equal)))
                  neomoon-stage-live-spark-points)))))

(defun neomoon-stage-live--budget ()
  "(VALUES MAX SUFFIX) of the live 5h plan usage over the newest samples (usage-db)."
  (let ((rows (claude-agent--select
               "select five_hour_used from samples where five_hour_used is not null and five_hour_resets_at > strftime('%s','now') order by ts desc limit 16")))
    (when rows (let ((v (nreverse (mapcar #'car rows)))) (list v 100.0 (format "%d%%" (round (car (last v)))))))))

(defun neomoon-stage-live--slots-data ()
  (list neomoon-stage-live--slots (max 4 (apply #'max 0 neomoon-stage-live--slots))
        (format "%d" (or (car (last neomoon-stage-live--slots)) 0))))

(defun neomoon-stage-live--stalls ()
  "(VALUES MAX SUFFIX): freeze stalls per four minutes over the last hour, from the
freeze watch."
  (when (require 'neomoon-freeze-watch nil t)
    (let* ((now (float-time)) (buckets (make-list 15 0)))
      (dolist (e (neomoon-freeze-watch--read))
        (let ((i (floor (- 14 (/ (- now (plist-get e :time)) 240)))))
          (when (<= 0 i 14) (cl-incf (nth i buckets)))))
      (list buckets (max 3 (apply #'max buckets)) (format "%d" (apply #'+ buckets))))))

(setq neomoon-stage-live-scenes '("work-map")
      neomoon-stage-live-spark-sources '((budget "5h budget" neomoon-stage-live--budget)
                                       (slots "slots" neomoon-stage-live--slots-data)
                                       (stalls "stalls 1h" neomoon-stage-live--stalls)))

;; Drop every advice an earlier load put on the sync, whatever its function object
(advice-mapc (lambda (f _) (advice-remove 'neomoon-stage-work-sync f)) 'neomoon-stage-work-sync)
(add-hook 'neomoon-stage-render-functions #'neomoon-stage-live-insert)

(require 'neomoon-structs)
(defun neomoon-stage-live--struct-changed (name)
  "Forget the rows of older shape in every buffer when struct NAME changed."
  (when (eq name 'neomoon-stage-live-row)
    (dolist (buf (buffer-list))
      (with-current-buffer buf
        (setq neomoon-stage-live--rows nil neomoon-stage-live--active nil)))))
(add-hook 'neomoon-struct-changed-functions #'neomoon-stage-live--struct-changed)

(provide 'neomoon-stage-live)
;;; neomoon-stage-live.el ends here
