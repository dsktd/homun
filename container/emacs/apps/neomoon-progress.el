;;; neomoon-progress.el --- Milestone grid drawn with svg.el -*- lexical-binding: t -*-

;; M-x neomoon-progress shows the milestones of `neomoon-progress-file' as a grid of
;; rounded boxes, one per milestone: name, state, detail lines.  Done boxes are tinted
;; green, boxes under way amber, the rest only bordered.  The grid is one SVG sized to
;; the window and reflowed to 3, 2 or 1 columns; each box is a slice of it shown on the
;; milestone's name, so the buffer stays text: point, search and copy work, a click
;; moves point to a box and RET (or a click on the box point is on) opens its :file.
;; In Neomacs each box is a card of real text instead: its title in a rounded box face of
;; the state's colour after a shader chip (breathing while under way), its lines on a
;; wash of that colour.  A terminal gets the same boxes as plain text.  Redrawn only when
;; the file, the width or the theme changes.

;;; Code:

(require 'homun-obsolete)
(require 'neomoon-paths)
(require 'neomoon-sched)

(require 'cl-lib)
(require 'svg)
(require 'filenotify)
(require 'neomoon-view)
(require 'widgetry-core)
(require 'widgetry-scene)

(defvar neomoon-progress-file (neomoon-root-file "design/homun-neomacs/milestones.eld")
  "A list of plists (:id :name :state done|doing|todo :lines (...) [:file]).")

(defconst neomoon-progress-min-box 260 "Narrowest box in pixels before a column goes.")
(defconst neomoon-progress-gap 12 "Pixels around each box.")
(defconst neomoon-progress-pad 10 "Pixels inside each box.")

;;;; Layout

(defun neomoon-progress-columns (width)
  "Columns (3, 2 or 1) that fit WIDTH pixels."
  (max 1 (min 3 (/ (- width neomoon-progress-gap)
                   (+ neomoon-progress-min-box neomoon-progress-gap)))))

(defun neomoon-progress-layout (width count lines line-height)
  "Plist :columns :rows :cell-w :cell-h for COUNT boxes in WIDTH pixels.
LINES is the most text lines a box holds, LINE-HEIGHT their pixels."
  (let* ((cols (min (max count 1) (neomoon-progress-columns width))))
    (list :columns cols
          :rows (max 1 (ceiling count (float cols)))
          :cell-w (/ width cols)
          :cell-h (+ neomoon-progress-gap (* 2 neomoon-progress-pad) (* lines line-height)))))

;;;; Data

(defun neomoon-progress-read (file)
  "The milestones in FILE, or an error message string."
  (condition-case err
      (with-temp-buffer
        (insert-file-contents file)
        (let ((data (read (current-buffer))))
          (if (listp data) data (format "%s: not a list" file))))
    (error (format "%s: %s" file (error-message-string err)))))

(defun neomoon-progress--state (m)
  (pcase (plist-get m :state) ('done "Done") ('doing "Under way") (_ "Not started")))

;;;; Drawing

(defun neomoon-progress--colours ()
  (let ((fg (widgetry-theme-colour 'default))
        (bg (widgetry-theme-colour 'default :background)))
    (list :fg fg :bg bg
          :dim (widgetry-theme-colour 'shadow)
          :done (widgetry-theme-colour 'success)
          :doing (widgetry-theme-colour 'warning))))

(defun neomoon-progress-svg (milestones width line-height)
  "An svg of MILESTONES WIDTH pixels wide and its layout plist."
  (let* ((lines (+ 2 (cl-loop for m in milestones maximize (length (plist-get m :lines)))))
         (lay (neomoon-progress-layout width (length milestones) lines line-height))
         (cw (plist-get lay :cell-w)) (ch (plist-get lay :cell-h))
         (c (neomoon-progress--colours))
         (svg (svg-create (* cw (plist-get lay :columns)) (* ch (plist-get lay :rows))))
         (half (/ neomoon-progress-gap 2)) (i 0))
    (dolist (m milestones)
      (let* ((x (+ half (* cw (% i (plist-get lay :columns)))))
             (y (+ half (* ch (/ i (plist-get lay :columns)))))
             (accent (plist-get c (pcase (plist-get m :state) ('done :done) ('doing :doing))))
             (ty (+ y neomoon-progress-pad (* 0.8 line-height))) (tx (+ x neomoon-progress-pad)))
        (svg-rectangle svg x y (- cw neomoon-progress-gap) (- ch neomoon-progress-gap) :rx 8
                       :fill (or accent (plist-get c :bg)) :fill-opacity (if accent 0.15 1)
                       :stroke (or accent (plist-get c :dim)) :stroke-width (if accent 2 1))
        (svg-text svg (plist-get m :name) :x tx :y ty :font-weight "bold"
                  :fill (plist-get c :fg) :font-size (* 0.75 line-height))
        (svg-text svg (neomoon-progress--state m) :x tx :y (+ ty line-height)
                  :fill (or accent (plist-get c :dim)) :font-size (* 0.7 line-height))
        (cl-loop for l in (plist-get m :lines) for n from 2
                 do (svg-text svg l :x tx :y (+ ty (* n line-height)) :fill (plist-get c :fg)
                              :font-size (* 0.65 line-height))))
      (cl-incf i))
    (cons svg lay)))

;;;; View

(defvar-local neomoon-progress--watch nil)

(defun neomoon-progress-tally (milestones)
  "A 12 cell bar and count line of MILESTONES: done, under way."
  (let* ((n (lambda (st) (cl-count st milestones :key (lambda (m) (plist-get m :state)))))
         (cells 12) (total (max 1 (length milestones))) (filled 0) (bar ""))
    (pcase-dolist (`(,face . ,count) (list (cons 'success (funcall n 'done))
                                           (cons 'warning (funcall n 'doing))))
      (let ((k (min (- cells filled) (round (* cells (/ (float count) total))))))
        (setq bar (concat bar (propertize (make-string k ?▰) 'face face))
              filled (+ filled k))))
    (concat bar (propertize (make-string (- cells filled) ?▱) 'face 'shadow)
            (format " %d of %d done" (funcall n 'done) (length milestones)))))

(defconst neomoon-progress-resize-seconds 0.2 "How long a window resize settles before a redraw.")

(defun neomoon-progress-on-resize (refresh)
  "Call REFRESH in this buffer once its window's size has settled.
For views whose rows are sized to the window: a drag redraws once, not per step."
  (let* ((buf (current-buffer)) (name (cons 'progress-resize buf)))
    (add-hook 'window-size-change-functions
              (lambda (_)
                (neomoon-sched-cancel name)
                (neomoon-sched-after-idle
                 0 (lambda () (when (buffer-live-p buf)
                                (with-current-buffer buf (funcall refresh))))
                 name :wait neomoon-progress-resize-seconds))
              nil t)))

(defun neomoon-progress--insert-text (milestones)
  (dolist (m milestones)
    (insert (propertize (plist-get m :name) 'face 'bold 'neomoon-progress m)
            "  " (neomoon-progress--state m) "\n")
    (dolist (l (plist-get m :lines)) (insert "    " l "\n"))))

(defun neomoon-progress-card-lines (m cells)
  "The lines of the card of milestone M, each CELLS columns wide: its title in a
rounded box face of its state's colour after a shader chip, then its state and
lines on a wash of that colour."
  (let* ((colour (pcase (plist-get m :state) ('done 'ok) ('doing 'warn) (_ 'dim)))
         (chip (widgetry-scene-chip-string colour (plist-get m :state) t))
         (fit (lambda (s w) (truncate-string-to-width s w nil ?\s)))
         (state (plist-get m :state))
         (group (list 'neomoon-progress (plist-get m :name)))
         (wash (widgetry-scene-card-face colour t state group))
         (body (widgetry-scene-card-body colour state group)))
    (cons (concat chip (propertize (funcall fit (concat " " (plist-get m :name))
                                            (- cells (string-width chip)))
                                   'face (list 'bold wash)))
          (cons (propertize (funcall fit (concat " " (neomoon-progress--state m)) cells)
                            'face (list (pcase colour ('ok 'success) ('warn 'warning) (_ 'shadow)) body))
                (mapcar (lambda (l) (propertize (funcall fit (concat " " l) cells) 'face body))
                        (plist-get m :lines))))))

(defun neomoon-progress--insert-cards (ms width)
  "Insert MS as rows of cards in WIDTH pixels, 3, 2 or 1 a row."
  (let* ((cols (min (max (length ms) 1) (neomoon-progress-columns width)))
         (cells (- (/ (/ width (frame-char-width)) cols) 3)))
    (while ms
      (let* ((row (seq-take ms cols))
             (cards (mapcar (lambda (m) (neomoon-progress-card-lines m cells)) row))
             (n (apply #'max (mapcar #'length cards))))
        (dotimes (k n)
          (cl-loop for m in row for card in cards
                   do (insert (propertize (or (nth k card) (make-string cells ?\s))
                                          'neomoon-progress m 'rear-nonsticky t)
                              "  "))
          (insert "\n"))
        (insert "\n")
        (setq ms (nthcdr cols ms))))))

(defun neomoon-progress--insert (data)
  "Insert DATA, (MILESTONES WIDTH), as cards (Neomacs), sliced image or text."
  (pcase-let ((`(,ms ,width) data))
    (cond
     ((stringp ms) (insert (propertize ms 'face 'error) "\n"))
     ((widgetry-scene-cards-p)
      (insert (neomoon-progress-tally ms) "\n\n")
      (neomoon-progress--insert-cards ms width))
     ((not (and (display-graphic-p) (image-type-available-p 'svg)))
      (insert (neomoon-progress-tally ms) "\n")
      (neomoon-progress--insert-text ms))
     (t
      (insert (neomoon-progress-tally ms) "\n")
      (pcase-let* ((`(,svg . ,lay) (neomoon-progress-svg ms width (frame-char-height)))
                   (img (svg-image svg :ascent 'center))
                   (cw (plist-get lay :cell-w)) (ch (plist-get lay :cell-h)) (i 0))
        (dolist (m ms)
          (let ((col (% i (plist-get lay :columns))))
            (when (and (> i 0) (= col 0)) (insert "\n"))
            (insert (propertize (plist-get m :name) 'neomoon-progress m 'rear-nonsticky t
                                'display (list (list 'slice (* col cw)
                                                     (* ch (/ i (plist-get lay :columns))) cw ch)
                                               img))))
          (cl-incf i))
        (insert "\n"))))))

(defun neomoon-progress--width ()
  (let ((w (get-buffer-window (current-buffer) t)))
    (max 1 (- (if w (window-body-width w t) 900) 2))))

(defun neomoon-progress-refresh (&rest _)
  "Redraw if the file, the width or the theme changed."
  (interactive)
  (when-let* ((buf (get-buffer "*neomoon-progress*")))
    (with-current-buffer buf
      (let* ((file (expand-file-name neomoon-progress-file))
             (attrs (file-attribute-modification-time (file-attributes file)))
             (width (neomoon-progress--width))
             (sig (list attrs width (widgetry-theme-colour 'default :background)
                        (display-graphic-p)))
             (here (point)))
        (neomoon-view-draw (list (list 'grid sig (list (neomoon-progress-read file) width)))
                           #'neomoon-progress--insert)
        (goto-char (min here (point-max)))))))

(defun neomoon-progress-at (&optional pos)
  "The milestone at POS."
  (get-text-property (or pos (point)) 'neomoon-progress))

(defun neomoon-progress-open ()
  "Open the notes (:file) of the milestone at point."
  (interactive)
  (let ((m (neomoon-progress-at)))
    (cond ((not m) (user-error "No milestone here"))
          ((not (plist-get m :file)) (message "%s has no notes" (plist-get m :name)))
          (t (find-file-other-window
              (expand-file-name (plist-get m :file)
                                (file-name-directory (expand-file-name neomoon-progress-file))))))))

(defun neomoon-progress-click (event)
  "Move point to the box clicked; a click on the box point is on opens it."
  (interactive "e")
  (let* ((posn (event-start event)) (pos (posn-point posn)))
    (when (and pos (neomoon-progress-at pos))
      (select-window (posn-window posn))
      (if (eq (neomoon-progress-at pos) (neomoon-progress-at)) (neomoon-progress-open)
        (goto-char pos)))))

(defvar-keymap neomoon-progress-mode-map
  :parent special-mode-map
  "RET" #'neomoon-progress-open
  "<mouse-1>" #'neomoon-progress-click
  "g" #'neomoon-progress-refresh)
(require 'widgetry-click)
(widgetry-click-bind neomoon-progress-mode-map)

(define-derived-mode neomoon-progress-mode special-mode "Progress"
  "Milestone grid of `neomoon-progress-file'.
\\{neomoon-progress-mode-map}"
  (setq truncate-lines t)
  (neomoon-progress-on-resize #'neomoon-progress-refresh)
  (add-hook 'kill-buffer-hook (lambda () (ignore-errors (file-notify-rm-watch neomoon-progress--watch)))
            nil t)
  (setq neomoon-progress--watch
        (ignore-errors
          (file-notify-add-watch (expand-file-name neomoon-progress-file) '(change)
                                 (lambda (_) (neomoon-progress-refresh))))))

;;;###autoload
(defun neomoon-progress ()
  "Show the milestone grid without selecting it."
  (interactive)
  (with-current-buffer (get-buffer-create "*neomoon-progress*")
    (unless (derived-mode-p 'neomoon-progress-mode) (neomoon-progress-mode)))
  (display-buffer "*neomoon-progress*")
  (neomoon-progress-refresh))

;;; Hook points of the Work page (see neomoon-app-progress.el)

(defun neomoon-progress-work-read (file)
  "The milestones of FILE (a plist's :milestones of a Work group), or a string's error."
  (neomoon-progress-read (expand-file-name file)))

(defun neomoon-progress-work-open (file)
  "Open the notes of the milestone at point, of FILE when it is non-nil."
  (let ((neomoon-progress-file (or file neomoon-progress-file)))
    (neomoon-progress-open)))

(declare-function neomoon-work--timeline "neomoon-progress-timeline")
(declare-function neomoon-progress-timeline-work-stop "neomoon-progress-timeline")

(defun neomoon-progress-work-notes (ms width)
  "Insert the milestone notes of MS and their timeline, WIDTH pixels wide."
  (require 'neomoon-progress-timeline)
  (neomoon-progress--insert-text ms)
  (neomoon-work--timeline ms width))

(defun neomoon-progress-work-stop ()
  "Drop the timeline's overlays and shader surfaces of the closing Work page."
  (when (featurep 'neomoon-progress-timeline) (neomoon-progress-timeline-work-stop)))

(provide 'neomoon-progress)
;;; neomoon-progress.el ends here
