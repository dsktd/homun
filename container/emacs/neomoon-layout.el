;;; neomoon-layout.el --- Neomoon's four regions, the only code that arranges windows -*- lexical-binding: t -*-

;; Four regions in one frame, placed by the frame's shape:
;;
;;   landscape                     portrait              narrow
;;   +------------+-----------+    +-----------------+   +----------------+
;;   | transcript | stage     |    | transcript      |   | stage (marquee)|
;;   |            |  (2/3)    |    +-----------------+   +----------------+
;;   |            +-----------+    | compose         |   | transcript     |
;;   +------------+ board     |    +-----------------+   +----------------+
;;   | compose    |  (1/3)    |    | stage           |   | compose        |
;;   +------------+-----------+    +-----------------+   +----------------+
;;                                 | board (1/4)     |
;;                                 +-----------------+
;;
;; A frame under `neomoon-layout-short-height' lines has the transcript over the compose box (compact), with the board right of the compose box from 1060 px (compact-board).  The shape is a pure function of columns, lines and pixel ratio, with a margin on each threshold.
;;
;; The portrait board takes a quarter of the frame (`neomoon-layout-board-toggle' folds it to one line); the narrow
;; stage is one line (the marquee) until `neomoon-layout-marquee-toggle' opens it.
;;
;; `neomoon-layout-apply' builds it.  Each window carries a `neomoon-region' parameter and is
;; dedicated to it: a `display-buffer-alist' rule sends a buffer to the window of its region
;; (`neomoon-layout-regions') and never anywhere else.  Other code shows a buffer in a region
;; with `neomoon-layout-show' and finds a region's window with `neomoon-layout-window'; it
;; never splits, deletes or sizes windows itself.  Every region is an ordinary window, so the
;; user splits any of them both ways (C-x 2, C-x 3, SPC w s, SPC w v): the split-off window
;; is an area (see "Areas" below) that shows any view the picker gives it.
;;
;; With `neomoon-layout-lock' (the default) the regions are locked against slips of the hand:
;; the transcript, the board and the compose box are strongly dedicated, so C-x b and a
;; click on a mode line cannot put another buffer there; no region window can be deleted;
;; and the mode lines have no mouse bindings.
;;
;; The frame's shape is picked again once a resize has held still for
;; `neomoon-layout-settle-seconds', with a margin around each threshold (hysteresis); a
;; resize that keeps the shape only scales the regions to their remembered proportions.
;; `neomoon-layout-focus-toggle' hides all but the transcript and the compose box.
;;
;; The names of claude-layout.el (slots main, compose, board, slate) still work: see there.

(require 'neomoon-paths)
(require 'cl-lib)
(require 'neomoon-compat)
(require 'widgetry-click)
(require 'neomoon-data)
(require 'neomoon-sched)
(require 'neomoon-apps)
(require 'seq)
(require 'subr-x)

(defgroup neomoon-layout nil "The Neomoon window layout." :group 'tools)

(defcustom neomoon-layout-right-width 0.32
  "Fraction of the frame width taken by the stage, full height on the right,
landscape."
  :type 'float)

(defcustom neomoon-layout-board-width 0.19
  "Fraction of the frame width taken by the board, full height on the left,
landscape."
  :type 'float)

(defcustom neomoon-layout-compose-lines 8
  "Height of the compose window in lines."
  :type 'integer)

(defcustom neomoon-layout-rest-height 0.45
  "Fraction of the frame height taken by everything below the compose box (stage,
board), portrait."
  :type 'float)

(defconst neomoon-layout-regions
  '((dock . "\\`\\*\\(?:homun\\|neomoon\\): dock\\*\\'")
    (foot . "\\`\\*homun: foot\\*\\'")
    (transcript . "\\`\\*\\(?:transcript: \\|claude-follow\\|claude-agent: \\|claude-run\\*\\|claude-task\\*\\|homun updates\\*\\|homun for you\\*\\|past: \\)")
    (compose . "\\`\\*claude-compose")
    (board . "\\`\\*claude-board\\*\\'")
    (stage . "\\`\\*\\(?:homun\\*\\'\\|neomoon-stage\\|neomoon-ask\\*\\|homun: activity\\|stage \\|claude\\(?: run\\*\\|-events\\*\\|-update\\*\\| agent\\*\\| todos\\*\\| ask \\| report: \\| review \\)\\|source: \\)"))
  "Which buffers (by name regexp) belong in which region.
A defconst, so loading the file again replaces a stale value in a running
daemon.")

(defcustom neomoon-layout-foot-lines 1
  "Lines of the foot window, the status line at the very bottom of the narrow and
portrait layouts (1 to 6).  A taller one lifts the compose box higher up a
portrait monitor.  Wide layouts have no foot."
  :type '(restricted-sexp :match-alternatives
                          ((lambda (n) (and (integerp n) (<= 1 n 6))))))

(defun neomoon-layout-foot-height ()
  "`neomoon-layout-foot-lines' held to the range 1 to 6."
  (max 1 (min 6 (if (integerp neomoon-layout-foot-lines) neomoon-layout-foot-lines 1))))

(defvar neomoon-layout--force-shape nil
  "Non-nil: the shape `neomoon-layout--pick' answers whatever the frame.
This is the peek's.")

(defvar neomoon-layout--peek nil
  "Non-nil while the peek shows the other regions (`neomoon-layout-peek.el').")

(defconst neomoon-layout-old-names '((main . transcript) (slate . stage))
  "Slot names of claude-layout.el and the region each now names.")

(defcustom neomoon-layout-narrow-width 1440
  "Frames narrower than this many logical pixels get the narrow layout (stage as a
marquee).  1440: the user's Neomacs frame is 1274x1432 px and wants it (160
columns of 9 px)."
  :type 'integer)

(defcustom neomoon-layout-narrow-margin 72
  "Pixels past `neomoon-layout-narrow-width' a resize must go before the layout
changes.
A wide layout turns narrow below width - margin, a narrow one wide above
width + margin."
  :type 'integer)

(defcustom neomoon-layout-short-height 1680
  "Frames shorter than this many logical pixels show only the transcript and the
compose box (the `compact' shape), when they are also narrow.  0 turns the rule
off.  1680: 80 lines of 21 px; the user's frame is 1432 px high and wants it."
  :type 'integer)

(defcustom neomoon-layout-compact-board-width 1060
  "Pixels of width from which a short, narrow frame also shows the board (the
`compact-board' shape: the compose box and the board share the bottom row).
Below it the frame is `compact'.  `neomoon-layout-narrow-margin' is the margin."
  :type 'integer)

(defcustom neomoon-layout-compact-board-share 0.34
  "Fraction of the bottom row the board takes in the `compact-board' shape."
  :type 'float)

(defcustom neomoon-layout-short-margin 168
  "Pixels past `neomoon-layout-short-height' a resize must go before the layout
changes.  A taller layout turns compact below height - margin (a first build:
below height), a compact one taller again above height + margin."
  :type 'integer)

(defcustom neomoon-layout-orientation 'auto
  "Which layout family Neomoon takes: `wide', `portrait', or `auto' by the
frame's pixel shape."
  :type '(choice (const auto) (const wide) (const portrait)))

(defcustom neomoon-layout-portrait-enter 1.15
  "Height / width (pixels) above which a wide layout turns portrait (`auto'
orientation)."
  :type 'float)

(defcustom neomoon-layout-portrait-leave 0.95
  "Height / width (pixels) below which a portrait layout turns wide (`auto'
orientation)."
  :type 'float)

(defcustom neomoon-layout-settle-seconds 1.0
  "Seconds a frame's size must stay put before the layout is picked or scaled
again."
  :type 'number)

(defcustom neomoon-layout-board-open-height 0.25
  "Fraction of the frame height of the portrait board, as built and when opened."
  :type 'float)

(defcustom neomoon-layout-marquee-open-height 0.5
  "Fraction of the frame height of the narrow stage when the marquee is opened."
  :type 'float)

(defcustom neomoon-layout-split-dp 600
  "Frame width in dp from which the phone shows two panes (the `medium' class and
up)."
  :type 'integer)

(defcustom neomoon-layout-split-margin 40
  "dp past `neomoon-layout-split-dp' a resize must go before the phone layout
changes."
  :type 'integer)

(defcustom neomoon-layout-split-right-width 0.45
  "Fraction of the frame width of the right pane of the phone's two-pane layout."
  :type 'float)

(defvar neomoon-layout-density nil
  "Pixels per dp of the display, or nil to measure it (Android: dpi / 160).")

(defvar neomoon-layout-phone-mode 'auto
  "The phone's layout choice: `auto' (by width), `single' or `split'.")

(defun neomoon-layout--density (frame)
  "Pixels per dp of FRAME's display."
  (or neomoon-layout-density
      (let* ((attrs (frame-monitor-attributes frame))
             ;; Android's mm-size is in hundredths of a mm (EmacsService.getScreenWidth)
             (mm (when-let* ((mm (car (alist-get 'mm-size attrs))))
                   (if (eq system-type 'android) (/ mm 100.0) mm)))
             (px (nth 2 (alist-get 'geometry attrs))))
        (if (and mm px (> mm 0)) (/ (/ px (/ mm 25.4)) 160.0) 2.625))))

(defun neomoon-layout-width-dp (&optional frame)
  "The pixel width of FRAME in dp."
  (let ((frame (or frame (selected-frame))))
    (/ (frame-pixel-width frame) (neomoon-layout--density frame))))

(defun neomoon-layout-width-class (&optional frame)
  "FRAME's width class: `compact' (under 600 dp), `medium' or `expanded' (840 dp)."
  (let ((dp (neomoon-layout-width-dp frame)))
    (cond ((< dp 600) 'compact) ((< dp 840) 'medium) (t 'expanded))))

(defvar neomoon-layout--state nil "The `window-state-get' of the saved layout.")
(defvar neomoon-layout--busy nil "Non-nil while the layout is being built or restored.")

(dolist (p '(neomoon-region neomoon-shape no-delete-other-windows neomoon-view neomoon-area))
  (add-to-list 'window-persistent-parameters (cons p 'writable)))

(defcustom neomoon-layout-other-region 'stage
  "Region for any other buffer displayed in a frame with the layout; nil keeps
Emacs's own rules for those.  Never the transcript: files, Magit, Help and the
rest go to the stage (without one, to a window that is no region's)."
  :type '(choice (const nil) symbol))

(defcustom neomoon-layout-other-ignore
  "\\`\\(?: \\|\\*\\(?:Completions\\|which-key\\|Messages\\|transient\\|Backtrace\\|Warnings\\|Minibuf\\|Echo\\)\\)"
  "Buffers never moved to `neomoon-layout-other-region' (internal and popup ones)."
  :type 'regexp)

(defun neomoon-layout--name (region)
  "REGION, an old slot name translated."
  (alist-get region neomoon-layout-old-names region))

(defun neomoon-layout-region (buffer)
  "The region of BUFFER (a buffer or its name), or nil.
In a frame with the layout, a buffer without a region of its own goes to
`neomoon-layout-other-region', unless it matches `neomoon-layout-other-ignore'."
  (let ((name (if (bufferp buffer) (buffer-name buffer) buffer)))
    (or (car (seq-find (lambda (r) (string-match-p (cdr r) name)) neomoon-layout-regions))
        (and neomoon-layout-other-region
             (not (string-match-p neomoon-layout-other-ignore name))
             (neomoon-layout--windows)
             neomoon-layout-other-region))))

;; What a region shows before it is filled: nothing to type into
(define-derived-mode neomoon-layout-placeholder-mode special-mode "Empty"
  "The buffer of a region that has nothing to show yet: read-only.")

(defconst neomoon-layout-placeholder-text "Nothing here yet: it fills when its view opens.\n"
  "The hint a region shows before it is filled; display only, never buffer text.")

(defun neomoon-layout--placeholder ()
  "The read-only, empty `*claude-layout*' buffer; its hint is an overlay string."
  (with-current-buffer (get-buffer-create "*claude-layout*")
    (unless (derived-mode-p 'neomoon-layout-placeholder-mode)
      (let ((inhibit-read-only t))
        (erase-buffer)
        (neomoon-layout-placeholder-mode)))
    (unless (overlays-in (point-min) (point-max))
      (overlay-put (make-overlay (point-min) (point-min) nil t)
                   'before-string
                   (propertize neomoon-layout-placeholder-text 'face 'shadow)))
    (current-buffer)))

(defun neomoon-layout--windows (&optional frame)
  "The region windows of FRAME as an alist (REGION . WINDOW)."
  (delq nil (mapcar (lambda (window)
                      (when-let* ((region (window-parameter window 'neomoon-region)))
                        (cons region window)))
                    (window-list frame 'no-minibuf))))

(defun neomoon-layout-window (region &optional frame)
  "The window of REGION in FRAME, or nil.  Old slot names (main, slate) work too."
  (cdr (assq (neomoon-layout--name region) (neomoon-layout--windows frame))))

;;;; Flanks: full-height regions beside the transcript

(defvar neomoon-layout-flank-function #'neomoon-layout--flanks
  "Function of a shape returning its flanks, the full-height regions split off
the left and right of the frame before the rest is built: ((REGION SIDE . WIDTH)
...), SIDE `left' or `right', WIDTH columns or a fraction of the frame.  They
are ordinary windows, so they split like any other.  A preset (the flanks lab)
replaces it, then rebuilds.")

(defun neomoon-layout--flanks (shape)
  "The wide layout's flanks: the board on the left, the stage on the right."
  (when (eq shape 'wide)
    `((board left . ,neomoon-layout-board-width)
      (stage right . ,neomoon-layout-right-width))))

(defun neomoon-layout--match (buffer _action)
  "Rule predicate: BUFFER has a region."
  (and (neomoon-layout-region buffer) t))

;;;; Areas: what a split of a region leaves

;; Like a Blender area, every layout window splits both ways: the region keeps its window, the
;; new one is an area, a plain window with the view picker, deletable, saved with the layout.

(defun neomoon-layout-areas (&optional frame)
  "The area windows of FRAME."
  (seq-filter (lambda (w) (window-parameter w 'neomoon-area)) (window-list frame 'no-minibuf)))

(defun neomoon-layout--marked (&optional frame)
  "The region and area windows of FRAME."
  (append (mapcar #'cdr (neomoon-layout--windows frame)) (neomoon-layout-areas frame)))

(defcustom neomoon-layout-split-commands
  '(split-window-below split-window-right split-window-vertically split-window-horizontally
    evil-window-split evil-window-vsplit +evil/window-split-and-follow +evil/window-vsplit-and-follow)
  "Commands whose split of a layout window makes an area.  A split made any other
way (a popup of `display-buffer') stays a plain window, which is no area."
  :type '(repeat symbol))

(defun neomoon-layout-split-area (window &optional size side plain)
  "Split WINDOW, a region or area (SIZE and SIDE as for `split-window'), and
return the new window, an area unless PLAIN."
  (let ((new (let ((ignore-window-parameters t)) (split-window window size side))))
    (unless plain
      (set-window-parameter new 'neomoon-area t)
      (set-window-parameter new 'neomoon-shape (window-parameter window 'neomoon-shape))
      (neomoon-layout--lock-window new))
    new))

(defun neomoon-layout--split-area (window size side)
  "The `split-window' parameter of region and area windows: an area only under a
command of `neomoon-layout-split-commands'."
  (neomoon-layout-split-area window size side
                             (not (memq this-command neomoon-layout-split-commands))))

;;;; The lock

(defcustom neomoon-layout-lock t
  "Non-nil locks the region windows: see the top of this file.  Setting it applies
at once."
  :type 'boolean)

(defvar-local neomoon-label-state nil
  "A mode-line construct: this buffer's state (redraw time, stale badge, update
status, scene flags), shown after the buffer name.  See docs/emacs-ui.md, window
labels.")
(put 'neomoon-label-state 'risky-local-variable t)

(defconst neomoon-layout-lock-mode-line
  '(" " (:propertize "%b" face mode-line-buffer-id) mode-line-process neomoon-label-state
    (:eval (when (mode-line-window-selected-p) mode-line-misc-info)))
  "The slim mode line of a region: the buffer's name and its `neomoon-label-state',
and the shared segments (`mode-line-misc-info': stall, unhandled, update and
the rest) on the selected window's line only, so there is one copy on screen.")

(defconst neomoon-layout-lock-regions
  '((transcript :dedicated t)
    (board :dedicated t)
    (compose :dedicated t)
    (stage :dedicated side)
    (dock :dedicated t :mode-line none)
    (foot :dedicated t :mode-line none))
  "What the lock does to each region: (REGION . PLIST) of :dedicated (the stage
keeps the soft dedication: any stage buffer may go there, through the dock,
and nothing else; the dock is strongly dedicated), and :mode-line (default
`neomoon-layout-lock-mode-line', locked or not; `buffer' leaves it to the
buffer).  The phone's transcript keeps its tabs there
\(`neomoon-layout--lock-window').")

(defun neomoon-layout--keep (_window)
  "The `delete-window' parameter of a locked region: the window stays."
  (message "The layout is locked: this window stays (the Layout setting unlocks it)"))

(defun neomoon-layout--dedicate (window)
  "Dedicate WINDOW to its region.
Locked: as `neomoon-layout-lock-regions' says.  Unlocked: softly, except the
transcript, which takes any buffer."
  (let ((region (window-parameter window 'neomoon-region)))
    (set-window-dedicated-p
     window (cond ((null region) nil)   ; an area takes any buffer
                  (neomoon-layout-lock
                   (plist-get (alist-get region neomoon-layout-lock-regions) :dedicated))
                  (t (and (not (eq region 'transcript)) 'side))))))

(defvar neomoon-layout-phone)

(defcustom neomoon-view-picker t
  "Non-nil: each desktop region window shows a view icon at the left of its
header line that opens the view picker (neomoon-picker.el), and no tab line.
The phone keeps its tabs."
  :type 'boolean)

(autoload 'neomoon-picker-header "neomoon-picker")
(autoload 'neomoon-picker "neomoon-picker" nil t)
(autoload 'neomoon-picker-restore "neomoon-picker")
(with-eval-after-load 'evil  ; SPC w e in Doom, whose SPC w is this map
  (define-key (symbol-value 'evil-window-map) "e" #'neomoon-picker))
(add-hook 'neomoon-layout-restored-hook
          (lambda () (when neomoon-view-picker (neomoon-picker-restore))))

(defun neomoon-picker-p (&optional region)
  "Non-nil when the view picker is on (for REGION: one that has the icon)."
  (and neomoon-view-picker (not neomoon-layout-phone)
       (not (memq region '(compose dock foot)))))

(defvar neomoon-layout-phone-header nil
  "On the phone: the header line of the main window (the strip), or nil.")

(defun neomoon-layout--lock-window (window)
  "Give region WINDOW what `neomoon-layout-lock' asks for now, or take it away."
  (let* ((region (window-parameter window 'neomoon-region))
         (shape (window-parameter window 'neomoon-shape))
         (spec (alist-get region neomoon-layout-lock-regions)))
    (neomoon-layout--dedicate window)
    (set-window-parameter window 'header-line-format
                          (and (neomoon-picker-p region) '(:eval (neomoon-picker-header))))
    (set-window-parameter window 'tab-line-format
                          (cond ((neomoon-picker-p) nil)
                                ((and (eq shape 'narrow)
                                      (not neomoon-layout-phone) ; the phone's tabs are its mode line
                                      (not (eq region 'compose)))
                                 '(:eval (neomoon-layout-narrow-tabs)))
                                ;; the wide stage has no dock window: its dock is its tab line
                                ((and (eq region 'stage) (eq shape 'wide))
                                 '(:eval (neomoon-dock-line)))))
    (set-window-parameter window 'split-window #'neomoon-layout--split-area)
    (set-window-parameter window 'delete-window
                          (and neomoon-layout-lock region #'neomoon-layout--keep))
    (set-window-parameter window 'no-other-window (and (memq region '(dock foot)) t))
    (set-window-parameter window 'mode-line-format
                          (let ((line (or (plist-get spec :mode-line) neomoon-layout-lock-mode-line)))
                            (cond ((eq line 'buffer) nil)
                                  ;; the wide layout's transcript has none: compose's line
                                  ;; below it carries the shared segments
                                  ((and (eq region 'transcript) neomoon-layout-lock
                                        (eq shape 'wide))
                                   'none)
                                  (t line))))
    (when neomoon-layout-phone
      (set-window-parameter window 'mode-line-format
                            (if (eq region 'transcript) '(:eval (neomoon-layout-narrow-tabs)) 'none))
      (when (eq region 'transcript)
        (set-window-parameter window 'header-line-format neomoon-layout-phone-header)))))

(defun neomoon-layout-lock-apply (&optional lock)
  "Lock or unlock every region window of every frame as `neomoon-layout-lock' says.
With LOCK (`on' or `off') as that says instead."
  (let ((neomoon-layout-lock (pcase lock ('on t) ('off nil) (_ neomoon-layout-lock))))
    (dolist (frame (frame-list))
      (mapc #'neomoon-layout--lock-window (neomoon-layout--marked frame)))
    (force-mode-line-update t)))

(add-variable-watcher
 'neomoon-layout-lock
 (lambda (_symbol value operation where)
   (when (and (eq operation 'set) (null where))
     (neomoon-layout-lock-apply (if value 'on 'off)))))

(defun neomoon-layout-show (buffer window)
  "Show BUFFER in WINDOW whatever its dedication, which it keeps; return WINDOW.
For Neomoon's own code: a locked region refuses a plain `set-window-buffer'."
  (let ((dedicated (window-dedicated-p window)))
    (set-window-dedicated-p window nil)
    (set-window-buffer window buffer)
    (if (window-parameter window 'neomoon-region)
        (neomoon-layout--dedicate window)
      (set-window-dedicated-p window dedicated))
    window))

(defun neomoon-layout-pop (buffer)
  "Show BUFFER in the window of its region, select it and return BUFFER.
Nil when the frame has no window for that region."
  (when-let* ((window (neomoon-layout-window (neomoon-layout-region buffer))))
    (neomoon-layout-show buffer window)
    (select-window window)
    buffer))

(defun neomoon-layout-clear (window)
  "Blank region WINDOW (it shows the placeholder buffer)."
  (neomoon-layout-show (neomoon-layout--placeholder) window))

;;;; Closing a buffer keeps the window of its region

(defun neomoon-layout--default-buffer (region)
  "What REGION shows when its buffer goes: the stage default, else the placeholder."
  (or (and (eq region 'stage) (require 'neomoon-stage-store nil t)
           (fboundp 'neomoon-stage-default-buffer)
           (ignore-errors (neomoon-stage-default-buffer)))
      (neomoon-layout--placeholder)))

(defun neomoon-layout-window-region (window)
  "The region WINDOW is, or nil."
  (car (rassq window (neomoon-layout--windows (window-frame window)))))

(defun neomoon-layout-vacate (window &optional buffer)
  "Take BUFFER (default: WINDOW's) out of region WINDOW, keeping the window.
It shows the buffer this window showed before that is of the same region, else
the region's default one."
  (let* ((buffer (or buffer (window-buffer window)))
         (region (neomoon-layout-window-region window))
         (next (or (seq-some (lambda (e)
                               (let ((b (car e)))
                                 (and (buffer-live-p b) (not (eq b buffer))
                                      (not (string-prefix-p " " (buffer-name b)))
                                      (eq region (neomoon-layout-region b))
                                      b)))
                             (window-prev-buffers window))
                   (neomoon-layout--default-buffer region))))
    (when (eq next buffer) (setq next (neomoon-layout--placeholder)))
    (neomoon-layout-show next window)))

(defun neomoon-layout--quit-window (orig &optional kill window)
  "Around `quit-window': a region's window stays and shows another buffer."
  (let ((window (window-normalize-window window t)))
    (if (and (neomoon-layout-window-region window) (not (window-minibuffer-p window)))
        (let ((buffer (window-buffer window)))
          (neomoon-layout-vacate window buffer)
          (when kill (kill-buffer buffer))
          nil)
      (funcall orig kill window))))

(defun neomoon-layout--kill-buffer ()
  "In `kill-buffer-hook': no region window loses its window with its buffer."
  (let ((buffer (current-buffer)))
    (dolist (window (get-buffer-window-list buffer nil t))
      (when (neomoon-layout-window-region window)
        (neomoon-layout-vacate window buffer)))))

(advice-add 'quit-window :around #'neomoon-layout--quit-window)
(add-hook 'kill-buffer-hook #'neomoon-layout--kill-buffer)

;;;; Detail views: one way in, one way back

(defvar-local neomoon-layout--detail-return nil
  "In a detail buffer: (STATE . REGION), the frame layout before it opened and the
region of the window that showed it.")

(defun neomoon-layout-detail-open (buffer)
  "Show detail BUFFER in the selected window and select it.
In a frame with the layout, remember it whole for `neomoon-layout-detail-back'."
  (let ((state (and (neomoon-layout--windows)
                    (cons (window-state-get (frame-root-window) t)
                          (window-parameter (selected-window) 'neomoon-region)))))
    (with-current-buffer buffer
      (setq neomoon-layout--detail-return (or state neomoon-layout--detail-return)))
    (if (and state (window-parameter (selected-window) 'neomoon-region))
        (select-window (neomoon-layout-show buffer (selected-window)))
      (pop-to-buffer-same-window buffer))
    buffer))

(defun neomoon-layout-detail-back ()
  "Leave the detail in the current buffer: restore the layout it replaced
(transcript, compose, focus), then kill the buffer; without one, `quit-window'."
  (interactive)
  (let ((buffer (current-buffer)))
    (if-let* ((saved neomoon-layout--detail-return)
              ((neomoon-layout--windows)))
        (let ((neomoon-layout--busy t) (ignore-window-parameters t))
          (neomoon-layout--state-put (car saved))
          (when-let* ((window (and (cdr saved) (neomoon-layout-window (cdr saved)))))
            (select-window window))
          (kill-buffer buffer))
      (quit-window t))))

;;;; For the rest of Neomoon: every window change goes through here

(defconst neomoon-layout-fallback
  '((stage (side . right) (slot . 0) (window-width . 0.35))
    (compose (side . bottom) (slot . 0) (window-height . 8))
    (board (side . bottom) (slot . 1) (window-height . 8)))
  "Where a region's buffer goes in a frame without the layout: side window
parameters.")

(defun neomoon-layout-place (buffer &optional select)
  "Show BUFFER in the window of its region; in a frame without the layout, in the
side window `neomoon-layout-fallback' gives that region.  Select it with SELECT;
return the window."
  (let* ((display-buffer-overriding-action nil)
         (region (neomoon-layout-region buffer))
         (window (if (neomoon-layout--windows)
                     (neomoon-layout--display buffer nil)
                   (display-buffer
                    buffer (if-let* ((side (alist-get region neomoon-layout-fallback)))
                               `((display-buffer-reuse-window display-buffer-in-side-window)
                                 ,@side (window-parameters (no-delete-other-windows . t)))
                             '(display-buffer-reuse-window))))))
    (when (and select window) (select-window window))
    window))

(defun neomoon-layout-side (buffer &optional select)
  "Show BUFFER in the stage region (a right side window without the layout); see
`neomoon-layout-place'."
  (let ((neomoon-layout-regions (cons (cons 'stage (regexp-quote (buffer-name (get-buffer buffer))))
                                    neomoon-layout-regions)))
    (neomoon-layout-place buffer select)))

(defun neomoon-layout-beside (buffer &optional frame)
  "Show BUFFER in FRAME (default: the selected one) beside the selected window,
without selecting it: a window already showing it, another window, else a new
split."
  (with-selected-frame (or frame (selected-frame))
    (display-buffer buffer '((display-buffer-reuse-window display-buffer-use-some-window
                              display-buffer-pop-up-window)
                             (inhibit-same-window . t) (reusable-frames . nil)))))

(defun neomoon-layout-other-window (&optional here)
  "A window of the frame other than HERE (default: the selected one), split off
when none."
  (let ((here (or here (selected-window))))
    (or (seq-find (lambda (w) (not (eq w here))) (window-list nil 'never here))
        (split-window-sensibly here)
        (split-window here nil 'right))))

(defun neomoon-layout-close (window)
  "Take WINDOW away: a region window goes blank, any other window closes."
  (if (window-parameter window 'neomoon-region)
      (neomoon-layout-clear window)
    (ignore-errors (delete-window window))))

(defun neomoon-layout-point (window pos &optional start noforce vscroll)
  "Put WINDOW's point at POS (nil leaves it); with START, its first visible
position
\(NOFORCE as for `set-window-start'), and with VSCROLL the pixel offset of that
line."
  (when start (set-window-start window start noforce))
  (when (and start vscroll) (set-window-vscroll window vscroll t))
  (when pos (set-window-point window pos)))

(defun neomoon-layout-tail (window)
  "Put WINDOW at the end of its buffer, the last line at the bottom.
An end that is already (even partly) visible leaves the window exactly as it is:
no recenter, no new start, vscroll kept."
  (let ((end (with-current-buffer (window-buffer window) (point-max))))
    (unless (pos-visible-in-window-p end window t)
      (set-window-point window end)
      (with-selected-window window (recenter -1)))))

(defun neomoon-layout-mark-window (window key value)
  "Set WINDOW's parameter KEY to VALUE, for code that tags its own windows."
  (set-window-parameter window key value))

(defun neomoon-layout--display (buffer _alist)
  "`display-buffer' action: BUFFER into the window of its region, else nothing
moves.
Returns nil when the frame has no layout at all, so other rules apply."
  (let* ((region (neomoon-layout-region buffer))
         (windows (neomoon-layout--windows)))
    ;; the dock buffer has no place without its window: other rules apply
    (when (and windows (or (not (eq region 'dock)) (assq 'dock windows)))
      (if-let* ((window (or (cdr (assq region windows))
                            ;; narrow: the board shares the transcript window
                            (and (or (eq region 'board) (and neomoon-layout-phone (eq region 'stage)))
                                 (when-let* ((main (cdr (assq 'transcript windows)))
                                             ((eq (window-parameter main 'neomoon-shape) 'narrow)))
                                   main)))))
          (if (eq (window-buffer window) buffer)
              window
            (neomoon-layout-show buffer window))
        (if (eq region neomoon-layout-other-region)
            ;; no stage: one window outside the regions, reused, never the transcript
            (let ((free (seq-find (lambda (w) (not (window-parameter w 'neomoon-region)))
                                  (window-list nil 'no-minibuf))))
              (if free
                  (progn (set-window-buffer free buffer) free)
                (display-buffer-pop-up-window buffer nil)))
          (user-error "Layout: no %s window for %s%s"
                      region (if (bufferp buffer) (buffer-name buffer) buffer)
                      (neomoon-key-hint " (SPC o c l restores it)")))))))

(declare-function neomoon-key-hint "claude")

(defun neomoon-layout--install ()
  "Put the routing rules first in `display-buffer-alist' (and Doom's popup copy).
One rule: a buffer with a region goes to that region's window.  The side-window
rules of an older layout (`homun-side') are dropped."
  (let* ((rules '((neomoon-layout--match neomoon-layout--display)))
         (ours (lambda (r) (or (memq (car-safe r) '(neomoon-layout--match claude-layout--match))
                               (assq 'homun-side (cddr r))))))
    (setq display-buffer-alist (append rules (seq-remove ours display-buffer-alist)))
    (when (boundp '+popup--display-buffer-alist)
      (setq +popup--display-buffer-alist
            (append rules (seq-remove ours +popup--display-buffer-alist))))))

(neomoon-layout--install)
(with-eval-after-load 'popup (neomoon-layout--install))
(add-hook 'after-init-hook #'neomoon-layout--install 90)
(add-hook 'emacs-startup-hook #'neomoon-layout--install 90)

(defun neomoon-layout--mark (window region shape)
  "Give WINDOW its REGION in a layout of SHAPE: parameters, dedication and lock."
  (set-window-parameter window 'neomoon-region region)
  (set-window-parameter window 'neomoon-shape shape)
  (set-window-parameter window 'no-delete-other-windows t)
  (neomoon-layout--lock-window window)
  (window-preserve-size window nil t)
  (window-preserve-size window t t))

;;;; Narrow: the board and the todos as tabs of the transcript window

(defvar neomoon-layout-transcript-function
  (lambda () (require 'claude-compose) (require 'claude-transcript)
    (claude-transcript-open (claude-compose--main-file)))
  "Shows the main session's transcript in its region; a remote Neomoon has it
elsewhere.")

(defconst neomoon-layout-narrow-views
  '(("Transcript" . (lambda () (funcall neomoon-layout-transcript-function)))
    ("Board" . (lambda () (require 'claude-board) (claude-board)))
    ("Live" . (lambda () (when-let* ((buf (neomoon-apps-first 'stage-livepage))) (neomoon-layout-place buf))))
    ("Stage" . neomoon-layout-marquee-toggle)
    ("Todos" . (lambda () (require 'claude-todos) (claude-todos))))
  "The tabs of the narrow layout: (NAME . FUNCTION) showing that view.")

(defun neomoon-layout-narrow-view (name)
  "Show the view NAME of `neomoon-layout-narrow-views'."
  (interactive (list (completing-read "View: " (mapcar #'car neomoon-layout-narrow-views) nil t)))
  (let ((display-buffer-overriding-action nil))
    (funcall (cdr (assoc name neomoon-layout-narrow-views))))
  (when-let* ((main (neomoon-layout-window 'transcript)))
    (select-window main))
  (neomoon-layout--save))

(defun neomoon-layout--tab-view (event)
  "The name of the view whose tab EVENT hit, or nil.
Reads the tab's view property from the tab-line string of the event's own
position: the string at its offset, else the string object at `posn-point',
since a display that reports no usable string offset may still report one."
  (let* ((posn (event-start event))
         (string (posn-string posn))
         (text (car-safe string))
         (name (and (stringp text)
                    (seq-some (lambda (at)
                                (and (integerp at) (< -1 at (length text))
                                     (get-text-property at 'neomoon-view text)))
                              (list (cdr string) (posn-point posn))))))
    (and (stringp name) name)))

(defun neomoon-layout--tab-click (event)
  "Show the view whose tab was clicked (EVENT), from the clicked window."
  (interactive "e")
  (let ((window (posn-window (event-start event)))
        (name (neomoon-layout--tab-view event)))
    (when (window-live-p window) (select-window window))
    (if name (neomoon-layout-narrow-view name)
      (message "No tab under the click"))))

(defvar neomoon-layout-tab-extra ""
  "Text after the tabs of the narrow tab line: a status that must stay on screen.")

(defvar neomoon-layout-tabs-function nil
  "When non-nil, draws the narrow tab line in place of
`neomoon-layout-narrow-views' (the phone's tabs).")

(defun neomoon-layout-narrow-tabs ()
  "The tab line of the narrow transcript window: one tap target per view."
  (if neomoon-layout-tabs-function (funcall neomoon-layout-tabs-function)
  (concat (mapconcat
   (lambda (view)
     (let ((map (make-sparse-keymap)))
       (dolist (line '(tab-line mode-line header-line))
         (define-key map (vector line 'mouse-1) #'neomoon-layout--tab-click))
       (widgetry-click-bind map)
       (propertize (format " %s " (car view)) 'neomoon-view (car view) 'keymap map
                   'mouse-face 'highlight 'face 'tab-line-tab-inactive)))
   neomoon-layout-narrow-views " ")
   " " neomoon-layout-tab-extra)))

;;;; Picking the shape

;; The shape is a pure function of the frame's logical pixel width and height (and CURRENT, for the hysteresis): batch tests bind `frame-pixel-width' and `frame-pixel-height'.  The phone's narrow shape is already the transcript over the compose box, so the height rule only changes the desktop.
(defun neomoon-layout--short-p (frame current)
  "Non-nil when FRAME is too short for more than the transcript and the compose
box."
  (let ((rows (frame-pixel-height frame)))
    (and (> neomoon-layout-short-height 0)
         (if (memq current '(compact compact-board))
             (<= rows (+ neomoon-layout-short-height neomoon-layout-short-margin))
           (< rows (if current
                       (- neomoon-layout-short-height neomoon-layout-short-margin)
                     neomoon-layout-short-height))))))

(defun neomoon-layout--pick (&optional frame current)
  "The layout shape for FRAME now: `compact', `compact-board', `narrow',
`portrait' or `wide' (on the phone `narrow' or `split').
CURRENT is the shape built there, if any: each threshold then holds it until the
frame is past it by a margin, so a resize around a threshold does not flip it."
  (let* ((frame (or frame (selected-frame)))
         (columns (frame-pixel-width frame))
         (ratio (/ (float (frame-pixel-height frame)) (max 1 (frame-pixel-width frame)))))
    (cond (neomoon-layout--force-shape)
          ((and (not neomoon-layout-phone)
                (< columns (+ neomoon-layout-narrow-width neomoon-layout-narrow-margin))
                (neomoon-layout--short-p frame current))
           (if (if (eq current 'compact-board)
                   (>= columns (- neomoon-layout-compact-board-width neomoon-layout-narrow-margin))
                 (>= columns (+ neomoon-layout-compact-board-width (if current neomoon-layout-narrow-margin 0))))
               'compact-board 'compact))
          (neomoon-layout-phone
           (let ((dp (neomoon-layout-width-dp frame)))
             (if (pcase neomoon-layout-phone-mode
                   ('split t) ('single nil)
                   (_ (if (eq current 'split)
                          (>= dp (- neomoon-layout-split-dp neomoon-layout-split-margin))
                        (>= dp (+ neomoon-layout-split-dp (if current neomoon-layout-split-margin 0))))))
                 'split 'narrow)))
          ((if (eq current 'narrow)
               (<= columns (+ neomoon-layout-narrow-width neomoon-layout-narrow-margin))
             (< columns (if current
                            (- neomoon-layout-narrow-width neomoon-layout-narrow-margin)
                          neomoon-layout-narrow-width)))
           'narrow)
          ((eq neomoon-layout-orientation 'portrait) 'portrait)
          ((and (eq neomoon-layout-orientation 'auto)
                (if (eq current 'portrait)
                    (>= ratio neomoon-layout-portrait-leave)
                  (> ratio (if current neomoon-layout-portrait-enter 1.0))))
           'portrait)
          (t 'wide))))

(defun neomoon-layout--shape (&optional frame)
  "The shape of the layout built in FRAME, or nil when there is none."
  (when-let* ((main (neomoon-layout-window 'transcript frame)))
    (or (window-parameter main 'neomoon-shape) 'wide)))

(defun neomoon-layout--split (window size side)
  "Split WINDOW, the new window SIZE lines or columns on SIDE; return the new
window."
  (split-window window (- (max 1 size)) side))

;; The dock: a one-line window above the stage, the row of the stage's views
(declare-function neomoon-dock-show "neomoon-dock")
(declare-function neomoon-dock-line "neomoon-dock")
(declare-function neomoon-foot-show "neomoon-foot")
(defun neomoon-layout--dock (stage)
  "Split a one-line dock window off the top of STAGE; return ((dock . WINDOW))."
  (let ((window-min-height 1) (window-safe-min-height 1))
    (when-let* ((dock (ignore-errors (split-window stage -1 'above))))
      `((dock . ,dock)))))

;; The foot: the status line at the very bottom of the narrow and portrait layouts.  Cut off the frame first, so the other regions are built above it.
(defun neomoon-layout--foot (window shape)
  "Split the foot window off the bottom of WINDOW when SHAPE has one; return
\((foot . WINDOW)), nil without."
  (when (and (memq shape '(narrow portrait)) (not neomoon-layout-phone))
    (let ((window-min-height 1) (window-safe-min-height 1))
      (when-let* ((foot (ignore-errors
                          (split-window window (- (neomoon-layout-foot-height)) 'below))))
        `((foot . ,foot))))))

(defun neomoon-layout--ensure-foot ()
  "Give a narrow or portrait layout without a foot window one at the bottom (a
layout saved before the foot existed).  Return the new window, or nil."
  (when-let* (((memq (neomoon-layout--shape) '(narrow portrait)))
              ((not neomoon-layout-phone))
              ((not (neomoon-layout-window 'foot)))
              (foot (cdar (neomoon-layout--foot (frame-root-window) (neomoon-layout--shape)))))
    (neomoon-layout--mark foot 'foot (neomoon-layout--shape))
    foot))

;; Portrait stacks top to bottom: transcript, compose, then the rest (stage and board).  The rest is cut off the root first, so compose sits right under the transcript.
(defun neomoon-layout--rest (root)
  "Split the rest off the bottom of ROOT, `neomoon-layout-rest-height' of it.
Return its window."
  (neomoon-layout--split root (round (* neomoon-layout-rest-height (window-total-height root))) 'below))

(defun neomoon-layout--clear-sides ()
  "Close the side windows of the selected frame (an older layout made its regions
side windows), so a tree is built or a state put over plain windows."
  (let ((ignore-window-parameters t))
    (dolist (window (window-list nil 'no-minibuf))
      (when (and (window-live-p window) (window-parameter window 'window-side)
                 (cdr (window-list nil 'no-minibuf)))
        (delete-window window)))))

(defun neomoon-layout--build-wide (root)
  "The flanks of `neomoon-layout-flank-function' full height (the board left, the
stage right), the transcript over compose between them."
  (let* ((width (window-total-width root))
         (flanks (mapcar (pcase-lambda (`(,region ,side . ,size))
                           (cons region
                                 (neomoon-layout--split
                                  root (if (floatp size) (round (* size width)) size) side)))
                         (funcall neomoon-layout-flank-function 'wide)))
         (compose (neomoon-layout--split root neomoon-layout-compose-lines 'below)))
    `((transcript . ,root) (compose . ,compose) ,@flanks)))

(defun neomoon-layout--build-portrait (root)
  "Transcript, compose, stage, then the board
\(`neomoon-layout-board-open-height' of the frame), top to bottom."
  (let* ((height (window-total-height root))
         (rest (neomoon-layout--rest root))
         (compose (neomoon-layout--split root neomoon-layout-compose-lines 'below))
         (board (neomoon-layout--split rest (round (* neomoon-layout-board-open-height height))
                                     'below)))
    `((transcript . ,root) (compose . ,compose) (stage . ,rest) (board . ,board)
      ,@(neomoon-layout--dock rest))))

(defvar neomoon-layout-phone nil
  "Non-nil on the phone: no stage window, no mode lines.")

(defun neomoon-layout--build-narrow (root)
  "The stage as a one-line marquee over the transcript and the compose box.
On the phone there is no stage window: what waits on the user is the Now screen."
  (if neomoon-layout-phone
      (let ((compose (neomoon-layout--split root neomoon-layout-compose-lines 'below)))
        `((transcript . ,root) (compose . ,compose)))
    (let* ((main (split-window root 2 'below))
           (compose (neomoon-layout--split main neomoon-layout-compose-lines 'below)))
      `((stage . ,root) (transcript . ,main) (compose . ,compose)))))

(defun neomoon-layout--build-compact (root)
  "A short frame: the transcript over the compose box, nothing else."
  (let ((compose (neomoon-layout--split root neomoon-layout-compose-lines 'below)))
    `((transcript . ,root) (compose . ,compose))))

(defun neomoon-layout--build-compact-board (root)
  "A short frame: the transcript over a row of compose box and board."
  (let* ((compose (neomoon-layout--split root neomoon-layout-compose-lines 'below))
         (board (neomoon-layout--split compose (round (* neomoon-layout-compact-board-share
                                                       (window-total-width compose)))
                                     'right)))
    `((transcript . ,root) (compose . ,compose) (board . ,board))))

(defun neomoon-layout--build-split (root)
  "The phone unfolded: transcript over compose on the left, one pane on the right."
  (let* ((right (neomoon-layout--split root (round (* neomoon-layout-split-right-width
                                                    (window-total-width root)))
                                     'right))
         (compose (neomoon-layout--split root neomoon-layout-compose-lines 'below)))
    `((transcript . ,root) (compose . ,compose) (stage . ,right))))

(defun neomoon-layout--build ()
  "Split the selected frame into the regions of its shape, each showing a scratch
buffer."
  (let* ((ignore-window-parameters t)
         (placeholder (neomoon-layout--placeholder))
         (shape (neomoon-layout--pick)))
    (neomoon-layout--clear-sides)
    (dolist (window (window-list nil 'no-minibuf))
      (set-window-dedicated-p window nil)
      (dolist (p '(neomoon-region neomoon-shape claude-slot claude-narrow claude-portrait window-side window-slot
                   neomoon-area split-window no-delete-other-windows delete-window no-other-window
                   mode-line-format))
        (set-window-parameter window p nil)))
    ;; On a live window: the root of a split frame is an internal window, and
    ;; deleting the others of that keeps the whole old layout inside it
    (delete-other-windows (frame-first-window))
    (let* ((top (frame-root-window))
           (foot (neomoon-layout--foot top shape)))
      (pcase-dolist (`(,region . ,window)
                     (append (funcall (pcase shape
                                        ('portrait #'neomoon-layout--build-portrait)
                                        ('narrow #'neomoon-layout--build-narrow)
                                        ('compact #'neomoon-layout--build-compact)
                                        ('compact-board #'neomoon-layout--build-compact-board)
                                        ('split #'neomoon-layout--build-split)
                                        (_ #'neomoon-layout--build-wide))
                                      top)
                             foot))
        (set-window-buffer window placeholder)
        (neomoon-layout--mark window region shape)))
    ;; Apps add areas to the default preset here (the queues under the board)
    (neomoon-apps-run 'layout-built shape)))

(defun neomoon-layout-map (&optional frame)
  "The regions of FRAME's layout as text: shape, then REGION@COLUMN,LINE
WIDTHxHEIGHT for each, top to bottom and left to right.  Tests and `window_get'
read it."
  (when-let* ((shape (neomoon-layout--shape frame)))
    (concat (symbol-name shape) " "
            (mapconcat (lambda (r)
                         (pcase-let ((`(,l ,top ,_ ,_) (window-edges (cdr r))))
                           (format "%s@%d,%d %dx%d" (car r) l top
                                   (window-total-width (cdr r)) (window-total-height (cdr r)))))
                       (sort (neomoon-layout--windows frame)
                             (lambda (a b)
                               (let ((ea (window-edges (cdr a))) (eb (window-edges (cdr b))))
                                 (or (< (nth 1 ea) (nth 1 eb))
                                     (and (= (nth 1 ea) (nth 1 eb)) (< (car ea) (car eb)))))))
                       " "))))

;;;; Collapsed regions: the portrait board, the narrow marquee

(defun neomoon-layout--toggle-height (region open-fraction)
  "Open REGION's window to OPEN-FRACTION of the frame, or close it to one line."
  (let* ((window (or (neomoon-layout-window region) (user-error "No %s region here" region)))
         (open (> (window-body-height window) 1))
         (want (if open 1 (round (* open-fraction (window-total-height (frame-root-window))))))
         (window-size-fixed nil)
         (neomoon-layout--busy t))
    (window-preserve-size window nil nil)
    (window-resize window (window-resizable window (- want (window-body-height window)) nil t) nil t)
    (window-preserve-size window nil t)
    (unless open (select-window window))
    (neomoon-layout--remember (selected-frame))))

(defun neomoon-layout-board-toggle ()
  "Open the one-line board of the portrait layout, or close it again."
  (interactive)
  (unless (eq (neomoon-layout--shape) 'portrait)
    (user-error "The board is one line only in the portrait layout"))
  (neomoon-layout--toggle-height 'board neomoon-layout-board-open-height))

(defun neomoon-layout-marquee-toggle ()
  "Open the stage marquee of the narrow layout, or close it to one line."
  (interactive)
  (unless (eq (neomoon-layout--shape) 'narrow)
    (user-error "The stage is a marquee only in the narrow layout"))
  (neomoon-layout--toggle-height 'stage neomoon-layout-marquee-open-height))

;;;###autoload
(defun neomoon-layout-expand ()
  "Open or close the collapsed region of this shape: the portrait board, the narrow
marquee."
  (interactive)
  (pcase (neomoon-layout--shape)
    ('portrait (neomoon-layout-board-toggle))
    ('narrow (neomoon-layout-marquee-toggle))
    (_ (message "Nothing is collapsed in this layout"))))

;;;; Filling

(defvar neomoon-layout-stage-function nil
  "When non-nil, fills the stage region (the phone's right pane).")

(defvar neomoon-layout-compose-function #'claude-compose--show
  "Shows the compose box in its region; a remote Neomoon has its own.")

(defun neomoon-layout--fill (&optional only)
  "Show the regions' buffers; a region that cannot be filled says so and stays
empty.  With ONLY, a list of regions, fill just those."
  (let ((steps
         `((transcript . ,(lambda () (funcall neomoon-layout-transcript-function)))
           ,@(when (neomoon-layout-window 'board)
               `((board . ,(lambda () (require 'claude-board) (claude-board)))))
           ;; The phone has no stage window: what waits on the user is its Now screen
           ,@(when (or (neomoon-layout-window 'dock)
                   (and (neomoon-layout-window 'stage) (eq (neomoon-layout--shape) 'wide)))
               `((dock . ,(lambda () (require 'neomoon-dock) (neomoon-dock-show)))))
           ,@(when (neomoon-layout-window 'stage)
               `((stage . ,(or neomoon-layout-stage-function
                               (lambda () (require 'neomoon-stage-store)
                                 (neomoon-layout-side (neomoon-stage-default-buffer)))))))
           ,@(when (neomoon-layout-window 'foot)
               `((foot . ,(lambda () (require 'neomoon-foot) (neomoon-foot-show)))))
           (compose . ,(lambda () (funcall neomoon-layout-compose-function))))))
    (dolist (step steps)
      (condition-case err
          (when (or (null only) (memq (car step) only))
            (funcall (cdr step)))
        (error (message "Layout: %s region not filled: %s"
                        (car step) (error-message-string err)))))))

;;;###autoload
(defun neomoon-layout-apply (&optional default)
  "Build the default preset in the selected frame and save its sizes.
The layout the user arranged for this frame's shape
\(`neomoon-layout-saved-file') takes the place of the shipped default unless
DEFAULT; one that does not restore leaves the default."
  (interactive)
  (let ((neomoon-layout--busy t)
        (display-buffer-overriding-action nil))
    (neomoon-layout--install)
    (neomoon-layout--build)
    ;; Fill after the saved state is put back (or refused): it brings back the buffers
    ;; it was saved with, placeholders included, so each region gets its own view once
    (unless default (neomoon-layout--use-saved))
    (neomoon-layout--fill))
  (neomoon-layout--save)
  (when-let* ((window (neomoon-layout-window 'compose)))
    (select-window window)))

(defun neomoon-layout--plain-p (&optional frame)
  "Non-nil when every window of FRAME is a Neomoon region or area (no *Messages*,
popup or Debugger)."
  (cl-every (lambda (w) (or (window-parameter w 'neomoon-area)
                            (memq (window-parameter w 'neomoon-region)
                                  (mapcar #'car neomoon-layout-regions))))
            (window-list frame 'no-minibuf)))

(defun neomoon-layout--temporary-p ()
  "Non-nil while a temporary view (focus, zoom, plan) is on; it is never saved."
  (seq-some (apply-partially #'frame-parameter nil)
            '(neomoon-layout-focus neomoon-layout-zoom neomoon-layout-plan)))

(defun neomoon-layout--save ()
  "Remember the sizes and buffers of the layout of the selected frame."
  (when (and (not neomoon-layout--busy) (neomoon-layout--windows) (neomoon-layout--plain-p)
             (not (neomoon-layout--temporary-p)))
    (setq neomoon-layout--state (window-state-get (frame-root-window) t))
    (neomoon-layout--remember (selected-frame))))

;;;###autoload
(defvar neomoon-layout-restored-hook nil
  "Run after `neomoon-layout-restore' put a layout over the selected frame.")

(defun neomoon-layout-restore ()
  "Put the saved layout back in the selected frame; build it when none is saved.
Then run `neomoon-layout-restored-hook'."
  (interactive)
  (if (not neomoon-layout--state)
      (neomoon-layout-apply)
    (let ((neomoon-layout--busy t)
          (ignore-window-parameters t))
      (neomoon-layout--state-put neomoon-layout--state)
      (when (and (neomoon-layout--ensure-dock) (featurep 'neomoon-dock))
        (neomoon-dock-show))
      (neomoon-layout--fix-lines)
      (mapc #'neomoon-layout--lock-window (neomoon-layout--marked)))
    (if (and (neomoon-layout--plain-p) (neomoon-layout--sane-p)
             (eq (neomoon-layout--shape) (neomoon-layout--pick nil (neomoon-layout--shape))))
        (neomoon-layout--install)
      ;; A saved state with a window that is no region: forget it, build the layout
      (setq neomoon-layout--state nil)
      (neomoon-layout-apply)))
  (run-hooks 'neomoon-layout-restored-hook))

;;;; Resizes

(defvar neomoon-layout--fractions nil
  "Per frame, the region windows' sizes as fractions of the frame: (FRAME
. ((REGION W . H) ...)).")

(defun neomoon-layout--measure (frame)
  "The sizes of FRAME's region windows as fractions of its root window."
  (let ((root (frame-root-window frame)))
    (mapcar (lambda (r)
              (list (car r)
                    (/ (float (window-total-width (cdr r))) (window-total-width root))
                    (/ (float (window-total-height (cdr r))) (window-total-height root))))
            (neomoon-layout--windows frame))))

(defun neomoon-layout--remember (frame)
  "Keep the current proportions of FRAME's regions for the next resize."
  (setf (alist-get frame neomoon-layout--fractions) (neomoon-layout--measure frame))
  (setq neomoon-layout--fractions (seq-filter (lambda (e) (frame-live-p (car e)))
                                            neomoon-layout--fractions)))

(defun neomoon-layout--fixed-lines-p (window)
  "Non-nil when WINDOW keeps its lines on a resize: the compose box and a one-line
region."
  (or (eq (window-parameter window 'neomoon-region) 'compose)
      (<= (window-body-height window) 1)))

(defvar neomoon-layout-rescale-hook nil
  "Run with the frame after `neomoon-layout--rescale' gave its regions their sizes.")

(defun neomoon-layout--rescale (frame)
  "Give FRAME's region windows their remembered proportions again; the compose box
and collapsed regions keep their lines.  Only sizes change: buffers, point and
the selected window stay."
  (let ((root (frame-root-window frame))
        (neomoon-layout--busy t)
        (window-size-fixed nil))
    (dolist (entry (alist-get frame neomoon-layout--fractions))
      (when-let* ((window (neomoon-layout-window (car entry) frame)))
        (dolist (horizontal '(t nil))
          (unless (and (not horizontal) (neomoon-layout--fixed-lines-p window))
            (let* ((now (window-total-size window horizontal))
                   (want (round (* (if horizontal (nth 1 entry) (nth 2 entry))
                                   (window-total-size root horizontal))))
                   (delta (window-resizable window (- want now) horizontal t)))
              (unless (zerop delta)
                (ignore-errors (window-resize window delta horizontal t))))))))
    (neomoon-layout-fit-compose frame)
    (run-hook-with-args 'neomoon-layout-rescale-hook frame)))

(defun neomoon-layout-apply-widths ()
  "Resize every frame's board and stage to the width settings, no rebuild."
  (dolist (frame (frame-list))
    (let ((neomoon-layout--busy t) (all (window-total-width (frame-root-window frame))))
      (pcase-dolist (`(,region . ,width) `((board . ,neomoon-layout-board-width)
                                          (stage . ,neomoon-layout-right-width)))
        (when-let* ((w (neomoon-layout-window region frame)))
          (ignore-errors (window-resize w (- (round (* width all)) (window-total-width w)) t t))))
      (neomoon-layout--remember frame))))

(dolist (var '(neomoon-layout-board-width neomoon-layout-right-width))
  (add-variable-watcher var (lambda (&rest _) (neomoon-sched-after-idle 0 #'neomoon-layout-apply-widths 'layout-widths))))

(defun neomoon-layout-fit-compose (&optional frame)
  "Give FRAME's compose window room for `neomoon-layout-compose-lines' lines of its
text, measured in pixels: its header line, tab line and text scale take their
real height."
  (when-let* ((window (neomoon-layout-window 'compose frame)))
    (let* ((window-size-fixed nil)
           (neomoon-layout--busy t)
           (chrome (- (window-pixel-height window) (window-body-height window t)))
           (line (with-selected-window window (default-line-height)))
           (delta (window-resizable window (- (+ chrome (* neomoon-layout-compose-lines line))
                                             (window-pixel-height window))
                                    nil t t)))
      (unless (zerop delta)
        (ignore-errors (window-resize window delta nil t t))))))

(defun neomoon-layout--set-lines (window lines)
  "Move the edge of WINDOW that has a neighbour so it is LINES tall; size-fixed
and preserved sizes are not asked."
  (let ((delta (- lines (window-total-height window)))
        (below (window-in-direction 'below window t))
        (above (window-in-direction 'above window t)))
    (unless (zerop delta)
      (ignore-errors
        (cond (below (adjust-window-trailing-edge window delta nil))
              (above (adjust-window-trailing-edge above (- delta) nil)))))))

(defun neomoon-layout--fix-lines (&optional frame)
  "Give FRAME's fixed-height regions their lines after a state put scaled them.
`window-state-put' scales every window by the frame's size, so a layout saved
in a frame of another height comes back with a tall foot or marquee: the dock
gets one line, the foot its lines, and a collapsed narrow stage (under a
quarter of the marquee's open height) its two."
  (let ((root (frame-root-window frame))
        (neomoon-layout--busy t)
        (window-min-height 1) (window-safe-min-height 1)
        (window-size-fixed nil))
    (dolist (spec `((dock . 1) (foot . ,(neomoon-layout-foot-height))))
      (when-let* ((window (neomoon-layout-window (car spec) frame)))
        (neomoon-layout--set-lines window (cdr spec))))
    (when-let* ((stage (neomoon-layout-window 'stage frame))
                ((eq (neomoon-layout--shape frame) 'narrow))
                ((not neomoon-layout-phone))
                ((< (window-total-height stage)
                    (* 0.25 neomoon-layout-marquee-open-height (window-total-height root)))))
      (neomoon-layout--set-lines stage 2))))

(defun neomoon-layout--sane-p (&optional frame)
  "Non-nil when the transcript is the largest region window of FRAME, or the user
split windows into areas (an arrangement of their own)."
  (when-let* ((main (neomoon-layout-window 'transcript frame)))
    (let ((area (lambda (w) (* (window-total-width w) (window-total-height w)))))
      (or (neomoon-layout-areas frame)
          (seq-every-p (lambda (r) (<= (funcall area (cdr r)) (funcall area main)))
                   (neomoon-layout--windows frame))))))

;; Fold and unfold rebuild the windows: keep where each buffer was read
(defun neomoon-layout--keep-views (frame)
  "The point and window start of every buffer the transcript window shows or
showed, and of the other regions' buffers: ((BUFFER POINT START) ...)."
  (let (views)
    (dolist (r (neomoon-layout--windows frame))
      (let ((window (cdr r)))
        (push (list (window-buffer window) (window-point window) (window-start window)) views)
        (dolist (prev (window-prev-buffers window))
          (when (buffer-live-p (car prev))
            (push (list (car prev) (marker-position (nth 2 prev)) (marker-position (nth 1 prev)))
                  views)))))
    (nreverse views)))

(defun neomoon-layout--restore-views (frame views)
  "Put the points and starts of VIEWS back: shown buffers in their window, others
as the transcript window's previous buffers (so the Talk tab returns to them)."
  (let ((main (neomoon-layout-window 'transcript frame)))
    (dolist (view (reverse views))
      (pcase-let ((`(,buffer ,pos ,start) view))
        (when (buffer-live-p buffer)
          (if-let* ((window (get-buffer-window buffer frame)))
              (progn (set-window-point window pos)
                     (when (and start (<= start (with-current-buffer buffer (point-max))))
                       (set-window-start window start t)))
            (when (and main pos start)
              (set-window-prev-buffers
               main (cons (list buffer (set-marker (make-marker) start buffer)
                                (set-marker (make-marker) pos buffer))
                          (assq-delete-all buffer (copy-sequence (window-prev-buffers main))))))))))))

(defun neomoon-layout-phone-cycle ()
  "Cycle the phone layout: auto (by width), single column, two panes."
  (interactive)
  (setq neomoon-layout-phone-mode
        (pcase neomoon-layout-phone-mode ('auto 'single) ('single 'split) (_ 'auto)))
  (neomoon-layout--settled (selected-frame))
  (message "Layout: %s (%s)" neomoon-layout-phone-mode (neomoon-layout--shape)))

(defun neomoon-layout--settled (frame)
  "FRAME's size has stayed put: rebuild when its shape changed, else scale the
regions.
Focus mode (`neomoon-layout-focus-toggle') is left as it is."
  (when (and (frame-live-p frame) (not neomoon-layout--busy)
             (not (frame-parameter frame 'neomoon-layout-focus))
             (not (frame-parameter frame 'neomoon-layout-zoom)))
    (when-let* ((shape (neomoon-layout--shape frame)))
      (if (eq shape (neomoon-layout--pick frame shape))
          (neomoon-layout--rescale frame)
        (with-selected-frame frame
          ;; Focus stays in the region it was in
          (let ((region (window-parameter (frame-selected-window frame) 'neomoon-region))
                (kept (neomoon-layout--keep-views frame)))
            (neomoon-layout-apply)
            (neomoon-layout--restore-views frame kept)
            (when (and neomoon-layout-phone (eq (neomoon-layout--shape frame) 'narrow)
                       (boundp 'claude-phone-view) (not (eq claude-phone-view 'talk))
                       (fboundp 'claude-phone--view))
              (ignore-errors (claude-phone--view claude-phone-view)))
            (when-let* ((window (neomoon-layout-window (or region 'transcript) frame)))
              (select-window window)))))
      (neomoon-layout--remember frame))))

(defvar neomoon-layout--frame-sizes nil "Per frame, its pixel size when last seen.")

(defun neomoon-layout--size-change (frame)
  "After FRAME changed size: act once it has kept one size for
`neomoon-layout-settle-seconds'.
A window resized inside an unchanged frame (a dragged divider) is left alone."
  (when (and (not neomoon-layout--busy) (neomoon-layout--shape frame)
             (let ((size (cons (frame-pixel-width frame) (frame-pixel-height frame))))
               (unless (equal size (alist-get frame neomoon-layout--frame-sizes))
                 (setf (alist-get frame neomoon-layout--frame-sizes) size))))
    (let ((name (format "layout-settle-%s" frame)))
      (neomoon-sched-cancel name)
      (neomoon-sched-after-idle 0 (lambda () (neomoon-layout--settled frame)) name
                                :wait neomoon-layout-settle-seconds))))

(remove-hook 'window-size-change-functions 'claude-layout--size-change)
(add-hook 'window-size-change-functions #'neomoon-layout--size-change)

;;;; Focus: the transcript and the compose box alone

(declare-function neomoon-stage-default-buffer "neomoon-stage-store")
(declare-function claude-board "claude-board")
(declare-function claude-compose--main-file "claude-compose")
(declare-function claude-transcript-open "claude-transcript")
(declare-function claude-compose--show "claude-compose")

(defun neomoon-layout--build-focus ()
  "The focus shape: the transcript over the compose box, at its normal height.
The transcript window stays; the compose box shows what it showed."
  (let* ((compose-buffer (window-buffer (neomoon-layout-window 'compose)))
         (transcript (let ((window (neomoon-layout-window 'transcript)))
                       (delete-other-windows window)
                       window))
         (compose (neomoon-layout--split transcript neomoon-layout-compose-lines 'below)))
    (set-window-buffer compose compose-buffer)
    `((transcript . ,transcript) (compose . ,compose))))

(defun neomoon-layout--focus-enter (frame)
  "Replace the layout of FRAME by the focus shape and show the reading view."
  (let ((neomoon-layout--busy t)
        (ignore-window-parameters t))
    (set-frame-parameter frame 'neomoon-layout-focus
                         (window-state-get (frame-root-window frame) t))
    (select-window (neomoon-layout-window 'transcript frame))
    (pcase-dolist (`(,region . ,window) (neomoon-layout--build-focus))
      (neomoon-layout--mark window region 'focus))
    (neomoon-apps-run 'focus-open)))

(defun neomoon-layout--focus-leave (frame saved)
  "Put the SAVED window state back in FRAME, locks and all."
  (let ((neomoon-layout--busy t)
        (ignore-window-parameters t))
    (with-selected-frame frame (neomoon-layout--state-put saved))
    (set-frame-parameter frame 'neomoon-layout-focus nil)
    (mapc #'neomoon-layout--lock-window (neomoon-layout--marked frame))
    (run-at-time 0 nil #'neomoon-layout--settled frame)))

(defun neomoon-layout-focus-toggle ()
  "Show the transcript's reading view over the compose box alone (the `focus'
shape), or bring the layout back exactly as it was.
The frame keeps the layout it had in its `neomoon-layout-focus' parameter
meanwhile, and a resize does not pick the layout again until focus ends."
  (interactive)
  (let* ((frame (selected-frame))
         (saved (frame-parameter frame 'neomoon-layout-focus)))
    (when (frame-parameter frame 'neomoon-layout-zoom) (neomoon-layout-zoom-toggle))
    (cond
     (saved (neomoon-layout--focus-leave frame saved)
            (message "Layout back"))
     ((not (neomoon-layout--shape frame)) (user-error "No layout in this frame"))
     (t (neomoon-layout--focus-enter frame)
        (message "Focus: transcript and compose (the same key brings the rest back)")))))

;;;; Zoom: the selected window alone

(defconst neomoon-layout-zoom-mode-line
  '(" zoom " (:propertize "%b" face mode-line-buffer-id))
  "The mode line of a zoomed window.")

(defun neomoon-layout--zoom-leave (frame saved)
  "Put the SAVED window state back in FRAME, locks and all."
  (let ((neomoon-layout--busy t)
        (ignore-window-parameters t)
        (region (window-parameter (frame-selected-window frame) 'neomoon-region)))
    (with-selected-frame frame (neomoon-layout--state-put saved))
    (set-frame-parameter frame 'neomoon-layout-zoom nil)
    (mapc #'neomoon-layout--lock-window (neomoon-layout--marked frame))
    (when-let* ((window (and region (neomoon-layout-window region frame))))
      (select-window window))
    (run-at-time 0 nil #'neomoon-layout--settled frame)))

(defun neomoon-layout-zoom-toggle ()
  "Show the selected window alone in the frame, or bring the arrangement back.
Works with the layout lock on and with any buffer.  The frame keeps the
arrangement in its `neomoon-layout-zoom' parameter meanwhile, a resize does not
pick the layout again, and nothing is saved as the user's layout.  Restoring
puts back the windows with their point and scroll."
  (interactive)
  (let* ((frame (selected-frame))
         (saved (frame-parameter frame 'neomoon-layout-zoom)))
    (cond
     (saved (neomoon-layout--zoom-leave frame saved)
            (message "Layout back"))
     ((frame-parameter frame 'neomoon-layout-focus)
      (user-error "Leave focus first"))
     ((not (cdr (window-list frame 'no-minibuf)))
      (user-error "Only one window"))
     (t (let ((neomoon-layout--busy t)
              (ignore-window-parameters t)
              (window (frame-selected-window frame)))
          (set-frame-parameter frame 'neomoon-layout-zoom
                               (window-state-get (frame-root-window frame) t))
          (delete-other-windows window)
          (set-window-parameter window 'mode-line-format neomoon-layout-zoom-mode-line)
          (force-mode-line-update t))
        (message "Zoom (the same key brings the rest back)")))))

(defun neomoon-layout--after-resize(&rest _)
  "Save the layout after the user resized a window of it, and keep its proportions
for the next frame resize: a drag wins until the shape changes."
  (neomoon-layout--save)
  (unless neomoon-layout--busy
    (when (and (neomoon-layout--shape) (not (frame-parameter nil 'neomoon-layout-zoom)))
      (neomoon-layout--remember (selected-frame)))))

(dolist (f '(adjust-window-trailing-edge window-resize))
  (advice-remove f 'claude-layout--after-resize)
  (advice-add f :after #'neomoon-layout--after-resize))

(defcustom neomoon-layout-divider-width 8
  "Pixels of the draggable dividers between windows, right and bottom."
  :type 'integer)

(setq window-divider-default-places t
      window-divider-default-right-width neomoon-layout-divider-width
      window-divider-default-bottom-width neomoon-layout-divider-width)
;; Not on a touch screen: a finger on a divider starts a drag Emacs's touch-screen code cannot
;; follow (touch-screen-relative-xy on a bottom-divider posn), and the phone sizes its regions itself
(window-divider-mode (if (eq system-type 'android) -1 1))

;;;; Across an Emacs restart

(defvar neomoon-layout-state-file (neomoon-service-file "emacs/homun-layout-state.eld")
  "Where `neomoon-layout-save-to-file' keeps the layout for the next start.")

(defun neomoon-layout-save-to-file ()
  "Write the layout of the selected frame to `neomoon-layout-state-file'."
  (neomoon-layout--save)
  (when-let* ((state (or neomoon-layout--state
                         (and (neomoon-layout--plain-p) (window-state-get (frame-root-window) t)))))
    (neomoon-data-write-eld neomoon-layout-state-file state)))

(defun neomoon-layout--restore-from-file ()
  "After a restart: the first graphical frame gets the layout saved before it,
once."
  (when (and (file-readable-p neomoon-layout-state-file) (display-graphic-p))
    (let ((state (neomoon-data-read-eld neomoon-layout-state-file)))
      (delete-file neomoon-layout-state-file)
      (when state
        (setq neomoon-layout--state state)
        (neomoon-sched-after-idle 0 (lambda () (neomoon-sched-guard 'neomoon-layout-restore (neomoon-layout-restore)))
                                  'layout-restore)))))

(remove-hook 'server-after-make-frame-hook 'claude-layout--restore-from-file)
(add-hook 'server-after-make-frame-hook #'neomoon-layout--restore-from-file)

;;;; Arrangements that stay

(defvar neomoon-layout-saved-file (neomoon-service-file "emacs/homun-layout-saved.eld")
  "Per shape, the window state of the layout the user arranged:
\((SHAPE . STATE) ...).  Window shapes and buffer names only, never contents.")

(defun neomoon-layout--saved ()
  "The contents of `neomoon-layout-saved-file', nil when missing or unreadable."
  (neomoon-data-read-eld neomoon-layout-saved-file))

(defun neomoon-layout--regions-of-frame ()
  "The sorted region names of the selected frame's layout, the dock apart: a
layout saved before the dock existed gets one added."
  (sort (seq-remove (lambda (r) (memq r '(dock foot)))
                    (mapcar #'car (neomoon-layout--windows)))
        #'string<))

(defun neomoon-layout--ensure-dock ()
  "Give a portrait layout without a dock window one above its stage.
Return the new window, nil when none was needed or made.  The wide layout's
dock is the tab line of its stage window."
  (when-let* (((eq (neomoon-layout--shape) 'portrait))
              ((not (neomoon-layout-window 'dock)))
              (stage (neomoon-layout-window 'stage))
              (dock (cdar (neomoon-layout--dock stage))))
    (neomoon-layout--mark dock 'dock (neomoon-layout--shape))
    dock))

(defun neomoon-layout--state-put (state)
  "Put window STATE over the selected frame.  Its windows are undedicated first:
`window-state-put' reuses them for other buffers, and the saved state dedicates
its own windows again.
A split the state asks for can be refused: compose is one line of its own
smaller face, under the frame's line height.  `window-state-put' then hands that
leaf to the selected window, which shows and dedicates it before the leaf meant
for that window comes.  So a refused split is retried leaving the new window its
safe minimum, and one that still fails is an error, never a lost region."
  (neomoon-layout--clear-sides)
  ;; The window the state is put in keeps a parameter the state's leaf lacks:
  ;; a region's name would end up on an area
  (dolist (w (window-list nil 'never))
    (set-window-dedicated-p w nil)
    (dolist (p '(neomoon-region neomoon-area neomoon-view)) (set-window-parameter w p nil)))
  (let ((split (symbol-function 'split-window-no-error))
        ;; no-delete-other-windows would keep the old regions beside the state
        (ignore-window-parameters t))
    (cl-letf (((symbol-function 'split-window-no-error)
               (lambda (&optional window size side pixelwise)
                 (or (funcall split window size side pixelwise)
                     (funcall split window
                              (- (window-size window side pixelwise)
                                 (if pixelwise
                                     (window-safe-min-pixel-size window side)
                                   (if side window-safe-min-width window-safe-min-height)))
                              side pixelwise)
                     (error "Saved layout: window %s cannot be split" window)))))
      (window-state-put state (frame-root-window) 'safe))))

(defun neomoon-layout--rebuild ()
  "Build the default layout over the selected frame, without `window-state-put'."
  (neomoon-layout--build)
  (neomoon-layout--fill))

;; A window state is (TYPE ENTRIES... CHILDREN...): TYPE is leaf, vc or hc, an entry
;; is (KEY . VALUE), a child a state of its own.  The top state has a size alist first.
(defun neomoon-layout--state-node-p (x)
  (and (consp x) (memq (car x) '(leaf vc hc))))

(defun neomoon-layout--state-region (leaf)
  (alist-get 'neomoon-region (alist-get 'parameters (cdr leaf))))

(defun neomoon-layout--state-unside (node)
  "NODE without the side-window parameters an older layout saved: its flanks come
back as ordinary windows in the same place."
  (cons (car node)
        (mapcar (lambda (e)
                  (if (eq (car-safe e) 'parameters)
                      (cons 'parameters (seq-remove (lambda (p) (memq (car-safe p) '(window-side window-slot)))
                                                    (cdr e)))
                    e))
                (cdr node))))

(defun neomoon-layout--state-prune (node)
  "NODE, a window state, without its leaves that are no region or area (such as
the status window of an older layout), or nil when none is left.  A dropped
window's size goes to its neighbour in the split, so the others keep theirs; a
split left with one window becomes that window, in the split's place and size."
  (setq node (neomoon-layout--state-unside node))
  (if (eq (car node) 'leaf)
      (and (or (memq (neomoon-layout--state-region node) (mapcar #'car neomoon-layout-regions))
               (alist-get 'neomoon-area (alist-get 'parameters (cdr node))))
           node)
    (let* ((keys (if (eq (car node) 'vc)
                     '(normal-height pixel-height total-height)
                   '(normal-width pixel-width total-width)))
           (entries (seq-remove #'neomoon-layout--state-node-p (cdr node)))
           (kids nil) (lost nil))
      (dolist (child (seq-filter #'neomoon-layout--state-node-p (cdr node)))
        (if-let* ((kept (neomoon-layout--state-prune child)))
            (progn
              (when lost
                (setq kept (neomoon-layout--state-grow kept lost keys) lost nil))
              (push kept kids))
          (if kids
              (setcar kids (neomoon-layout--state-grow (car kids) child keys))
            (setq lost child))))
      (setq kids (nreverse kids))
      (when kids
        ;; The last window of a split says so, whichever it is now
        (setq kids (mapcar (lambda (k) (cons (car k) (assq-delete-all 'last (copy-alist (cdr k)))))
                           kids))
        (setcdr (car (last kids)) (cons '(last . t) (cdar (last kids))))
        (if (cdr kids)
            (cons (car node) (append entries kids))
          ;; One window left: it takes the split's place and size
          (let ((only (car kids)))
            (cons (car only)
                  (append (seq-remove #'neomoon-layout--state-size-p (cdr only))
                          (seq-filter #'neomoon-layout--state-size-p entries)))))))))

(defun neomoon-layout--state-size-p (entry)
  "Non-nil when ENTRY of a window state is one of its sizes or its last flag."
  (and (consp entry)
       (memq (car entry) '(normal-height normal-width pixel-height pixel-width
                           total-height total-width last))))

(defun neomoon-layout--state-grow (node dropped keys)
  "NODE with the sizes KEYS of the DROPPED sibling added to its own."
  (cons (car node)
        (mapcar (lambda (e)
                  (if-let* (((and (consp e) (memq (car e) keys)))
                            (more (alist-get (car e) (cdr dropped)))
                            ((numberp (cdr e))))
                      (cons (car e) (+ (cdr e) more))
                    e))
                (cdr node))))

(defun neomoon-layout--state-tidy (state)
  "STATE, a saved frame state, without its windows that are no region, or nil."
  (let* ((mins (and (not (neomoon-layout--state-node-p state)) (car state)))
         (tree (if mins (cdr state) state))
         (kept (neomoon-layout--state-prune tree)))
    (and kept (if mins (cons mins kept) kept))))

(defun neomoon-layout--differ-reason (shape regions)
  "Why the frame after a saved state for SHAPE is not the built layout, or nil.
REGIONS are the built layout's, the dock apart: a saved layout lacking only the
dock gets it from `neomoon-layout--ensure-dock', and windows that are no region
any more were pruned by `neomoon-layout--state-tidy'."
  (let ((now (neomoon-layout--regions-of-frame)))
    (cond ((not (equal regions now))
           (format "regions differ: wanted %s, saved has %s"
                   (mapconcat #'symbol-name regions " ")
                   (mapconcat #'symbol-name now " ")))
          ((not (eq shape (neomoon-layout--shape)))
           (format "shape differs: wanted %s, saved is %s" shape (neomoon-layout--shape)))
          ((not (neomoon-layout--plain-p)) "a window of the saved state is no region"))))

(defun neomoon-layout--backup ()
  "Copy `neomoon-layout-saved-file' to its .bak.
So forgetting a shape loses nothing."
  (when (file-exists-p neomoon-layout-saved-file)
    (copy-file neomoon-layout-saved-file (concat neomoon-layout-saved-file ".bak") t)))

(defvar neomoon-layout-saved-shape-function nil
  "When non-nil, a function of a shape: nil keeps that shape out of the saved
layouts (a preset that arranges its own).")

(defun neomoon-layout--saved-shape-p (shape)
  "Non-nil when SHAPE is saved and restored."
  (or (null neomoon-layout-saved-shape-function) (funcall neomoon-layout-saved-shape-function shape)))

(defun neomoon-layout--use-saved ()
  "Put the saved layout of the selected frame's shape over the built one.
A saved layout lacking only the dock gets it, and windows that are no region any
more are dropped, the rest of the arrangement kept.  One that errors or comes
out with other regions puts the built layout back; its file is kept as a .bak
and the message says why."
  (when-let* ((shape (neomoon-layout--shape))
              ((neomoon-layout--saved-shape-p shape))
              (saved (neomoon-layout--state-tidy (alist-get shape (neomoon-layout--saved)))))
    (let ((default (window-state-get (frame-root-window) t))
          (regions (neomoon-layout--regions-of-frame))
          (ignore-window-parameters t))
      (condition-case err
          (progn (neomoon-layout--state-put saved)
                 (when-let* ((why (neomoon-layout--differ-reason shape regions)))
                   (error "%s" why))
                 (neomoon-layout--ensure-dock)
                 (neomoon-layout--ensure-foot)
                 (neomoon-layout--fix-lines)
                 (unless (neomoon-layout--sane-p)
                   (error "the transcript is not the largest window"))
                 (mapc #'neomoon-layout--lock-window (neomoon-layout--marked)))
        (error (condition-case nil
                   (progn (neomoon-layout--state-put default)
                          (unless (equal regions (neomoon-layout--regions-of-frame))
                            (error "regions differ")))
                 (error (neomoon-layout--rebuild)))
               (neomoon-layout--backup)
               (neomoon-layout--forget shape)
               (message "Saved %s layout not used (%s) and forgotten, the default is back; the old file is kept as %s.bak"
                        shape (error-message-string err) neomoon-layout-saved-file))))))

(defun neomoon-layout--persist ()
  "Write the selected frame's layout under its shape, if it is a plain preset.
Skipped while a layout is applied, a minibuffer or temporary view is open, or a
window that is no region (a popup, the Debugger) is showing."
  (when-let* (((not neomoon-layout--busy))
              ((not (active-minibuffer-window)))
              ((not (or neomoon-layout--peek (neomoon-layout--temporary-p))))
              (shape (neomoon-layout--shape))
              ((neomoon-layout--saved-shape-p shape))
              ((neomoon-layout--plain-p))
              ((neomoon-layout--sane-p)))
    (let ((all (neomoon-layout--saved)))
      (setf (alist-get shape all) (window-state-get (frame-root-window) t))
      (neomoon-data-write-eld neomoon-layout-saved-file all))))

(defun neomoon-layout--changed ()
  "Window configuration changed: save the layout once it has held still for 2 s."
  (unless neomoon-layout--busy
    (neomoon-sched-after-idle 2 #'neomoon-layout--persist 'layout-persist)))

(add-hook 'window-configuration-change-hook #'neomoon-layout--changed)

;;;###autoload
(defun neomoon-layout-reset ()
  "Build the shipped default layout and forget the arranged one of this frame's
shape."
  (interactive)
  (neomoon-layout--forget (neomoon-layout--pick))
  (neomoon-layout-apply t))

(defun neomoon-layout--forget (shape)
  "Drop the saved layout of SHAPE from `neomoon-layout-saved-file'."
  (let ((all (neomoon-layout--saved)))
    (when (assq shape all)
      (neomoon-data-write-eld neomoon-layout-saved-file (assq-delete-all shape all)))))

(provide 'neomoon-layout)
;;; neomoon-layout.el ends here
