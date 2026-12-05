;;; neomoon-wisp-help.el --- Wisp help: right-click "what's wrong here" -*- lexical-binding: t; -*-

;; This is free and unencumbered software released into the public domain.

;;; Commentary:

;; A quick right-click is play only: a wisp darts to the pointer, pulses and leaves; nobody is told.
;; A long wandering scribble over empty ground with no error there is play too
;; (`neomoon-wisp-help--aimless-p'): the wisp follows the path, the cause ring says "play: aimless scribble".
;; A deliberate one (held `neomoon-wisp-help-hold' seconds, or dragged `neomoon-wisp-help-gesture-px'
;; pixels: circling, underlining) where Emacs has no menu of its own (the global binding of
;; down-mouse-3: any mode, text property or widget keymap that binds it wins) makes the wisp
;; investigate (hover, orbit, slow pulse, until the manager answers or `neomoon-wisp-help-timeout')
;; and sends the manager a "help here" event over the channel the Stage's clicks use (`neomoon-stage-event':
;; origin="stage", scene="wisp-help", node=<help id>, kind="help", value="here").  The message
;; body is JSON: gesture (hold or gesture), held (ms), path (up to 64 [x y] frame pixels) and region
;; ([x y w h] covering the path), plus id, buffer, file, line, column, text (the line and the word at point), face,
;; widget, mode, recent errors (the error watch), the pointer's frame pixel and a screenshot
;; (the frame's PNG under ~/claude/.services/emacs/shots/, cropped around the pointer to
;; `neomoon-wisp-help-crop' pixels when ImageMagick is there, else whole with the crop rectangle).
;;
;; The manager answers with API entries, shown as a bubble at the spot:
;;   wisp fix      apply the live patch PATH to TARGET right away; the bubble says what and has Undo;
;;   wisp ask      a question, with optional CHOICES as buttons or a Reply button; the answer goes
;;                 back as a stage event of the same scene (kind "answer");
;;   wisp dismiss  drop the bubble and let the wisp go.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'seq)
(require 'subr-x)
(require 'wid-edit)
(require 'neomoon-api)
(require 'neomoon-button)
(require 'neomoon-popup)
(require 'neomoon-sched)
(require 'neomoon-stage)
(require 'neomoon-wisp)

(defvar neomoon-service-dir)
(declare-function neomoon-frame-png "neomoon-host")
(declare-function claude-errwatch-list "claude-errwatch")
(declare-function claude-livefix-undo "claude-livefix")

(defgroup neomoon-wisp-help nil "Right-click help by a wisp." :group 'neomoon-wisp)

(defcustom neomoon-wisp-help-crop 480
  "Side in pixels of the screenshot square around the pointer."
  :type 'integer)

(defconst neomoon-wisp-help--scene "wisp-help")

(defvar neomoon-wisp-help--bubbles (make-hash-table :test #'equal)
  "Help id -> plist :frame :buffer :spot of the open bubble.")

(defun neomoon-wisp-help--id ()
  (format "help-%06x" (random #xffffff)))

;;; What is at the pointer

(defun neomoon-wisp-help--errors ()
  "The error watch's last few signatures as a list of alists, or nil."
  (when (require 'claude-errwatch nil t)
    (ignore-errors (append (claude-errwatch-list 5) nil))))

(defun neomoon-wisp-help--widget ()
  (when-let* ((w (and (fboundp 'widget-at) (widget-at (point)))))
    (format "%s" (widget-type w))))

(defun neomoon-wisp-help--crop (frame-file spot)
  "Crop FRAME-FILE around SPOT (X . Y).
The cropped file, or FRAME-FILE when no tool crops."
  (let* ((n neomoon-wisp-help-crop)
         (x (max 0 (- (car spot) (/ n 2)))) (y (max 0 (- (cdr spot) (/ n 2))))
         (tool (or (executable-find "magick") (executable-find "convert")))
         (out (concat (file-name-sans-extension frame-file) "-crop.png")))
    (if (and tool (eq 0 (call-process tool nil nil nil frame-file "-crop"
                                      (format "%dx%d+%d+%d" n n x y) "+repage" out)))
        out
      frame-file)))

(defun neomoon-wisp-help--shot (frame spot id)
  "The screenshot of FRAME cropped at SPOT, as (:file F :crop (X Y W H)), or nil."
  (when (and (display-graphic-p frame) (fboundp 'neomoon-frame-png))
    (let* ((dir (neomoon-service-file "emacs/shots/"))
           (file (expand-file-name (concat id ".png") dir))
           (n neomoon-wisp-help-crop))
      (make-directory dir t)
      (when (ignore-errors (neomoon-frame-png frame file))
        (list :file (neomoon-wisp-help--crop file spot)
              :crop (list (max 0 (- (car spot) (/ n 2))) (max 0 (- (cdr spot) (/ n 2))) n n))))))

(defun neomoon-wisp-help-capture (id window pos spot)
  "The help context of POS in WINDOW as an alist.
SPOT is the pointer's frame pixel."
  (with-current-buffer (window-buffer window)
    (save-excursion
      (goto-char pos)
      (let ((shot (neomoon-wisp-help--shot (window-frame window) spot id)))
        `((id . ,id) (buffer . ,(buffer-name)) (file . ,(or (buffer-file-name) :null))
          (mode . ,(symbol-name major-mode))
          (line . ,(line-number-at-pos)) (column . ,(current-column))
          (text . ,(buffer-substring-no-properties (line-beginning-position)
                                                   (min (line-end-position) (+ (line-beginning-position) 400))))
          (word . ,(or (thing-at-point 'symbol t) :null))
          (face . ,(let ((f (or (get-text-property (point) 'face) (get-char-property (point) 'face))))
                     (if f (format "%S" f) :null)))
          (widget . ,(or (neomoon-wisp-help--widget) :null))
          (errors . ,(vconcat (neomoon-wisp-help--errors)))
          (pointer . ,(vector (car spot) (cdr spot)))
          (screenshot . ,(or (plist-get shot :file) :null))
          (crop . ,(if shot (vconcat (plist-get shot :crop)) :null)))))))

;;; The command

(defcustom neomoon-wisp-help-hold 0.4
  "Seconds a right button must be held for the press to count as deliberate."
  :type 'number)

(defcustom neomoon-wisp-help-gesture-px 40
  "Pixels of pointer travel while held that make a press a gesture.
Circling or underlining an area, for example."
  :type 'integer)

(defcustom neomoon-wisp-help-timeout 90
  "Seconds an investigating wisp waits for the manager before it leaves."
  :type 'number)

(defcustom neomoon-wisp-help-orbit-radius 28
  "Pixels from the spot the investigating wisp peers around."
  :type 'integer)

(defcustom neomoon-wisp-help-pulse-period 1.6
  "Seconds between the investigating wisp's slow pulses."
  :type 'number)

(defconst neomoon-wisp-help--max-path 64 "Most points of a gesture path sent in the event.")

(defun neomoon-wisp-help--path-length (path)
  "Length in pixels of PATH, a list of (X . Y) in order."
  (let ((sum 0.0))
    (cl-loop for (a b) on path while b
             do (cl-incf sum (sqrt (+ (expt (- (car b) (car a)) 2) (expt (- (cdr b) (cdr a)) 2)))))
    sum))

(defun neomoon-wisp-help--region (path)
  "The box (X Y W H) that covers PATH, or nil when empty."
  (when path
    (let ((xs (mapcar #'car path)) (ys (mapcar #'cdr path)))
      (list (apply #'min xs) (apply #'min ys)
            (- (apply #'max xs) (apply #'min xs)) (- (apply #'max ys) (apply #'min ys))))))

(defun neomoon-wisp-help--thin (path)
  "PATH with at most `neomoon-wisp-help--max-path' evenly spaced points."
  (let ((n (length path)))
    (if (<= n neomoon-wisp-help--max-path)
        path
      (cl-loop for i below neomoon-wisp-help--max-path
               collect (nth (floor (* i (1- n)) (1- neomoon-wisp-help--max-path)) path)))))

(defun neomoon-wisp-help--kind (held path)
  "What a right press held HELD seconds along PATH was.
One of `quick', `hold' or `gesture'."
  (cond ((>= (neomoon-wisp-help--path-length path) neomoon-wisp-help-gesture-px) 'gesture)
        ((>= held neomoon-wisp-help-hold) 'hold)
        (t 'quick)))

;;; Aimless scribbles

(defcustom neomoon-wisp-help-scribble-turns 8
  "Sharp direction changes a path needs to count as a scribble."
  :type 'integer)

(defcustom neomoon-wisp-help-scribble-angle 70
  "Degrees between two steps of a path that make a sharp turn."
  :type 'number)

(defcustom neomoon-wisp-help-scribble-ratio 4.0
  "How many times its region's diagonal a scribble's path is long, at least."
  :type 'number)

(defcustom neomoon-wisp-help-empty-share 0.7
  "Share of a gesture's points that must lie over empty space for it to be aimless."
  :type 'number)

(defun neomoon-wisp-help--hypot (a b)
  (sqrt (+ (* a a) (* b b))))

(defun neomoon-wisp-help--turns (path)
  "Number of sharp direction changes along PATH, a list of (X . Y).
Steps under 3 pixels are noise and skipped."
  (let ((turns 0) prev last)
    (dolist (p path)
      (when (or (null last) (>= (neomoon-wisp-help--hypot (- (car p) (car last)) (- (cdr p) (cdr last))) 3))
        (when last
          (let ((v (cons (- (car p) (car last)) (- (cdr p) (cdr last)))))
            (when prev
              (let* ((dot (+ (* (car v) (car prev)) (* (cdr v) (cdr prev))))
                     (c (/ dot (* (neomoon-wisp-help--hypot (car v) (cdr v))
                                     (neomoon-wisp-help--hypot (car prev) (cdr prev))))))
                (when (> (radians-to-degrees (acos (max -1.0 (min 1.0 c))))
                         neomoon-wisp-help-scribble-angle)
                  (cl-incf turns))))
            (setq prev v)))
        (setq last p)))
    turns))

(defun neomoon-wisp-help--scribble-p (path)
  "Non-nil when PATH wanders: many sharp turns, far longer than its region.
An underline, a circle or a point is not one."
  (let* ((r (neomoon-wisp-help--region path))
         (diag (and r (neomoon-wisp-help--hypot (nth 2 r) (nth 3 r)))))
    (and diag (> diag 0)
         (>= (neomoon-wisp-help--turns path) neomoon-wisp-help-scribble-turns)
         (>= (/ (neomoon-wisp-help--path-length path) diag) neomoon-wisp-help-scribble-ratio))))

(defun neomoon-wisp-help--empty-at-p (window spot)
  "Non-nil when frame pixel SPOT in WINDOW is over empty space.
Past the end of a line, an empty line or the blank area under the text,
and neither a widget nor a button."
  (let* ((edges (window-inside-pixel-edges window))
         (posn (posn-at-x-y (- (car spot) (nth 0 edges)) (- (cdr spot) (nth 1 edges)) window))
         (pos (and posn (posn-point posn))))
    (or (null pos)
        (with-current-buffer (window-buffer window)
          (and (not (get-char-property pos 'button))
               (not (and (fboundp 'widget-at) (widget-at pos)))
               (let ((c (char-after pos))) (or (null c) (memq c '(?\n ?\s ?\t)))))))))

(defun neomoon-wisp-help--error-here-p (window)
  "Non-nil when a recent error names WINDOW's buffer or file."
  (with-current-buffer (window-buffer window)
    (let ((names (delq nil (list (buffer-name) (and (buffer-file-name)
                                                    (file-name-nondirectory (buffer-file-name)))))))
      (cl-some (lambda (e)
                 (let ((src (format "%s" (alist-get 'source e))))
                   (cl-some (lambda (n) (string-search n src)) names)))
               (neomoon-wisp-help--errors)))))

(defun neomoon-wisp-help--aimless-p (path empty-fn error-p)
  "Non-nil when the gesture along PATH points at nothing in particular.
EMPTY-FN says whether a point is over empty space; ERROR-P whether an
error sits in the region.  Needs a scribble, mostly empty ground, no error."
  (and (neomoon-wisp-help--scribble-p path)
       (not error-p)
       (let ((pts (neomoon-wisp-help--thin path)))
         (>= (/ (float (cl-count-if empty-fn pts)) (length pts)) neomoon-wisp-help-empty-share))))

(defun neomoon-wisp-help--aimless-gesture-p (window path)
  "Non-nil when the gesture along PATH in WINDOW is an aimless scribble."
  (neomoon-wisp-help--aimless-p
   path (lambda (p) (neomoon-wisp-help--empty-at-p window p))
   (neomoon-wisp-help--error-here-p window)))

;;; Body language

(defun neomoon-wisp-help--job (id)
  "The scheduler job name of wisp ID's body language."
  (intern (concat "wisp-help-" id)))

(defun neomoon-wisp-help--orbit-spot (spot phase)
  "The point on the orbit around SPOT at PHASE radians."
  (let ((r neomoon-wisp-help-orbit-radius))
    (cons (round (+ (car spot) (* r (cos phase)))) (round (+ (cdr spot) (* 0.6 r (sin phase)))))))

(defun neomoon-wisp-help--investigate (id spot)
  "Make wisp ID hover at SPOT, peering around it with a slow pulse.
It goes on until the help ID is closed."
  (let ((t0 (float-time)) (last-pulse 0.0))
    (neomoon-sched-every
     0.25
     (lambda ()
       (let ((age (- (float-time) t0)))
         (if (> age neomoon-wisp-help-timeout)
             (neomoon-wisp-help--close id t)
           (when-let* ((w (neomoon-wisp-call
                           id (neomoon-wisp-help--orbit-spot spot (* age 0.9)))))
             (when (>= (- age last-pulse) neomoon-wisp-help-pulse-period)
               (setq last-pulse age)
               (plist-put w :pulse (neomoon-wisp--now)))))))
     (neomoon-wisp-help--job id) :always t :delay 0)))

(defun neomoon-wisp-help--play (spot)
  "A quick right-click: a wisp darts to SPOT, pulses happily, leaves.
Tells nobody."
  (let ((id (format "help-play-%06x" (random #xffffff))))
    (when (neomoon-wisp-call id spot)
      (neomoon-sched-every 0.7 (lambda ()
                                 (neomoon-sched-cancel (neomoon-wisp-help--job id))
                                 (neomoon-wisp-release id))
                           (neomoon-wisp-help--job id) :always t))))

(defun neomoon-wisp-help--play-path (path)
  "A scribble is play: a wisp follows PATH and leaves.  Tells nobody."
  (let* ((id (format "help-play-%06x" (random #xffffff)))
         (pts (neomoon-wisp-help--thin path)))
    (when (neomoon-wisp-call id (car pts))
      (when-let* ((w (neomoon-wisp--find id)))
        (neomoon-wisp-cause w 'help "play: aimless scribble"))
      (neomoon-sched-every
       0.04 (lambda ()
              (if (cdr pts)
                  (neomoon-wisp-call id (pop pts))
                (neomoon-sched-cancel (neomoon-wisp-help--job id))
                (neomoon-wisp-release id)))
       (neomoon-wisp-help--job id) :always t))))

(defun neomoon-wisp-help--spot (posn)
  "The frame pixel (X . Y) of mouse POSN, or nil when it is not in a window."
  (let ((window (posn-window posn)) (xy (posn-x-y posn)))
    (when (and (windowp window) (consp xy))
      (let ((edges (window-inside-pixel-edges window)))
        (cons (+ (nth 0 edges) (car xy)) (+ (nth 1 edges) (cdr xy)))))))

(defun neomoon-wisp-help--send (id window pos spot kind held path)
  "Send the help event of a deliberate press KIND held HELD seconds along PATH."
  (let* ((ctx (neomoon-wisp-help-capture id window pos spot))
         (ctx (append ctx
                      `((gesture . ,(symbol-name kind))
                        (held . ,(round (* 1000 held)))
                        (path . ,(vconcat (mapcar (lambda (p) (vector (car p) (cdr p)))
                                                  (neomoon-wisp-help--thin path))))
                        (region . ,(vconcat (neomoon-wisp-help--region path)))))))
    (neomoon-stage-event neomoon-wisp-help--scene id "help" "here"
                         (format "[help here %s]\n%s" id (json-serialize ctx)))))

(defun neomoon-wisp-help-here (event)
  "Handle a right-button press that starts at mouse EVENT.
A quick click only plays with a wisp.  A press held `neomoon-wisp-help-hold'
seconds, or dragged `neomoon-wisp-help-gesture-px' pixels, is a deliberate
pointing: the wisp investigates and the manager gets a help event, with the
path and region of a gesture."
  (interactive "e")
  (if (and (fboundp 'neomoon-wisp-talk-at-pointer) (neomoon-wisp-talk-at-pointer))
      ;; on a wisp: the press talks to its agent, nothing else
      (track-mouse (while (not (memq (car-safe (read-event nil nil 0.05)) '(mouse-3 drag-mouse-3)))))
    (neomoon-wisp-help--press event)))

(defun neomoon-wisp-help--press (event)
  "The help press that starts at EVENT, off any wisp."
  (let* ((posn (event-start event))
         (window (posn-window posn))
         (pos (posn-point posn))
         (spot (neomoon-wisp-help--spot posn)))
    (if (not (and (windowp window) (integerp pos) spot))
        (message "Nothing to ask about here")
      (let ((t0 (float-time)) (path (list spot)) (id (neomoon-wisp-help--id)) (looking nil) ev)
        (track-mouse
          (while (progn (setq ev (read-event nil nil 0.05))
                        (not (memq (car-safe ev) '(mouse-3 drag-mouse-3))))
            (when (eq (car-safe ev) 'mouse-movement)
              (when-let* ((p (neomoon-wisp-help--spot (event-start ev)))) (push p path)))
            (when (and (not looking)
                       (not (eq 'quick (neomoon-wisp-help--kind (- (float-time) t0) (reverse path)))))
              (setq looking t)
              (puthash id (list :spot spot :frame (window-frame window)) neomoon-wisp-help--bubbles)
              (neomoon-wisp-help--investigate id spot))))
        (let* ((path (reverse path))
               (held (- (float-time) t0))
               (kind (neomoon-wisp-help--kind held path)))
          (cond
           ((eq kind 'quick) (neomoon-wisp-help--play spot))
           ((and (eq kind 'gesture) (neomoon-wisp-help--aimless-gesture-p window path))
            (neomoon-wisp-help--close id t)
            (neomoon-wisp-help--play-path path))
           (t
            (unless looking
              (puthash id (list :spot spot :frame (window-frame window)) neomoon-wisp-help--bubbles)
              (neomoon-wisp-help--investigate id spot))
            (neomoon-wisp-help--send id window pos spot kind held path)
            (message "Asked the manager about this spot"))))))))

;; Global, so any keymap that binds the button (a menu of its own) wins.
(defun neomoon-wisp-help-bind ()
  "Bind the right button globally unless something already is."
  (unless (keymap-global-lookup "<down-mouse-3>")
    (keymap-global-set "<down-mouse-3>" #'neomoon-wisp-help-here)
    (keymap-global-set "<mouse-3>" #'ignore)
    (keymap-global-set "<drag-mouse-3>" #'ignore)))

;;; The bubble

(defun neomoon-wisp-help--close (id &optional fizzle)
  ;; The frame goes first, whether or not its parent lives: a buffer killed under a live bubble
  ;; leaves its window on the next buffer (the real *claude-compose*), a stuck popup.
  (when-let* ((b (gethash id neomoon-wisp-help--bubbles))
              (f (plist-get b :bubble)))
    (when (frame-live-p f) (delete-frame f)))
  (when-let* ((buf (get-buffer (format " *wisp-help %s*" id)))) (kill-buffer buf))
  (neomoon-sched-cancel (neomoon-wisp-help--job id))
  (neomoon-wisp-release id fizzle)
  (remhash id neomoon-wisp-help--bubbles))

;; A click elsewhere, C-g or ESC dismisses every open bubble, so none outlives its moment.
(defun neomoon-wisp-help--outside ()
  "Dismiss the open bubbles unless the command at hand is a click inside one."
  (let* ((event last-input-event)
         (win (and (consp event) (ignore-errors (posn-window (event-start event)))))
         (inside (and (window-live-p win)
                      (cl-loop for b being the hash-values of neomoon-wisp-help--bubbles
                               thereis (eq (plist-get b :bubble) (window-frame win))))))
    (when (and (not inside)
               (or (memq event '(?\C-g escape))
                   (and (consp event) (memq (car event) '(down-mouse-1 down-mouse-2 down-mouse-3)))))
      (let (ids)
        (maphash (lambda (id b) (when (plist-get b :bubble) (push id ids))) neomoon-wisp-help--bubbles)
        (dolist (id ids) (neomoon-wisp-help--close id t))))))

(defcustom neomoon-wisp-help-alpha 92
  "Opacity of the bubble's background, 0-100; the text stays solid.
Plain Emacs without `alpha-background' ignores it."
  :type 'integer :group 'neomoon-wisp)

(declare-function neomoon-facelift-colour "neomoon-facelift")

(defun neomoon-wisp-help--look ()
  "Frame parameters that dress the bubble.
The facelift palette, a slightly translucent background, a one pixel
hairline and a roomy inner border.  Neomacs also fades the bubble in and
out and slides it in (its child-frame animations, on by default), and
`neomoon-popup-parameters' rounds and shadows it.  An Emacs ignores
a parameter it does not know, so plain Emacs gets the same bubble."
  (let ((c (lambda (name fallback)
             (or (and (fboundp 'neomoon-facelift-colour) (neomoon-facelift-colour name)) fallback))))
    `((background-color . ,(funcall c 'surf "#1f2228"))
      (foreground-color . ,(funcall c 'text "#e8eaed"))
      (border-color . ,(funcall c 'line "#2c3038"))
      (alpha-background . ,neomoon-wisp-help-alpha)
      (child-frame-border-width . 1) (internal-border-width . 10)
      ,@(neomoon-popup-parameters))))

(defun neomoon-wisp-help--button (label action)
  (neomoon-button-insert label 'secondary action)
  (insert " "))

(defun neomoon-wisp-help--show (id text buttons)
  "Show TEXT and BUTTONS ((LABEL . FUNCTION)...) as the bubble of help ID."
  (let* ((b (or (gethash id neomoon-wisp-help--bubbles)
                (neomoon-api--fail 'invalid "no help %s (closed or never asked)" id)))
         (buf (get-buffer-create (format " *wisp-help %s*" id)))
         (parent (plist-get b :frame)))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert text "\n")
        (dolist (x buttons) (neomoon-wisp-help--button (car x) (cdr x)))
        (goto-char (point-min))))
    (if (and (frame-live-p parent) (display-graphic-p parent))
        (let ((old (plist-get b :bubble))
              (spot (plist-get b :spot)))
          (when (frame-live-p old) (delete-frame old))
          ;; `display-buffer-in-child-frame' answers a window; keep its frame, which is what closes.
          (when-let* ((win (display-buffer-in-child-frame
                            buf `((child-frame-parameters
                                   . ((parent-frame . ,parent) (left . ,(+ (car spot) 12)) (top . ,(+ (cdr spot) 12))
                                      (minibuffer . nil) (no-focus-on-map . t) (no-accept-focus . t)
                                      (undecorated . t) (width . 40) (height . 8) (unsplittable . t)
                                      ,@(neomoon-wisp-help--look)))
                                  (inhibit-same-window . t)))))
            (set-window-dedicated-p win t)
            (plist-put b :bubble (window-frame win)))
          (add-hook 'pre-command-hook #'neomoon-wisp-help--outside))
      (message "%s" text))
    (puthash id b neomoon-wisp-help--bubbles)
    id))

(defun neomoon-wisp-help--answer (id value)
  (neomoon-stage-event neomoon-wisp-help--scene id "answer" value
                       (format "[help answer %s] %s" id value))
  (neomoon-wisp-help--close id))

;;; The manager's answers

(neomoon-api-define "wisp fix" "Answer a help event: apply the live patch PATH (a guard patch under the livefix service's patches/) to TARGET right away as patch ID-fix, and show TEXT in the bubble at ID's spot with an Undo button."
    ((id string :required t) (text string :required t) (path string :required t) (target string :required t))
  (let* ((patch (concat id "-fix"))
         (handler (plist-get (alist-get "patch apply" neomoon-api--entries nil nil #'equal) :handler)))
    (funcall handler patch path target)
    (neomoon-wisp-help--show id (concat "Fixed: " text)
                             (list (cons "Undo" (lambda ()
                                                  (funcall (plist-get (alist-get "patch undo" neomoon-api--entries nil nil #'equal) :handler)
                                                           patch)
                                                  (neomoon-wisp-help--close id t)))
                                   (cons "Ok" (lambda () (neomoon-wisp-help--close id)))))
    patch))

(neomoon-api-define "wisp ask" "Answer a help event with a question in the bubble at ID's spot. CHOICES (JSON list of strings) become buttons; without them a Reply button reads a line. The answer comes back as the event [help answer ID] (stage kind answer)."
    ((id string :required t) (text string :required t) (choices json))
  (let ((buttons (if (and (sequencep choices) (> (length choices) 0))
                     (mapcar (lambda (c) (cons c (lambda () (neomoon-wisp-help--answer id c)))) choices)
                   (list (cons "Reply" (lambda () (neomoon-wisp-help--answer id (read-string "Reply: "))))))))
    (neomoon-wisp-help--show id text (append buttons (list (cons "Dismiss" (lambda () (neomoon-wisp-help--close id t))))))))

(neomoon-api-define "wisp dismiss" "Close help ID's bubble and let its wisp go."
    ((id string :required t))
  (neomoon-wisp-help--close id)
  id)

(neomoon-wisp-help-bind)

(provide 'neomoon-wisp-help)
;;; neomoon-wisp-help.el ends here
