;;; nm-region.el --- Regions and shapes as data, one function for every window change -*- lexical-binding: t -*-

;; A shape is data: a tree of splits whose leaves are region names (P1).
;;
;;   (nm-defshape NAME LAYOUT)     LAYOUT is LEAF or (DIR (SIZE LAYOUT)...)
;;
;; DIR is `h' (side by side) or `v' (stacked); SIZE is columns or lines when
;; an integer, a fraction of the parent when a float, and t for the rest.
;; A LEAF is a region, or (one REGION...): one window that shows one of
;; those regions at a time, the one the document ui/tab names, under a tab
;; line with a tab each (`nm-region-show', `nm-region-next').
;; Four shapes: wide (four regions side by side), tall (stacked, for a
;; portrait frame), slim (a laptop's landscape frame under 110 columns: the
;; transcript first, board, stage and inbox as tabs) and narrow (a phone: the
;; regions as tabs over the foot);`nm-region-shape-for' picks one from the frame's size and
;; ui/shape names it, so a window change is one function (P11).  The strip
;; is what `nm-region-strip-functions' say (a link that is down, what waits):
;; beside the tabs in a shape that has them, in the mode line in any other.
;; A region shows the view pinned to it (the `ui/regions' document, P1: UI
;; state is state) or else its default (`nm-region-default').  Every change
;; to the windows (a shape, a pin, a start) ends in `nm-region-update', so
;; there is one place that decides what each window shows (P11: the picker
;; is a command a pointer can reach as well).  This and `nm-fx' are the only
;; modules that call window functions.

;;; Code:

(require 'cl-lib)
(require 'nm-view)

(defvar nm-region--shapes nil "The defined shapes, an alist of name and layout.")
(defvar nm-region--defaults nil "What each region shows unless pinned: (REGION . FUNCTION).")
(defvar nm-region-shape 'wide "The shape the frame follows.")

(defmacro nm-defshape (name layout)
  "Define the shape NAME as LAYOUT, which is not evaluated."
  `(setf (alist-get ',name nm-region--shapes) ',layout))

(nm-defshape wide (h (0.19 work) (t (v (t main) (8 foot))) (0.32 stage)))

(nm-defshape tall (v (0.25 work) (t main) (5 foot) (0.25 stage)))
(nm-defshape narrow (v (t (one main work inbox settings)) (5 foot)))

;; a laptop's slim landscape frame: the transcript first, the rest as tabs
(nm-defshape slim (v (t (one main work stage inbox)) (5 foot)))

(nm-defshape focus (v (t main) (5 foot)))

(defconst nm-region-labels '((main . "Talk")) "The tab of a region not named by its own name.")
(defvar nm-region-strip-functions nil
  "Functions that each return a piece of the status strip, or nil.")

(defcustom nm-region-narrow-cols 70 "Frames narrower than this many columns are narrow."
  :type 'integer :group 'nm)
(defcustom nm-region-wide-cols 110 "Frames at least this wide, and not taller than square, are wide."
  :type 'integer :group 'nm)

(defun nm-region-shape-for (cols lines)
  "The shape for a frame of COLS columns and LINES lines.
A line is about twice a column, so more than COLS/2 lines is taller than square."
  (cond ((< cols nm-region-narrow-cols) 'narrow)
        ((> (* 2 lines) cols) 'tall)
        ((< cols nm-region-wide-cols) 'slim)
        (t 'wide)))

(defun nm-region-default (region fn)
  "Make FN, which returns a buffer, what REGION shows unless pinned."
  (setf (alist-get region nm-region--defaults) fn))

(defun nm-region--leaves (&optional layout)
  "The leaves of LAYOUT (default: the shape's), in order.
Each is a region, or (one REGION...)."
  (let ((layout (or layout (alist-get nm-region-shape nm-region--shapes))))
    (if (or (symbolp layout) (eq (car layout) 'one)) (list layout)
      (mapcan (lambda (c) (nm-region--leaves (cadr c))) (cdr layout)))))

(defun nm-region--tab (leaf)
  "The region LEAF shows: itself, or of its regions the one ui/tab names."
  (cond ((symbolp leaf) leaf)
        ((car (memq (nm-get "ui/tab" 'region) (cdr leaf))))
        (t (cadr leaf))))

(defun nm-region-tap (label action &optional face)
  "LABEL as a target on a mode, header or tab line that calls ACTION."
  (let ((map (make-sparse-keymap)) (cmd (lambda () (interactive) (funcall action))))
    (dolist (line '(mode-line header-line tab-line)) (define-key map (vector line 'mouse-1) cmd))
    (propertize label 'face face 'keymap map 'mouse-face 'highlight)))

(defun nm-region-strip (&optional tabs)
  "The status strip: what each of `nm-region-strip-functions' says.
It is drawn once: beside the tabs (TABS) in a shape that has them, else in
the mode line."
  (if (eq (not tabs) (and (seq-some #'consp (nm-region--leaves)) t)) ""
    (mapconcat (lambda (f) (or (funcall f) "")) nm-region-strip-functions "")))

(defun nm-region-strip-add (fn)
  "Make FN, which returns a string or nil, a piece of the strip.
The strip is read again at every flush of the replica."
  (add-hook 'nm-region-strip-functions fn t)
  (add-hook 'nm-state-flush-hook #'nm-region--strip-changed)
  (unless (member '(:eval (nm-region-strip)) global-mode-string)
    (setq global-mode-string (append (ensure-list global-mode-string) '((:eval (nm-region-strip)))))))

(defun nm-region--strip-changed () "Draw the strip again." (force-mode-line-update t))

(defun nm-region--tabs (regions)
  "The tab line of the window that shows one of REGIONS: the tabs, the strip."
  (let ((on (window-parameter nil 'nm-region)))
    (concat (mapconcat (lambda (r)
                         (nm-region-tap (format " %s " (or (alist-get r nm-region-labels)
                                                           (capitalize (symbol-name r))))
                                        (lambda () (nm-region-show r))
                                        (if (eq r on) 'nm-button-on 'nm-button)))
                       regions " ")
            " " (nm-region-strip t))))

(defun nm-region--sizes (specs total)
  "The cells of each of SPECS (integer, float or t) out of TOTAL."
  (let* ((fixed (mapcar (lambda (s) (cond ((integerp s) s) ((floatp s) (round (* s total))))) specs))
         (rest (- total (apply #'+ (remq nil fixed)))))
    (mapcar (lambda (f) (or f rest)) fixed)))

(defun nm-region--build (layout window)
  "Split WINDOW as LAYOUT says and mark each leaf window with its region."
  (if (or (symbolp layout) (eq (car layout) 'one)) (set-window-parameter window 'nm-leaf layout)
    (let* ((h (eq (car layout) 'h)) (kids (cdr layout))
           (sizes (nm-region--sizes (mapcar #'car kids)
                                    (if h (window-total-width window) (window-total-height window)))))
      (while kids
        (let ((next (and (cdr kids)
                         (split-window window (car sizes) (if h 'right 'below)))))
          (nm-region--build (cadr (car kids)) window)
          (setq window next kids (cdr kids) sizes (cdr sizes)))))))

(defun nm-region-window (region)
  "The window showing REGION, or nil."
  (cl-find region (window-list nil 'no-minibuf) :key (lambda (w) (window-parameter w 'nm-region))))

(defun nm-region--parse (spec)
  "SPEC, \"NAME\" or \"NAME ARG\", as (NAME . ARG)."
  (let ((i (string-search " " spec)))
    (cons (intern (substring spec 0 i)) (and i (substring spec (1+ i))))))

(defvar nm-region-buffer-functions nil
  "Functions called with a region until one returns the buffer it shows.
They come before a pin or a default: a temporary view (a plan) uses them.")

(defun nm-region--buffer (region)
  "The buffer REGION shows: a function's, its pinned view, its default, else empty."
  (let* ((pin (nm-get "ui/regions" region)) (spec (and pin (nm-region--parse pin)))
         (default (alist-get region nm-region--defaults)))
    (cond ((run-hook-with-args-until-success 'nm-region-buffer-functions region))
          ((and spec (gethash (car spec) nm-view--defs)) (nm-view-open (car spec) (cdr spec)))
          (default (funcall default))
          (t (get-buffer-create (format "*nm:%s*" region))))))

(defun nm-region-update ()
  "The one function for every window change.
Lay the frame out as the shape says when a leaf has no window, then give
every leaf's window its region, tabs and buffer, and draw what the change
made visible."
  (let ((leaves (nm-region--leaves))
        (window (lambda (leaf) (cl-find leaf (window-list nil 'no-minibuf) :test #'equal
                                        :key (lambda (w) (window-parameter w 'nm-leaf))))))
    (unless (cl-every window leaves)
      (delete-other-windows)
      (nm-region--build (alist-get nm-region-shape nm-region--shapes) (frame-root-window)))
    (dolist (leaf leaves)
      (let* ((window (funcall window leaf)) (region (nm-region--tab leaf))
             (buf (nm-region--buffer region)))
        (set-window-parameter window 'nm-region region)
        (set-window-parameter window 'tab-line-format
                              (and (consp leaf) `(:eval (nm-region--tabs ',(cdr leaf)))))
        (unless (eq (window-buffer window) buf) (set-window-buffer window buf))))
    (nm-view-flush)))

(defun nm-region-show (region)
  "Bring REGION forward where the shape draws it as a tab, and lay out.
Nil when the shape has no such region."
  (when (memq region (flatten-tree (nm-region--leaves)))
    (nm-ui-set "tab" `((region . ,region)))
    (nm-region-update)
    t))

(defun nm-region-next ()
  "Show the next tab of a shape that has tabs."
  (interactive)
  (let ((leaf (seq-find #'consp (nm-region--leaves))))
    (when leaf (nm-region-show (or (cadr (memq (nm-region--tab leaf) leaf)) (cadr leaf))))))

(defun nm-region--shape (shape)
  "Make SHAPE the shape, in the document ui/shape too: a view may draw by it."
  (setq nm-region-shape shape)
  (nm-ui-set "shape" `((name . ,shape))))

(defun nm-region-apply (&optional shape)
  "Lay the frame out as SHAPE (default: the current one), from scratch."
  (interactive)
  (when shape (nm-region--shape shape))
  (delete-other-windows)
  (nm-region-update))

(defun nm-region-reset ()
  "Forget every pin and lay the frame out from the frame's size."
  (interactive)
  (nm-ui-set "regions" nil)
  (nm-region-apply (nm-region-shape-for (frame-width) (frame-height))))

(defun nm-region-focused-p () "Non-nil while the focus shape is on." (eq nm-region-shape 'focus))

(defun nm-region-focus-toggle ()
  "Hide the side regions and keep the transcript and foot; again, restore.
Leaving focus picks the shape from the frame's size now, so a resize while
focused is not lost."
  (interactive)
  (nm-region-apply (if (nm-region-focused-p)
                       (nm-region-shape-for (frame-width) (frame-height))
                     'focus))
  (message "Focus %s" (if (nm-region-focused-p) "on" "off")))

(defun nm-region--focus-strip () "The strip piece while focused." (and (nm-region-focused-p) " [focus]"))
(nm-region-strip-add #'nm-region--focus-strip)

(defun nm-region--resized (frame)
  "Lay FRAME out again when its size calls for another shape.
Focus keeps its shape through resizes."
  (when (and (eq frame (selected-frame)) (not noninteractive) (not (nm-region-focused-p)))
    (let ((shape (nm-region-shape-for (frame-width frame) (frame-height frame))))
      (unless (eq shape nm-region-shape) (nm-region-apply shape)))))

(defun nm-region-follow-size ()
  "Choose the shape from the frame's size now and at every resize."
  (add-hook 'window-size-change-functions #'nm-region--resized)
  (nm-region--shape (nm-region-shape-for (frame-width) (frame-height))))

(defun nm-region-pin (region view &optional arg)
  "Pin VIEW, with ARG when it has one, to REGION; nil VIEW unpins."
  (nm-ui-set "regions" (append (and view `((,region . ,(concat (symbol-name view)
                                                               (and arg (concat " " arg))))))
                               (cl-remove region (nm-get "ui/regions") :key #'car)))
  (nm-region-update))

(defun nm-region-of (&optional window)
  "The region WINDOW (default: selected) shows, as a region or as an area of one."
  (let ((w (or window (selected-window))))
    (or (window-parameter w 'nm-region) (window-parameter w 'nm-area))))

(defun nm-region-split (side)
  "Split the selected region window toward SIDE (`right' or `below').
Select the new area.
Every region splits both ways.  The area shows what its parent shows and is
its own window: the picker changes its view alone, `nm-region-close-area'
removes it, and `nm-region-apply' lays the shape out afresh."
  (let* ((window (selected-window))
         (region (or (nm-region-of window) (user-error "This window is not a region")))
         (new (let ((ignore-window-parameters t)) (split-window window nil side))))
    (set-window-parameter new 'nm-area region)
    (set-window-buffer new (window-buffer window))
    (select-window new)))

(defun nm-region-work ()
  "Go to the work region: select its window, or bring its tab forward."
  (interactive)
  (if-let* ((w (nm-region-window 'work))) (select-window w)
    (or (nm-region-show 'work) (user-error "This shape has no work region"))))

(defun nm-region-split-right () "Split the region window side by side." (interactive) (nm-region-split 'right))
(defun nm-region-split-below () "Split the region window one above the other." (interactive) (nm-region-split 'below))

(defun nm-region-close-area ()
  "Delete the selected window when it is an area made by a split."
  (interactive)
  (unless (window-parameter nil 'nm-area) (user-error "This window is a region, not an area"))
  (delete-window))

(defun nm-region-pick ()
  "Choose the view the selected window shows.
A region window pins it to its region; an area (from a split) shows it alone."
  (interactive)
  (let* ((region (or (nm-region-of) (user-error "This window is not a region")))
         (choices (mapcan (lambda (v) (or (mapcar (lambda (a) (format "%s %s" v a)) (nm-view-args v))
                                          (list (symbol-name v))))
                          (nm-view-names)))
         (pick (nm-region--parse (completing-read (format "View for %s: " region) choices nil t))))
    (if (window-parameter nil 'nm-area)
        (set-window-buffer nil (nm-view-open (car pick) (cdr pick)))
      (nm-region-pin region (car pick) (cdr pick)))))

(provide 'nm-region)
;;; nm-region.el ends here
