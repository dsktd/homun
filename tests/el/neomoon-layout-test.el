;;; neomoon-layout-test.el --- ERT for the lock of neomoon-layout.el -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -l tests/el/neomoon-layout-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'neomoon-layout)

(defmacro neomoon-layout-test--with (lock &rest body)
  "Run BODY in a frame split into the four slots, `neomoon-layout-lock' being LOCK.
`slot' gives the window of a slot."
  (declare (indent 1))
  `(let ((neomoon-layout-lock ,lock)
         (neomoon-layout-narrow-width 1) (neomoon-layout-orientation 'wide)
         (neomoon-layout-compose-lines 4)
         (config (current-window-configuration)))
     (unwind-protect
         (cl-flet ((slot (name) (neomoon-layout-window name)))
           (neomoon-layout--build)
           ,@body)
       (let ((ignore-window-parameters t)
             (neomoon-layout-lock nil))
         (neomoon-layout-lock-apply)
         (set-window-configuration config)))))

(ert-deftest neomoon-layout-lock-dedicates-the-slots ()
  (neomoon-layout-test--with t
    (should (equal '(t t t side)
                   (mapcar (lambda (name) (window-dedicated-p (slot name)))
                           '(main board compose slate))))
    (dolist (name '(main board compose slate))
      (should (eq #'neomoon-layout--keep (window-parameter (slot name) 'delete-window))))
    ;; Window movement (C-x o, evil's C-w hjkl) reaches every slot
    (dolist (name '(main board compose slate))
      (should-not (window-parameter (slot name) 'no-other-window)))
    ;; Every region but the wide transcript has the slim mode line; no status window
    (dolist (name '(board compose slate))
      (should (eq neomoon-layout-lock-mode-line (window-parameter (slot name) 'mode-line-format))))
    (should-not (get-buffer "*homun: status*"))
    (should-not (flatten-tree (mapcar (lambda (part) (and (stringp part) (text-properties-at 0 part)))
                                      (flatten-tree neomoon-layout-lock-mode-line))))))

(ert-deftest neomoon-layout-wide-transcript-has-no-mode-line ()
  (neomoon-layout-test--with t
    (should (eq 'none (window-parameter (slot 'transcript) 'mode-line-format)))
    (should (eq neomoon-layout-lock-mode-line (window-parameter (slot 'compose) 'mode-line-format)))))

(ert-deftest neomoon-layout-lock-refuses-switches-but-not-the-cockpit ()
  (neomoon-layout-test--with t
    (let ((board (slot 'board))
          (other (get-buffer-create " *neomoon-layout-test*")))
      (unwind-protect
          (progn
            ;; What C-x b and a click on the mode line come down to
            (with-selected-window board
              (should-error (switch-to-buffer other nil t))
              (should-error (switch-to-prev-buffer board)))
            (should-error (set-window-buffer board other))
            (should (equal "*claude-layout*" (buffer-name (window-buffer board))))
            ;; Deleting it leaves it, alone or with the others
            (delete-window board)
            (should (window-live-p board))
            (with-selected-window (slot 'transcript) (delete-other-windows))
            (should (= 4 (length (neomoon-layout--windows))))
            ;; The cockpit's own switch works, and the window stays locked
            (neomoon-layout-show other board)
            (should (eq other (window-buffer board)))
            (should (eq t (window-dedicated-p board))))
        (kill-buffer other)))))

(ert-deftest neomoon-layout-lock-comes-off-and-on-live ()
  (neomoon-layout-test--with t
    (let ((board (slot 'board))
          (other (get-buffer-create " *neomoon-layout-test*")))
      (unwind-protect
          (progn
            (setq neomoon-layout-lock nil)
            (should (eq 'side (window-dedicated-p board)))
            (should-not (window-dedicated-p (slot 'transcript)))
            (should-not (window-parameter board 'delete-window))
            (should (eq neomoon-layout-lock-mode-line (window-parameter board 'mode-line-format)))
            (set-window-buffer board other)
            (should (eq other (window-buffer board)))
            (setq neomoon-layout-lock t)
            (should (eq t (window-dedicated-p board)))
            (should-not (window-parameter board 'no-other-window)))
        (kill-buffer other)))))

;; The window API the rest of the cockpit uses instead of window-* calls

(ert-deftest neomoon-layout-place-routes-to-regions ()
  (neomoon-layout-test--with t
    (let ((stage (get-buffer-create "*stage test*"))
          (other (get-buffer-create " *neomoon-layout-test*")))
      (unwind-protect
          (progn
            (should (eq (slot 'stage) (neomoon-layout-place stage)))
            (should (eq (slot 'stage) (neomoon-layout-side other)))
            (should (eq other (window-buffer (slot 'stage))))
            ;; Closing a region window blanks it; the window stays
            (neomoon-layout-close (slot 'stage))
            (should (window-live-p (slot 'stage)))
            (should (equal "*claude-layout*" (buffer-name (window-buffer (slot 'stage))))))
        (kill-buffer stage) (kill-buffer other)))))

(ert-deftest neomoon-layout-side-without-the-layout ()
  (let ((config (current-window-configuration))
        (buffer (get-buffer-create " *neomoon-layout-side*")))
    (unwind-protect
        (progn
          (delete-other-windows)
          (let ((window (neomoon-layout-side buffer)))
            (should (eq 'right (window-parameter window 'window-side)))
            (neomoon-layout-close window)
            (should-not (window-live-p window))))
      (set-window-configuration config)
      (kill-buffer buffer))))

(ert-deftest neomoon-layout-pop-shows-any-transcript-in-the-locked-main-window ()
  (neomoon-layout-test--with t
    (let ((one (get-buffer-create "*transcript: one*"))
          (two (get-buffer-create "*transcript: two*"))
          (plain (get-buffer-create " *neomoon-layout-test*")))
      (unwind-protect
          (let ((main (slot 'transcript)))
            (neomoon-layout-pop one)
            (neomoon-layout-pop two)
            (should (eq two (window-buffer main)))
            (should (eq main (selected-window)))
            (should (eq t (window-dedicated-p main)))
            ;; A mode-line click (a plain switch) still refuses what is not the cockpit's
            (should-error (set-window-buffer main plain)))
        (mapc #'kill-buffer (list one two plain))))))

(ert-deftest neomoon-layout-pick-follows-the-frame-shape ()
  (cl-letf (((symbol-function 'frame-width) (lambda (&optional _) 140))
            ((symbol-function 'frame-pixel-width) (lambda (&optional _) 1000))
            ((symbol-function 'frame-pixel-height) (lambda (&optional _) 1800)))
    (let ((neomoon-layout-orientation 'auto) (neomoon-layout-narrow-width 900))
      (should (eq 'portrait (neomoon-layout--pick)))
      (setq neomoon-layout-orientation 'wide)
      (should (eq 'wide (neomoon-layout--pick)))
      (cl-letf (((symbol-function 'frame-pixel-width) (lambda (&optional _) 500)))
        (setq neomoon-layout-orientation 'portrait)
        (should (eq 'narrow (neomoon-layout--pick)))))
    (cl-letf (((symbol-function 'frame-pixel-height) (lambda (&optional _) 600)))
      (let ((neomoon-layout-orientation 'auto) (neomoon-layout-narrow-width 900))
        (should (eq 'wide (neomoon-layout--pick)))))))

(ert-deftest neomoon-layout-portrait-stacks-the-slots ()
  (let ((neomoon-layout-orientation 'portrait) (neomoon-layout-narrow-width 1)
        (neomoon-layout-compose-lines 4) (config (current-window-configuration)))
    (unwind-protect
        (progn (neomoon-layout--build)
               (let ((tops (mapcar (lambda (n) (nth 1 (window-edges (cdr (assq n (neomoon-layout--windows))))))
                                   '(transcript compose stage board))))
                 (should (equal tops (sort (copy-sequence tops) #'<)))
                 (should (eq 'portrait (neomoon-layout--shape)))))
      (let ((ignore-window-parameters t) (neomoon-layout-lock nil))
        (neomoon-layout-lock-apply)
        (set-window-configuration config)))))

;; Portrait frame 120x200 forced: every slot exists, in vertical order, board with real height.
(ert-deftest neomoon-layout-portrait-apply-creates-all-four-slots ()
  (let ((neomoon-layout-orientation 'portrait) (neomoon-layout-narrow-width 1)
        (neomoon-layout-compose-lines 4) (config (current-window-configuration)))
    (unwind-protect
        (progn (neomoon-layout--build)
               (let ((wins (mapcar #'neomoon-layout-window '(transcript compose stage board))))
                 (should (cl-every #'window-live-p wins))
                 (let ((tops (mapcar (lambda (w) (nth 1 (window-edges w))) wins)))
                   (should (equal tops (sort (copy-sequence tops) #'<)))
                   (should (= 4 (length (delete-dups (copy-sequence tops))))))
                 (should (>= (window-total-height (nth 3 wins)) 4))))
      (let ((ignore-window-parameters t) (neomoon-layout-lock nil))
        (neomoon-layout-lock-apply)
        (set-window-configuration config)))))

(defmacro neomoon-layout-test--frame (columns width height &rest body)
  "Run BODY as if the frame had COLUMNS columns and WIDTH x HEIGHT pixels."
  (declare (indent 3))
  `(cl-letf (((symbol-function 'frame-width) (lambda (&optional _) ,columns))
             ((symbol-function 'frame-pixel-width) (lambda (&optional _) ,width))
             ((symbol-function 'frame-pixel-height) (lambda (&optional _) ,height)))
     ,@body))

(ert-deftest neomoon-layout-pick-holds-the-shape-near-the-column-threshold ()
  (let ((neomoon-layout-orientation 'wide) (neomoon-layout-short-height 0) (neomoon-layout-narrow-width 1000)
        (neomoon-layout-narrow-margin 80))
    (neomoon-layout-test--frame 95 950 500
      (should (eq 'wide (neomoon-layout--pick nil 'wide)))
      (should (eq 'narrow (neomoon-layout--pick nil 'narrow)))
      (should (eq 'narrow (neomoon-layout--pick))))
    (neomoon-layout-test--frame 91 910 500
      (should (eq 'narrow (neomoon-layout--pick nil 'wide))))
    (neomoon-layout-test--frame 108 1080 500
      (should (eq 'narrow (neomoon-layout--pick nil 'narrow))))
    (neomoon-layout-test--frame 109 1090 500
      (should (eq 'wide (neomoon-layout--pick nil 'narrow))))))

(ert-deftest neomoon-layout-pick-holds-the-shape-near-square ()
  (let ((neomoon-layout-orientation 'auto) (neomoon-layout-portrait-enter 1.15) (neomoon-layout-narrow-width 100)
        (neomoon-layout-portrait-leave 0.95))
    (neomoon-layout-test--frame 140 1000 1050
      (should (eq 'wide (neomoon-layout--pick nil 'wide)))
      (should (eq 'portrait (neomoon-layout--pick nil 'portrait)))
      (should (eq 'portrait (neomoon-layout--pick))))
    (neomoon-layout-test--frame 140 1000 1200
      (should (eq 'portrait (neomoon-layout--pick nil 'wide))))
    (neomoon-layout-test--frame 140 1000 940
      (should (eq 'wide (neomoon-layout--pick nil 'portrait))))))

(defun neomoon-layout-test--names (map)
  "The region names of MAP, in order."
  (let ((pos 0) names)
    (while (string-match "\\([a-z]+\\)@" map pos)
      (push (list nil (match-string 1 map)) names)
      (setq pos (match-end 0)))
    (nreverse names)))

(ert-deftest neomoon-layout-sweep-maps-regions-per-shape ()
  "Design §11: a sweep of frame shapes, each with its region map."
  (let ((neomoon-layout-compose-lines 4) (neomoon-layout-narrow-width 600) (neomoon-layout-short-height 0)
        (neomoon-layout-orientation 'auto) (config (current-window-configuration)))
    (unwind-protect
        (dolist (case '((70 1600 1000 wide "board" "transcript" "stage" "compose")
                        (70 1000 1600 portrait "transcript" "compose" "dock" "stage" "board" "foot")
                        (40 400 900 narrow "stage" "transcript" "compose" "foot")))
          (pcase-let ((`(,cols ,w ,h ,shape . ,order) case))
            (neomoon-layout-test--frame cols w h
              (neomoon-layout--build)
              (let ((map (neomoon-layout-map)))
                (should (string-prefix-p (format "%s " shape) map))
                ;; top-to-bottom, left-to-right order of the regions
                (should (equal order (mapcar (lambda (m) (cadr m))
                                             (neomoon-layout-test--names map))))
                (pcase shape
                  ('wide (should (= (window-total-height (neomoon-layout-window 'stage))
                                (window-total-height (neomoon-layout-window 'board)))))
                  ('portrait (should (> (window-total-height (neomoon-layout-window 'board))
                                       (* 0.2 (window-total-height (frame-root-window))))))
                  ('narrow (should (= 1 (window-body-height (neomoon-layout-window 'stage))))))))))
      (let ((ignore-window-parameters t) (neomoon-layout-lock nil))
        (neomoon-layout-lock-apply)
        (set-window-configuration config)))))

;;; Arrangements that stay

(defmacro neomoon-layout-test--saved (&rest body)
  `(let ((neomoon-layout-saved-file (make-temp-file "layout-saved")))
     (unwind-protect (neomoon-layout-test--with nil ,@body)
       (delete-file neomoon-layout-saved-file))))

(ert-deftest neomoon-layout-persist-round-trip ()
  (neomoon-layout-test--saved
   (window-resize (neomoon-layout-window 'compose) 2)
   (let ((h (window-total-height (neomoon-layout-window 'compose))))
     (neomoon-layout--persist)
     (should (assq 'wide (neomoon-layout--saved)))
     (neomoon-layout-apply t)
     (should-not (= h (window-total-height (neomoon-layout-window 'compose))))
     (neomoon-layout-apply)
     (should (= h (window-total-height (neomoon-layout-window 'compose)))))))

(ert-deftest neomoon-layout-persist-skips-popups-and-reset-forgets ()
  (neomoon-layout-test--saved
   (let ((popup (split-window (neomoon-layout-window 'transcript))))
     (set-window-parameter popup 'neomoon-region nil)
     (neomoon-layout--persist)
     (should-not (neomoon-layout--saved))
     (delete-window popup))
   (neomoon-layout--persist)
   (should (neomoon-layout--saved))
   (neomoon-layout-reset)
   (should-not (neomoon-layout--saved))))

(ert-deftest neomoon-layout-bad-saved-state-falls-back ()
  (neomoon-layout-test--saved
   (with-temp-file neomoon-layout-saved-file (prin1 '((wide . (garbage))) (current-buffer)))
   (let ((regions (neomoon-layout--regions-of-frame)))
     (neomoon-layout-apply)
     (should (equal regions (neomoon-layout--regions-of-frame))))))

(ert-deftest neomoon-layout-refuses-a-layout-with-a-non-region-window ()
  (neomoon-layout-test--with nil
    (should (neomoon-layout--plain-p))
    (let ((neomoon-layout--state nil))
      (set-window-buffer (split-window (slot 'transcript) nil 'below) (get-buffer-create "*Messages*"))
      (should-not (neomoon-layout--plain-p))
      (neomoon-layout--save)
      (should-not neomoon-layout--state))))

(ert-deftest neomoon-layout-restore-drops-a-state-with-a-non-region-window ()
  (neomoon-layout-test--with nil
    (set-window-buffer (split-window (slot 'transcript) nil 'below) (get-buffer-create "*Messages*"))
    (let ((neomoon-layout--state (window-state-get (frame-root-window) t)))
      (neomoon-layout-restore)
      (should (neomoon-layout--plain-p))
      (should-not (get-buffer-window "*Messages*")))))

;;; No work strip: the work-map scene is a stage scene again

(ert-deftest neomoon-layout-has-no-work-region ()
  (dolist (shape '(wide portrait))
    (let ((neomoon-layout-orientation shape))
      (neomoon-layout-test--with nil
        (should-not (slot 'work))
        (should (equal '(board compose stage transcript) (neomoon-layout--regions-of-frame)))))))

(ert-deftest neomoon-layout-work-scene-goes-to-the-stage ()
  (neomoon-layout-test--with nil
    (let ((buf (generate-new-buffer "*stage work-map*")))
      (unwind-protect
          (progn
            (should (eq 'stage (neomoon-layout-region buf)))
            (should (eq (slot 'stage) (neomoon-layout-place buf))))
        (kill-buffer buf)))))

(ert-deftest neomoon-layout-saved-layout-is-used ()
  (neomoon-layout-test--saved
   (neomoon-layout--build)
   (with-temp-file neomoon-layout-saved-file
     (prin1 `((wide . ,(window-state-get (frame-root-window) t))) (current-buffer)))
   (neomoon-layout--build)
   (neomoon-layout--use-saved)
   (should (equal '(board compose stage transcript) (neomoon-layout--regions-of-frame)))
   (ert-info ("a layout saved while the work strip existed is refused: the default stays")
     (let ((ignore-window-parameters t))
       (neomoon-layout--mark (split-window (slot 'compose) -3 'below) 'work 'wide))
     (with-temp-file neomoon-layout-saved-file
       (prin1 `((wide . ,(window-state-get (frame-root-window) t))) (current-buffer)))
     (neomoon-layout--build)
     (neomoon-layout--use-saved)
     (should (equal '(board compose stage transcript) (neomoon-layout--regions-of-frame))))))

(ert-deftest neomoon-layout-saved-file-from-before-the-dock-is-migrated ()
  "A saved portrait file without a dock keeps its arrangement and gains the dock."
  (let ((neomoon-layout--force-shape 'portrait))
    (neomoon-layout-test--saved
     (neomoon-layout--build)
     (let ((ignore-window-parameters t))
       (delete-window (neomoon-layout-window 'dock)))
     (should-not (neomoon-layout-window 'dock))
     (with-temp-file neomoon-layout-saved-file
       (prin1 `((portrait . ,(window-state-get (frame-root-window) t))) (current-buffer)))
     (neomoon-layout--build)
     (cl-letf (((symbol-function 'message) #'ignore))
       (neomoon-layout--use-saved))
     (should (neomoon-layout-window 'dock))
     (should (assq 'portrait (neomoon-layout--saved)))
     (should (equal '(board compose stage transcript) (neomoon-layout--regions-of-frame))))))

(ert-deftest neomoon-layout-saved-wide-file-of-another-shape-is-refused ()
  "A wide layout saved from another shape's tree is forgotten, its file kept as
.bak, and the flanks are built."
  (neomoon-layout-test--saved
   (let ((ignore-window-parameters t) (neomoon-layout--force-shape 'portrait))
     (neomoon-layout--build)
     (with-temp-file neomoon-layout-saved-file
       (prin1 `((wide . ,(window-state-get (frame-root-window) t))) (current-buffer))))
   (neomoon-layout--build)
   (cl-letf (((symbol-function 'message) #'ignore))
     (neomoon-layout--use-saved))
   (should (eq 'wide (neomoon-layout--shape)))
   (should (= 0 (window-left-column (slot 'board))))
   (should-not (neomoon-layout-window 'dock))
   (should-not (assq 'wide (neomoon-layout--saved)))
   (should (file-exists-p (concat neomoon-layout-saved-file ".bak")))
   (delete-file (concat neomoon-layout-saved-file ".bak"))))

(ert-deftest neomoon-layout-unusable-saved-layout-is-kept-as-bak ()
  "A saved layout that cannot be migrated is forgotten, its file kept as .bak."
  (neomoon-layout-test--saved
   (neomoon-layout--build)
   (let ((ignore-window-parameters t))
     (delete-window (neomoon-layout-window 'board)))
   (with-temp-file neomoon-layout-saved-file
     (prin1 `((wide . ,(window-state-get (frame-root-window) t))) (current-buffer)))
   (neomoon-layout--build)
   (let (said)
     (cl-letf (((symbol-function 'message) (lambda (f &rest a) (setq said (apply #'format f a)))))
       (neomoon-layout--use-saved))
     (should (string-match-p "regions differ.*board.*\\.bak" said)))
   (should-not (assq 'wide (neomoon-layout--saved)))
   (should (file-exists-p (concat neomoon-layout-saved-file ".bak")))
   (delete-file (concat neomoon-layout-saved-file ".bak"))
   (should (equal '(board compose stage transcript) (neomoon-layout--regions-of-frame)))))

(ert-deftest neomoon-layout-restore-adds-the-dock-to-a-layout-saved-without-one ()
  (let ((neomoon-layout--force-shape 'portrait))
    (neomoon-layout-test--with nil
      (let ((ignore-window-parameters t))
        (delete-window (neomoon-layout-window 'dock)))
      (should-not (neomoon-layout-window 'dock))
      (let ((neomoon-layout--state (window-state-get (frame-root-window) t)))
        (neomoon-layout-restore))
      (should (neomoon-layout-window 'dock))
      (should (equal '(board compose stage transcript) (neomoon-layout--regions-of-frame)))
      (should (neomoon-layout--plain-p)))))

(ert-deftest neomoon-layout-apply-and-restore-drop-an-old-work-strip ()
  (neomoon-layout-test--with nil
    (let ((ignore-window-parameters t))
      (neomoon-layout--mark (split-window (slot 'compose) -3 'below) 'work 'wide))
    (should (slot 'work))
    (let ((neomoon-layout--state (window-state-get (frame-root-window) t)))
      (neomoon-layout-restore))
    (should-not (slot 'work))
    (should (equal '(board compose stage transcript) (neomoon-layout--regions-of-frame)))))

(ert-deftest neomoon-layout-placeholder-is-read-only-with-a-hint ()
  (let ((buf (neomoon-layout--placeholder)))
    (with-current-buffer buf
      (should buffer-read-only)
      ;; the hint is display-only: no buffer text to copy, quote or send (#343)
      (should (= (buffer-size) 0))
      (should (string-match-p "Nothing here yet"
                              (overlay-get (car (overlays-in (point-min) (point-max)))
                                           'before-string)))
      (should-error (insert "x") :type 'buffer-read-only))))

(defun neomoon-layout-test--tail-window (lines)
  "A window over a buffer of LINES lines, ready for `neomoon-layout-tail'."
  (let ((buf (generate-new-buffer " *tail*")))
    (with-current-buffer buf (dotimes (i lines) (insert (format "line %d\n" i))))
    (set-window-buffer (selected-window) buf)
    (selected-window)))

(ert-deftest neomoon-layout-tail ()
  (let ((config (current-window-configuration)))
    (unwind-protect
        (progn
          (ert-info ("a visible end is left alone")
            (let ((w (neomoon-layout-test--tail-window 3)))
              (set-window-start w 1)
              (set-window-vscroll w 0)
              (neomoon-layout-tail w)
              (should (= (window-start w) 1))
              (should (= (window-vscroll w) 0))))
          (ert-info ("an offscreen end is shown")
            (let ((w (neomoon-layout-test--tail-window 500)))
              (set-window-start w 1)
              (should-not (pos-visible-in-window-p (point-max) w t))
              (neomoon-layout-tail w)
              ;; batch has no redisplay: the end fits when the start is within a window height of it
              (should (<= (with-current-buffer (window-buffer w)
                            (count-screen-lines (window-start w) (point-max) nil w))
                          (window-body-height w))))))
      (set-window-configuration config))))

(ert-deftest neomoon-layout-pick-narrow-above-the-neomacs-width ()
  ;; The user's Neomacs frame: 139 columns, 68 lines, 1274x1432 px
  (let ((neomoon-layout-orientation 'auto) (neomoon-layout-short-height 0))
    (neomoon-layout-test--frame 139 1274 1432
      (should (eq 'narrow (neomoon-layout--pick nil nil)))
      (should (eq 'narrow (neomoon-layout--pick nil 'wide))))
    ;; hysteresis around 1440 px with margin 72: wide holds to 1368, narrow to 1512
    (neomoon-layout-test--frame 155 1400 900
      (should (eq 'wide (neomoon-layout--pick nil 'wide)))
      (should (eq 'narrow (neomoon-layout--pick nil 'narrow))))
    (neomoon-layout-test--frame 151 1360 900
      (should (eq 'narrow (neomoon-layout--pick nil 'wide))))
    (neomoon-layout-test--frame 169 1520 900
      (should (eq 'wide (neomoon-layout--pick nil 'narrow))))))

(ert-deftest neomoon-layout-pick-short-frame-is-compact ()
  (let ((neomoon-layout-orientation 'wide) (neomoon-layout-narrow-width 1440)
        (neomoon-layout-narrow-margin 72) (neomoon-layout-compact-board-width 1060)
        (neomoon-layout-short-height 1680) (neomoon-layout-short-margin 168))
    ;; a wide frame keeps its panels, however short
    (neomoon-layout-test--frame 300 2552 1432
      (should (eq 'wide (neomoon-layout--pick nil nil)))
      (should (eq 'wide (neomoon-layout--pick nil 'wide))))
    ;; The user's frame, 1274x1432 px, gets the board beside the compose box
    (neomoon-layout-test--frame 139 1274 1432
      (should (eq 'compact-board (neomoon-layout--pick nil nil)))
      (should (eq 'compact-board (neomoon-layout--pick nil 'narrow))))
    ;; The user's second sample, 848x1432 px (92 columns): no board
    (neomoon-layout-test--frame 92 848 1432
      (should (eq 'compact (neomoon-layout--pick nil nil)))
      (should (eq 'compact (neomoon-layout--pick nil 'compact-board))))
    ;; the board breakpoint is 1060 px, margin 72: held down to 988, entered above 1132
    (neomoon-layout-test--frame 110 1000 1432
      (should (eq 'compact-board (neomoon-layout--pick nil 'compact-board)))
      (should (eq 'compact (neomoon-layout--pick nil 'compact))))
    (neomoon-layout-test--frame 120 1100 1432
      (should (eq 'compact (neomoon-layout--pick nil 'compact)))
      (should (eq 'compact-board (neomoon-layout--pick nil nil))))
    ;; height hysteresis: narrow holds down to 1512 px, compact up to 1848
    (neomoon-layout-test--frame 139 1274 1600
      (should (eq 'narrow (neomoon-layout--pick nil 'narrow)))
      (should (eq 'compact-board (neomoon-layout--pick nil 'compact-board))))
    (neomoon-layout-test--frame 139 1274 1900
      (should (eq 'narrow (neomoon-layout--pick nil 'compact-board))))
    ;; the phone is not made compact
    (let ((neomoon-layout-phone t) (neomoon-layout-density 1.0))
      (neomoon-layout-test--frame 100 700 500
        (should (eq 'split (neomoon-layout--pick nil nil)))))))

(ert-deftest neomoon-layout-compact-builds-transcript-and-compose-only ()
  (let ((neomoon-layout-short-height (1+ (frame-pixel-height))) (neomoon-layout-narrow-width 10000)
        (neomoon-layout-orientation 'wide) (neomoon-layout-compose-lines 4)
        (config (current-window-configuration)))
    (unwind-protect
        (progn (neomoon-layout--build)
               (should (eq 'compact (neomoon-layout--shape)))
               (should (equal '(transcript compose)
                              (sort (mapcar #'car (neomoon-layout--windows)) (lambda (a b) (string< b a))))))
      (set-window-configuration config))))

(ert-deftest neomoon-layout-compact-board-builds-board-in-bottom-row ()
  (let ((neomoon-layout-short-height (1+ (frame-pixel-height))) (neomoon-layout-narrow-width 10000)
        (neomoon-layout-compact-board-width 1)
        (neomoon-layout-orientation 'wide) (neomoon-layout-compose-lines 4)
        (config (current-window-configuration)))
    (unwind-protect
        (progn (neomoon-layout--build)
               (should (eq 'compact-board (neomoon-layout--shape)))
               (let ((c (neomoon-layout-window 'compose)) (b (neomoon-layout-window 'board))
                     (tr (neomoon-layout-window 'transcript)))
                 (should (= (nth 1 (window-edges c)) (nth 1 (window-edges b))))
                 (should (< (nth 1 (window-edges tr)) (nth 1 (window-edges c))))
                 (should (< (abs (- (/ (float (window-total-width b))
                                       (+ (window-total-width b) (window-total-width c)))
                                    neomoon-layout-compact-board-share))
                            0.06))))
      (set-window-configuration config))))

(provide 'neomoon-layout-test)
;;; neomoon-layout-test.el ends here

(ert-deftest neomoon-layout-saved-state-drops-gone-windows ()
  "A saved state with the old status window: it goes, its height goes to its
neighbour, and a split left with one window becomes that window."
  (let* ((leaf (lambda (region h &optional last)
                 `(leaf ,@(and last '((last . t))) (pixel-height . ,h) (total-height . ,(/ h 10))
                        (normal-height . ,(/ h 1000.0)) (normal-width . 1.0)
                        (parameters ,@(if region `((neomoon-region . ,region)) '((homun-status . t)))))))
         (state `(((min-height . 8))
                  vc (pixel-height . 1000) (normal-height . 1.0) (normal-width . 1.0)
                  ,(funcall leaf 'transcript 600)
                  (hc (pixel-height . 300) (normal-height . 0.3) (normal-width . 1.0)
                      ,(funcall leaf 'compose 300) ,(funcall leaf nil 300 t))
                  ,(funcall leaf nil 100 t)))
         (tidy (neomoon-layout--state-tidy state))
         (tree (cdr tidy))
         (kids (seq-filter #'neomoon-layout--state-node-p (cdr tree))))
    (should (equal (car tidy) '((min-height . 8))))
    (should (eq (car tree) 'vc))
    (should (= 2 (length kids)))
    ;; the hc of compose and status is compose alone, at the split's height
    (should (eq (car (nth 1 kids)) 'leaf))
    (should (eq 'compose (neomoon-layout--state-region (nth 1 kids))))
    (should (= 400 (alist-get 'pixel-height (cdr (nth 1 kids)))))
    (should (alist-get 'last (cdr (nth 1 kids))))
    (should (= 600 (alist-get 'pixel-height (cdr (nth 0 kids)))))))

;;; The first frame: each region's view drawn once, the saved layout back at once

(ert-deftest neomoon-layout-apply-with-saved-layout-fills-once ()
  "Applying over a saved layout draws each region's view once, in the saved windows."
  (neomoon-layout-test--saved
   (with-temp-file neomoon-layout-saved-file
     (prin1 `((wide . ,(window-state-get (frame-root-window) t))) (current-buffer)))
   (let ((fills 0))
     (cl-letf (((symbol-function 'neomoon-layout--fill) (lambda () (cl-incf fills))))
       (neomoon-layout-apply))
     (should (= fills 1))
     (should (equal '(board compose stage transcript) (neomoon-layout--regions-of-frame))))))

(ert-deftest neomoon-layout-restore-from-file-runs-at-once ()
  "The first frame after a restart gets its saved layout at the next idle moment,
not a second later."
  (let ((neomoon-layout-state-file (make-temp-file "layout-state"))
        queued)
    (with-temp-file neomoon-layout-state-file (prin1 '(state) (current-buffer)))
    (cl-letf (((symbol-function 'display-graphic-p) #'always)
              ((symbol-function 'run-with-timer)
               (lambda (secs &rest _) (push (cons 'timer secs) queued)))
              ((symbol-function 'run-with-idle-timer)
               (lambda (secs &rest _) (push (cons 'idle secs) queued))))
      (let ((neomoon-layout--state nil))
        (neomoon-layout--restore-from-file)))
    (should (equal queued `((idle . ,(/ neomoon-sched-busy-ms 1000.0)))))))

(defmacro neomoon-layout-test--keeps-regions (&rest body)
  "Run BODY with the transcript and board showing their own buffers (FILE is a
scratch file); afterwards they still do."
  (declare (indent 0))
  `(neomoon-layout-test--with t
     (let ((tb (get-buffer-create "*transcript: test*"))
           (bb (get-buffer-create "*claude-board*"))
           (file (make-temp-file "layout-open")))
       (unwind-protect
           (progn
             (neomoon-layout-show tb (slot 'transcript))
             (neomoon-layout-show bb (slot 'board))
             ,@body
             (should (eq tb (window-buffer (slot 'transcript))))
             (should (eq bb (window-buffer (slot 'board)))))
         (when-let* ((b (get-file-buffer file))) (kill-buffer b))
         (kill-buffer tb) (kill-buffer bb) (delete-file file)))))

(ert-deftest neomoon-layout-files-from-the-transcript-go-to-the-stage ()
  (neomoon-layout-test--keeps-regions
    (with-selected-window (slot 'transcript)
      (pop-to-buffer (find-file-noselect file))
      (should (eq (selected-window) (slot 'stage))))
    (should (equal file (buffer-file-name (window-buffer (slot 'stage)))))))

(ert-deftest neomoon-layout-files-from-the-board-go-to-the-stage ()
  (neomoon-layout-test--keeps-regions
    (with-selected-window (slot 'board)
      (switch-to-buffer (find-file-noselect file)))
    (should (equal file (buffer-file-name (window-buffer (slot 'stage)))))))

(ert-deftest neomoon-layout-help-goes-to-the-stage ()
  (neomoon-layout-test--keeps-regions
    (with-selected-window (slot 'transcript)
      (with-current-buffer (get-buffer-create "*Help*") (special-mode))
      (display-buffer "*Help*"))
    (should (equal "*Help*" (buffer-name (window-buffer (slot 'stage)))))))

(ert-deftest neomoon-layout-activity-is-a-stage-buffer ()
  "The activity feed is a stage tab, not a transcript view."
  (neomoon-layout-test--with nil
    (should (eq 'stage (neomoon-layout-region "*homun: activity*")))))

(ert-deftest neomoon-layout-other-buffers-without-a-stage-reuse-one-window ()
  (neomoon-layout-test--keeps-regions
    (set-window-parameter (slot 'stage) 'neomoon-region nil)
    (set-window-dedicated-p (slot 'stage) nil)
    (let ((window (display-buffer (find-file-noselect file))))
      (should (eq window (display-buffer (find-file-noselect file))))
      (should-not (memq window (list (slot 'transcript) (slot 'board)
                                     (slot 'compose)))))))

;;;; Tab clicks

(require 'neomoon-compat)

(defun layout-test--tab-event (window name &optional no-string)
  "A synthetic mouse-1 on tab NAME of the narrow tab line, reported in WINDOW."
  (let* ((line (neomoon-layout-narrow-tabs))
         (at (string-search (format " %s " name) line)))
    (list 'mouse-1
          (list window 'tab-line (cons 0 0) 0
                (and (not no-string) (cons line (1+ at))) (1+ at) nil nil nil))))

(ert-deftest layout-tab-click-uses-the-clicked-window ()
  "A tab click opens its view from the window the event names, though another
window is selected; an event without a string opens nothing."
  (let ((win (selected-window)) shown)
    (cl-letf (((symbol-function 'neomoon-layout-narrow-view)
               (lambda (name) (push (cons name (selected-window)) shown))))
      (let ((other (split-window win)))
        (unwind-protect
            (progn
              (select-window other)
              (neomoon-layout--tab-click (layout-test--tab-event win "Board"))
              (should (equal (car shown) (cons "Board" win)))
              (select-window other)
              (neomoon-layout--tab-click (layout-test--tab-event win "Todos"))
              (should (equal (car shown) (cons "Todos" win)))
              (let ((n (length shown)))
                (neomoon-layout--tab-click (layout-test--tab-event win "Board" t))
                (should (= n (length shown)))))
          (delete-window other))))))

(ert-deftest neomoon-layout-lock-mode-line-keeps-misc-info-clickable ()
  "The shared segments are handed to redisplay as a construct, not flattened by
`format-mode-line': a flat string made a minor-mode click pass the whole line."
  (let* ((eval-form (car (last neomoon-layout-lock-mode-line)))
         (misc (list "X"))
         (mode-line-misc-info misc))
    (cl-letf (((symbol-function 'mode-line-window-selected-p) (lambda () t)))
      (should (eq (eval (cadr eval-form) t) misc)))))
