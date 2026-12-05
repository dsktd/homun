;;; neomoon-progress-timeline.el --- Milestones on a time axis, drawn with svg.el -*- lexical-binding: t -*-

;; `M-x neomoon-progress-timeline' draws the milestones of `neomoon-progress-timeline-file'
;; (the list `neomoon-progress' reads, plus optional :start and :end ISO dates) as one row
;; each on a time axis to scale: a bar from start to end, a diamond for a single-day
;; milestone, a hollow diamond at the right edge for an undated one, week ticks, and
;; today as a dashed accent line.  Green is done, amber doing, the plain foreground todo.
;;
;; One SVG as wide as the window, cut into one slice per row; each row is a neomoon-view
;; node whose text is the milestone's name and dates (searchable, and the whole view
;; without images).  A click only moves point; RET opens the row's :file.  It redraws
;; only when the file or the window's pixel width changes.

;;; Code:

(require 'homun-obsolete)
(require 'neomoon-paths)

(require 'cl-lib)
(require 'svg)
(require 'filenotify)
(require 'neomoon-view)
(require 'neomoon-progress)
(require 'widgetry-scene)

(declare-function neomacs-surface-create "neomacs-surface")
(declare-function neomacs-surface-destroy "neomacs-surface")

(defvar neomoon-progress-timeline-file
  (neomoon-root-file "design/homun-neomacs/milestones.eld")
  "The milestones file: a list of plists
\(:id :name :state :lines :file :start :end).")

(defconst neomoon-progress-timeline--buffer "*homun: timeline*")

;;;; Dates and the x scale

(defun neomoon-progress-timeline-day (iso)
  "The day number of the ISO date string ISO (\"2026-11-29\"), or nil."
  (when (and (stringp iso) (string-match "\\`\\([0-9]\\{4\\}\\)-\\([0-9]\\{2\\}\\)-\\([0-9]\\{2\\}\\)" iso))
    (time-to-days (encode-time (list 0 0 12 (string-to-number (match-string 3 iso))
                                     (string-to-number (match-string 2 iso))
                                     (string-to-number (match-string 1 iso)) nil -1 nil)))))

(defun neomoon-progress-timeline-x (day lo hi left right)
  "The x of DAY on an axis from day LO at pixel LEFT to day HI at pixel RIGHT."
  (+ left (/ (* (- day lo) (- right left)) (float (max 1 (- hi lo))))))

(defun neomoon-progress-timeline-range (milestones today)
  "(LO . HI): the days MILESTONES and TODAY span, two days of margin each side."
  (let ((days (cons today (cl-loop for m in milestones
                                   append (delq nil (list (neomoon-progress-timeline-day (plist-get m :start))
                                                          (neomoon-progress-timeline-day (plist-get m :end))))))))
    (cons (- (apply #'min days) 2) (+ (apply #'max days) 2))))

(defun neomoon-progress-timeline-mondays (lo hi)
  "The Mondays from day LO to day HI."
  ;; day 1 (0001-01-01, proleptic Gregorian) is a Monday
  (cl-loop for d from (+ lo (mod (- 1 lo) 7)) to hi by 7 collect d))

;;;; Data

(defun neomoon-progress-timeline-read (&optional file)
  "The milestones in FILE (default `neomoon-progress-timeline-file'), or nil."
  (let ((file (or file neomoon-progress-timeline-file)))
    (when (file-readable-p file)
      (with-temp-buffer
        (insert-file-contents file)
        (ignore-errors (read (current-buffer)))))))

;;;; Drawing

(defun neomoon-progress-timeline--colour (face attr)
  (let ((c (face-attribute face attr nil t))) (if (stringp c) c "gray50")))

(defun neomoon-progress-timeline--colours ()
  (list :fg (neomoon-progress-timeline--colour 'default :foreground)
        :bg (neomoon-progress-timeline--colour 'default :background)
        :done (neomoon-progress-timeline--colour 'success :foreground)
        :doing (neomoon-progress-timeline--colour 'warning :foreground)
        :dim (neomoon-progress-timeline--colour 'shadow :foreground)
        :accent (neomoon-progress-timeline--colour 'link :foreground)))

(defun neomoon-progress-timeline--diamond (svg x y r colour hollow)
  (svg-polygon svg (list (cons x (- y r)) (cons (+ x r) y) (cons x (+ y r)) (cons (- x r) y))
               :fill (if hollow "none" colour) :stroke colour :stroke-width 1.5))

(defun neomoon-progress-timeline-scale (milestones width today cw)
  "(LEFT RIGHT LO HI): the pixels of the axis in WIDTH and the days it spans.
LEFT leaves room for the names in columns CW pixels wide."
  (let ((range (neomoon-progress-timeline-range milestones today)))
    (list (* cw (+ 2 (min 28 (apply #'max 4 (mapcar (lambda (m) (length (plist-get m :name))) milestones)))))
          (- width (* 2 cw)) (car range) (cdr range))))

(defun neomoon-progress-timeline-svg (milestones width today)
  "An SVG of MILESTONES, WIDTH pixels wide, with TODAY marked; and its row height.
Returns (SVG . ROW-HEIGHT); row 0 is the axis, row N milestone N."
  (pcase-let* ((c (neomoon-progress-timeline--colours))
         (cw (frame-char-width)) (rh (round (* 1.6 (frame-char-height))))
         (font (face-attribute 'default :family nil t))
         (fs (round (* 0.75 (frame-char-height))))
         (`(,left ,right ,lo ,hi) (neomoon-progress-timeline-scale milestones width today cw))
         (height (* rh (1+ (length milestones))))
         (svg (svg-create width height))
         (x (lambda (d) (neomoon-progress-timeline-x d lo hi left right))))
    (svg-rectangle svg 0 0 width height :fill (plist-get c :bg))
    (dolist (d (neomoon-progress-timeline-mondays lo hi))
      (svg-line svg (funcall x d) (* 0.7 rh) (funcall x d) height :stroke (plist-get c :dim) :stroke-width 0.5)
      (svg-text svg (format-time-string "%b %d" (days-to-time (- d (time-to-days 0))))
                :x (+ 2 (funcall x d)) :y (* 0.6 rh) :font-size fs :font-family font :fill (plist-get c :dim)))
    (cl-loop for m in milestones for i from 1
             for y = (+ (* i rh) (/ rh 2.0))
             for colour = (pcase (plist-get m :state) ('done (plist-get c :done)) ('doing (plist-get c :doing))
                            (_ (plist-get c :fg)))
             for s = (neomoon-progress-timeline-day (plist-get m :start))
             for e = (or (neomoon-progress-timeline-day (plist-get m :end)) s)
             for s1 = (or s e)
             do (svg-text svg (or (plist-get m :name) "") :x cw :y (+ y (* 0.35 fs))
                          :font-size fs :font-family font :fill colour)
             do (cond ((null s1) (neomoon-progress-timeline--diamond svg (- right 6) y 6 colour t))
                      ((= s1 e) (neomoon-progress-timeline--diamond svg (funcall x s1) y 6 colour nil))
                      (t (svg-rectangle svg (funcall x s1) (- y (* 0.25 rh)) (- (funcall x e) (funcall x s1))
                                        (* 0.5 rh) :rx 3 :fill colour))))
    (svg-line svg (funcall x today) 0 (funcall x today) height :stroke (plist-get c :accent)
              :stroke-width 1.5 :stroke-dasharray "4,3")
    (cons svg rh)))

;;;; Neomacs: a shader surface a row

;; Uniform c is the row's colour (linear); p (START END TODAY MODE) on the axis as shares
;; from 0 to 1, MODE 0 a bar, 1 a one-day diamond, 2 a hollow undated diamond, 3 the
;; axis row; q (FIRST-MONDAY WEEK DOING 0), DOING 1.0 for a milestone under way.
(defconst neomoon-progress-timeline--wgsl
  "fn mainImage(fragCoord: vec2<f32>) -> vec4<f32> {
  let res = u.iResolution.xy;
  let p = u_p();
  let q = u_q();
  let x = fragCoord.x / res.x;
  let mid = res.y * 0.5;
  var col = vec4<f32>(0.0);
  if (q.y > 0.0) {
    let k = (x - q.x) / q.y;
    let tick = cover(abs(fract(k + 0.5) - 0.5) * q.y * res.x - 0.4) * step(q.x - 0.001, x);
    col = over(col, vec3<f32>(0.5), 0.18 * tick);
  }
  if (p.w < 2.5) {
    let glow_k = 0.25 + q.z * 0.25 * breath();
    if (p.w < 0.5) {
      let lo = vec2<f32>(p.x * res.x, mid - res.y * 0.22);
      let hi = vec2<f32>(max(p.y * res.x, p.x * res.x + res.y * 0.44), mid + res.y * 0.22);
      let d = rbox(fragCoord, lo, hi);
      let fill = cover(d);
      let run = q.z * 0.35 * runner((fragCoord.x - lo.x) / max(hi.x - lo.x, 1.0)) * fill;
      col = over(col, tint(1.0), glow_k * bloom(d, 1.5) * (1.0 - fill));
      col = over(col, min(u_c().rgb + vec3<f32>(run), vec3<f32>(1.0)), fill);
    } else {
      let o = vec2<f32>(select(p.x * res.x, res.x - res.y * 0.3, p.w > 1.5), mid);
      let at = abs(fragCoord - o);
      let d = (at.x + at.y - res.y * 0.28) * 0.7071;
      let shape = select(cover(d), cover(abs(d) - 0.8), p.w > 1.5);
      col = over(col, tint(1.0), glow_k * bloom(d, 1.5) * (1.0 - shape));
      col = over(col, u_c().rgb, shape);
    }
  }
  let dash = step(0.5, fract(fragCoord.y / 6.0));
  let today = cover(abs(fragCoord.x - p.z * res.x) - 0.7) * dash;
  return over(col, vec3<f32>(0.35, 0.55, 1.0), 0.9 * today);
}"
  "The fragment shader of a timeline row, constant.")

(defvar-local neomoon-progress-timeline--surfaces nil "The shader surfaces this buffer shows.")

(defun neomoon-progress-timeline--free ()
  "Destroy the shader surfaces of this buffer."
  (dolist (s neomoon-progress-timeline--surfaces) (ignore-errors (neomacs-surface-destroy s)))
  (setq neomoon-progress-timeline--surfaces nil))

(defun neomoon-progress-timeline-row-uniforms (m lo hi today)
  "The uniforms p and q of the milestone M (nil for the axis row) on days LO to HI."
  (let* ((share (lambda (d) (/ (- d lo) (float (max 1 (- hi lo))))))
         (s (and m (neomoon-progress-timeline-day (plist-get m :start))))
         (e (and m (or (neomoon-progress-timeline-day (plist-get m :end)) s)))
         (s1 (or s e)))
    (list (vector (if s1 (funcall share s1) 0.0) (if e (funcall share e) 0.0) (funcall share today)
                  (cond ((null m) 3.0) ((null s1) 2.0) ((= s1 e) 1.0) (t 0.0)))
          (vector (funcall share (car (or (neomoon-progress-timeline-mondays lo hi) (list lo))))
                  (/ 7.0 (max 1 (- hi lo))) (if (eq (plist-get m :state) 'doing) 1.0 0.0) 0.0))))

(defun neomoon-progress-timeline--surface (m lo hi today cells)
  "The display of the row of milestone M (nil: the axis) CELLS wide, or nil
after an error warning when the shader fails."
  (pcase-let* ((w (* cells (frame-char-width))) (h (round (* 1.6 (frame-char-height))))
               (`(,p ,q) (neomoon-progress-timeline-row-uniforms m lo hi today))
               (face (pcase (plist-get m :state) ('done 'success) ('doing 'warning) (_ 'default))))
    (condition-case err
        (let ((s (neomacs-surface-create
                  :width w :height h :animate t :fps 30
                  :shader (concat widgetry-scene--wgsl-common neomoon-progress-timeline--wgsl)
                  :uniforms `((c . ,(vconcat (mapcar (lambda (v) (expt (/ v 65535.0) 2.2))
                                                     (or (color-values (face-foreground face nil 'default))
                                                         '(34952 34952 34952)))
                                             [1.0]))
                              (p . ,p) (q . ,q)))))
          (push s neomoon-progress-timeline--surfaces)
          `(surface :id ,s :width ,w :height ,h))
      (error (display-warning 'neomoon-progress-timeline
                              (format "The timeline shader failed, showing text: %S" err) :error)
             nil))))

(defun neomoon-progress-timeline--label (m)
  (let ((s (plist-get m :start)) (e (plist-get m :end)))
    (format "%-28s %-6s %s" (or (plist-get m :name) "?") (plist-get m :state)
            (cond ((and s e (not (equal s e))) (concat s " .. " e)) ((or s e)) (t "undated")))))

;;;; The view

(defvar-local neomoon-progress-timeline--key nil "(DATA WIDTH) of the last render.")
(defvar-local neomoon-progress-timeline--watch nil)


(defun neomoon-progress-timeline-refresh (&optional force)
  "Redraw the shown timeline when its data or window width changed, or FORCE."
  (interactive (list t))
  (when-let* ((window (get-buffer-window (current-buffer) t)))
   (let* ((data (neomoon-progress-timeline-read)) (width (window-body-width window t))
          (graphic (display-images-p (window-frame window)))
          (key (list data width graphic)))
    (when (or force (not (equal key neomoon-progress-timeline--key)))
      (setq neomoon-progress-timeline--key key)
      (neomoon-progress-timeline--free)
      (let* ((today (time-to-days nil))
             (gpu (and graphic data (eq (widgetry-scene-backend-for (window-frame window)) 'gpu)))
             (range (and gpu (neomoon-progress-timeline-range data today)))
             (cells (max 10 (- (/ width (frame-char-width)) 52)))
             (pic (lambda (m) (and gpu (neomoon-progress-timeline--surface m (car range) (cdr range) today cells))))
             (drawn (and graphic data (not gpu) (neomoon-progress-timeline-svg data width today)))
             (image (and drawn (svg-image (car drawn) :ascent 'center)))
             ;; the surfaces were freed above: a gpu render redraws every row
             (rh (cdr drawn)) (sig (list key today (and gpu (float-time)))))
        (neomoon-view-draw
         (append
          (and data (list (list 'tally sig (list nil nil nil (neomoon-progress-tally data)))))
          (cons (list 'axis sig (list 0 image rh (if data "Milestones" (format "No milestones in %s" neomoon-progress-timeline-file))
                                      nil (funcall pic nil) cells))
                (cl-loop for m in data for i from 1
                         collect (list (plist-get m :id) sig
                                       (list i image rh (neomoon-progress-timeline--label m) m
                                             (funcall pic m) cells)))))
         #'neomoon-progress-timeline--print))))))

(defun neomoon-progress-timeline--print (data)
  "Insert a row of DATA: its slice of the SVG, or its shader surface, then text."
  (pcase-let ((`(,row ,image ,rh ,text ,m ,surface ,cells) data))
    (when surface
      (insert (propertize (make-string cells ?\s) 'display surface 'neomoon-progress-timeline m) " "))
    (insert (propertize text 'neomoon-progress-timeline m
                        'display (and image (list (list 'slice 0 (* row rh) 1.0 rh) image)))
            "\n")))

(defun neomoon-progress-timeline-open ()
  "Open the :file of the milestone at point, relative to the milestones file."
  (interactive)
  (let ((m (get-text-property (point) 'neomoon-progress-timeline)))
    (if-let* ((f (plist-get m :file)))
        (find-file-other-window (expand-file-name f (file-name-directory neomoon-progress-timeline-file)))
      (message "No file for this row"))))

(defvar-keymap neomoon-progress-timeline-mode-map
  "RET" #'neomoon-progress-timeline-open
  "g" #'neomoon-progress-timeline-refresh)

(define-derived-mode neomoon-progress-timeline-mode special-mode "Timeline"
  "Milestones on a time axis.  RET opens a row's file, g redraws.
\\{neomoon-progress-timeline-mode-map}"
  (setq-local cursor-type 'box truncate-lines t)
  (neomoon-progress-on-resize #'neomoon-progress-timeline-refresh)
  (add-hook 'kill-buffer-hook #'neomoon-progress-timeline--free nil t)
  (when (file-exists-p neomoon-progress-timeline-file)
    (let ((buf (current-buffer)))
      (setq neomoon-progress-timeline--watch
            (ignore-errors
              (file-notify-add-watch neomoon-progress-timeline-file '(change)
                                     (lambda (_) (when (buffer-live-p buf)
                                                   (with-current-buffer buf (neomoon-progress-timeline-refresh))))))))
    (add-hook 'kill-buffer-hook
              (lambda () (when neomoon-progress-timeline--watch (file-notify-rm-watch neomoon-progress-timeline--watch)))
              nil t)))

;;;###autoload
(defun neomoon-progress-timeline ()
  "Show the milestones on a time axis."
  (interactive)
  (let ((buf (get-buffer-create neomoon-progress-timeline--buffer)))
    (with-current-buffer buf
      (unless (derived-mode-p 'neomoon-progress-timeline-mode) (neomoon-progress-timeline-mode)))
    (prog1 (pop-to-buffer buf)
      (with-current-buffer buf (neomoon-progress-timeline-refresh)))))

;;;; The Work page's timeline (hooks `work-ms-notes' and `work-stop', see neomoon-app-progress.el)

(declare-function widgetry-scene-backend-for "widgetry-scene")

(defun neomoon-work--timeline (ms width)
  "Insert the timeline of the milestones MS when one of them is dated."
  (when (and (display-images-p) (cl-some (lambda (m) (or (plist-get m :start) (plist-get m :end))) ms))
    (if (eq (widgetry-scene-backend-for) 'gpu)
        (neomoon-work--timeline-surfaces ms width)
     (pcase-let ((`(,svg . ,rh) (neomoon-progress-timeline-svg ms width (time-to-days nil))))
      (let ((image (svg-image svg :ascent 'center)))
        (cl-loop for m in (cons nil ms) for i from 0
                 do (insert (propertize (if m (neomoon-progress-timeline--label m) "Timeline")
                                        'display (list (list 'slice 0 (* i rh) 1.0 rh) image))
                            "\n")))))))

(defvar-local neomoon-work--timeline-overlays nil
  "Overlays over the timeline rows drawn as shader surfaces.
Each holds its surface id in the property `surface'.")

(defun neomoon-work--timeline-sweep ()
  "Destroy the surfaces whose rows a redraw deleted (their overlay is empty)."
  (setq neomoon-work--timeline-overlays
        (seq-filter (lambda (ov)
                      (or (and (overlay-buffer ov) (< (overlay-start ov) (overlay-end ov)))
                          (let ((s (overlay-get ov 'surface)))
                            (ignore-errors (neomacs-surface-destroy s))
                            (setq neomoon-progress-timeline--surfaces
                                  (delq s neomoon-progress-timeline--surfaces))
                            (delete-overlay ov)
                            nil)))
                    neomoon-work--timeline-overlays)))

(defun neomoon-work--timeline-surfaces (ms width)
  "Insert the timeline of MS, WIDTH pixels wide, a shader surface a row (Neomacs)
before its text; the text alone for a row whose shader fails."
  (neomoon-work--timeline-sweep)
  (let* ((today (time-to-days nil))
         (range (neomoon-progress-timeline-range ms today))
         (cells (max 10 (- (/ width (frame-char-width)) 52))))
    (cl-loop for m in (cons nil ms)
             do (when-let* ((surface (neomoon-progress-timeline--surface m (car range) (cdr range) today cells)))
                  (let ((start (point)))
                    (insert (propertize (make-string cells ?\s) 'display surface) " ")
                    (let ((ov (make-overlay start (point) nil t nil)))
                      (overlay-put ov 'surface (plist-get (cdr surface) :id))
                      (push ov neomoon-work--timeline-overlays))))
                (insert (if m (neomoon-progress-timeline--label m) "Timeline") "\n"))))

(defun neomoon-progress-timeline-work-stop ()
  "Drop the timeline's overlays and shader surfaces of the closing Work page."
  (mapc #'delete-overlay neomoon-work--timeline-overlays)
  (neomoon-work--timeline-sweep))

(provide 'neomoon-progress-timeline)
;;; neomoon-progress-timeline.el ends here
