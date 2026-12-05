;;; claude-transcript-blocks.el --- Message components: status, result, choice, steps, compare, progress -*- lexical-binding: t; -*-

;; Fenced blocks an agent writes in a reply, each ONE sexp per form, read as data:
;;
;;   ```status                    (done "Build" "12 s") (run "Tests") (queued "Deploy")
;;   ```                          (failed "Lint" "3 errors") (cal "Approve the push")
;;   ```result                    (result "Landed" (commit "ab12cd3") (tests "41 pass") (live "yes"))
;;   ```choice                    (choice "Which one?" (a "Option A") (b "Option B") :pick a :why "cheaper")
;;   ```steps                     (steps ("nu -c 'ls'" "lists the files") ("homun up"))
;;   ```compare                   (compare ("Plan" "Cost") ("A" "low") ("B" "high") :hl 2)
;;   ```live                      (live trains "Now")   a source's state now, redrawn in place when it changes
;;   ```scene                     (scene (bar :label "Build" :value 0.4 :bind "stage.b.p") (pulse))
;;   ```                          display widgets from a fixed catalog (widgetry-scene.el)
;;   ```progress                  M1 views 4/29 doing      (plain lines, not sexps:
;;   ```                          M2 board 0/12            LABEL DONE/TOTAL [done|doing|todo])
;;
;; A progress block is one SVG image of aligned bars on a shared scale where images show,
;; and its text (▰▰▱▱ 4/29 lines, searchable and copied) elsewhere.
;; They are drawn as plain text and the existing widgetry buttons (a choice answers like a
;; `buttons' row; a step's copy button puts the command in the kill ring), laid out by the
;; window's width in columns only.  The fenced source stays in the buffer, so any reader that
;; draws nothing still shows the sexps.

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'svg)
(require 'neomoon-apps)

(defvar claude-transcript--widget-blocks)
(defvar claude-transcript-phone)
(declare-function claude-transcript--block-row "claude-transcript")
(declare-function claude-transcript--drawn "claude-transcript")
(declare-function claude-transcript--keeping-windows "claude-transcript-follow")
(declare-function claude-transcript--row-width "claude-transcript")
(declare-function claude-transcript--widget-id "claude-transcript")
(declare-function claude-transcript--source "claude-transcript")
(declare-function widgetry-scene-cards-p "widgetry-scene")
(declare-function widgetry-scene-card-face "widgetry-scene")
(declare-function widgetry-scene-chip-string "widgetry-scene")
(declare-function widgetry-scene-cards-grid "widgetry-scene")

(defconst claude-transcript-blocks-languages
  '("status" "result" "choice" "steps" "compare" "progress" "live" "keys" "rows" "layout" "scene")
  "The fence languages of the message components.")

(defconst claude-transcript-blocks--marks
  '((done "✓" widgetry-status-done) (run "▸" widgetry-status-pending)
    (queued "·" shadow) (failed "✗" widgetry-status-failed) (cal "🔺" bold))
  "Status state, its mark and its face.")

(defun claude-transcript-blocks--text (&rest pieces)
  "PIECES, (STRING . FACE) or strings, as one drawn string."
  (claude-transcript--drawn
   (mapconcat (lambda (p) (if (consp p) (propertize (car p) 'face (cdr p)) p)) pieces "")))

(defun claude-transcript-blocks--strings (list)
  "The strings of LIST."
  (and (proper-list-p list) (seq-filter #'stringp list)))

(defun claude-transcript-blocks--status (form)
  "Items of the status FORM (STATE TEXT [DETAIL]), or nil."
  (pcase form
    (`(,(and state (pred (lambda (s) (assq s claude-transcript-blocks--marks))))
       ,(and text (pred stringp)) . ,rest)
     (pcase-let ((`(,mark ,face) (cdr (assq state claude-transcript-blocks--marks)))
                 (detail (car-safe rest)))
       (list (claude-transcript-blocks--text
              "  " (cons mark face) " " text
              (if (stringp detail) (cons (concat " — " detail) 'shadow) "") "\n"))))))

(defun claude-transcript-blocks--result (form)
  "Items of the result FORM (result HEADLINE (KEY VALUE)...), 1 to 5 facts, or nil."
  (pcase form
    (`(result ,(and head (pred stringp)) . ,facts)
     (let ((pairs (seq-filter (lambda (f) (and (proper-list-p f) (= (length f) 2)
                                               (symbolp (car f)) (stringp (cadr f))))
                              (and (proper-list-p facts) facts))))
       (when pairs
         (let ((width (apply #'max (mapcar (lambda (f) (length (symbol-name (car f)))) pairs))))
           (cons (claude-transcript-blocks--text "  " (cons head 'bold) "\n")
                 (mapcar (lambda (f)
                           (claude-transcript-blocks--text
                            "    " (cons (string-pad (symbol-name (car f)) width) 'shadow)
                            "  " (cadr f) "\n"))
                         (seq-take pairs 5)))))))))

(defun claude-transcript-blocks--choice (form group)
  "Items of the choice FORM
\(choice QUESTION (ID LABEL)... [:pick ID] [:why TEXT] [:chosen ID])."
  (pcase form
    (`(choice ,(and question (pred stringp)) . ,rest)
     (let (pick why chosen options)
       (dolist (r (and (proper-list-p rest) rest))
         (when (and (proper-list-p r) (symbolp (car r)) (stringp (cadr r)))
           (push (list (car r) (cadr r)) options)))
       (setq options (nreverse options)
             rest (seq-drop-while (lambda (r) (not (keywordp r))) rest)
             pick (plist-get rest :pick) why (plist-get rest :why) chosen (plist-get rest :chosen))
       (when options
         (let* ((labels (mapcar (lambda (o)
                                  (list (symbol-name (car o))
                                        (if (eq (car o) pick) (concat "◆ " (cadr o)) (cadr o))))
                                options))
                (row (claude-transcript--block-row
                      `(buttons ,@(and chosen `(:chosen ,chosen)) ,@labels) group))
                (mine (and pick (assq pick options))))
           `(,(claude-transcript-blocks--text "  " (cons question 'bold) "\n")
             ,@row
             ,@(and mine
                    (list (claude-transcript-blocks--text
                           "  " (cons (concat "my pick: " (cadr mine)
                                              (if (stringp why) (concat " — " why) ""))
                                   'shadow)
                           "\n"))))))))))

(defun claude-transcript-blocks--wrap-words (text width)
  "TEXT as lines of at most WIDTH columns, broken at spaces (a longer word stays
whole)."
  (let (lines (line ""))
    (dolist (word (split-string text " " t))
      (if (and (not (string-empty-p line))
               (> (+ (string-width line) 1 (string-width word)) width))
          (setq lines (cons line lines) line word)
        (setq line (if (string-empty-p line) word (concat line " " word)))))
    (nreverse (cons line lines))))

(defun claude-transcript-blocks--steps (forms group)
  "Items of the steps FORMS, the one form (steps (COMMAND [OUTCOME])...).
Plain text, nothing that looks like a button: a dim number, the command (wrapped
to the window) beside it in a fixed-pitch face, the outcome dimmed below, and
one copy button for the whole block, putting every command in the kill ring."
  (pcase forms
    (`((steps . ,steps))
     (let* ((n 0) (room (max 12 (- (claude-transcript--row-width) 6))) items cmds)
       (dolist (s (and (proper-list-p steps) steps))
         (when-let* ((strs (claude-transcript-blocks--strings s))
                     ((<= 1 (length strs) 2)))
           (setq n (1+ n))
           (push (car strs) cmds)
           (cl-loop for line in (claude-transcript-blocks--wrap-words (car strs) room)
                    for first = t then nil
                    do (push (claude-transcript-blocks--text
                              (cons (if first (format "%2d " n) "   ") 'shadow)
                              (cons line 'fixed-pitch) "\n")
                             items))
           (when (cdr strs)
             (push (claude-transcript-blocks--text (cons (concat "   → " (cadr strs) "\n") 'shadow))
                   items))))
       (when cmds
         (push (claude-transcript-blocks--text "   ") items)
         (push (list :type 'copy :id "copy" :label "copy"
                     :text (mapconcat #'identity (reverse cmds) "\n") :group group)
               items)
         (push (claude-transcript-blocks--text "\n") items))
       (nreverse items)))))

(defun claude-transcript-blocks--table (header rows hl)
  "Items of the table HEADER, ROWS (lists of strings) with row number HL
highlighted.  Columns when they fit the window, else each row a short list of
its cells."
  (let* ((cols (length header))
         (widths (cl-loop for i below cols
                          collect (apply #'max (mapcar (lambda (r) (string-width (nth i r)))
                                                       (cons header rows)))))
         (fits (<= (+ 4 (apply #'+ widths) (* 2 (1- cols))) (claude-transcript--row-width))))
    (cl-loop for row in (cons header rows)
             for n from 0
             for face = (cond ((= n 0) 'shadow) ((eql n hl) '(bold highlight)))
             append
             (if fits
                 (list (claude-transcript-blocks--text
                        (if (eql n hl) " ▸ " "   ")
                        (cons (mapconcat #'identity
                                         (cl-loop for cell in row for w in widths
                                                  collect (string-pad cell w))
                                         "  ")
                              face)
                        "\n"))
               (and (> n 0)
                    (cons (claude-transcript-blocks--text
                           (if (eql n hl) " ▸ " "   ") (cons (car row) (or face 'bold)) "\n")
                          (cl-loop for cell in (cdr row) for h in (cdr header)
                                   collect (claude-transcript-blocks--text
                                            "     " (cons (concat h ": ") 'shadow) cell "\n"))))))))

(defun claude-transcript-blocks--compare (forms)
  "Items of the compare FORMS, the one form (compare HEADER ROW... [:hl N])."
  (pcase forms
    (`((compare ,header . ,rest))
     (let* ((header (claude-transcript-blocks--strings header))
            (tail (seq-drop-while (lambda (r) (not (keywordp r))) rest))
            (rows (seq-filter (lambda (r) (and (proper-list-p r) (= (length r) (length header))
                                               (seq-every-p #'stringp r)))
                              (seq-take-while (lambda (r) (not (keywordp r))) rest))))
       (when (and (<= 2 (length header) 4) rows)
         (claude-transcript-blocks--table header rows (plist-get tail :hl)))))))

(defun claude-transcript-blocks--progress-parse (code)
  "The rows (LABEL DONE TOTAL STATE) of the progress block CODE, lines of
LABEL DONE/TOTAL [STATE].  STATE is done, doing or todo, else taken from the
count."
  (let (rows)
    (dolist (line (split-string code "\n" t "[ \t]+"))
      (when (string-match "\\`\\(.*?\\) +\\([0-9]+\\)/\\([0-9]+\\)\\(?: +\\(done\\|doing\\|todo\\)\\)?\\'"
                          line)
        (let ((done (string-to-number (match-string 2 line)))
              (total (string-to-number (match-string 3 line))))
          (when (> total 0)
            (setq done (min done total))
            (push (list (match-string 1 line) done total
                        (cond ((match-string 4 line) (intern (match-string 4 line)))
                              ((= done total) 'done) ((= done 0) 'todo) (t 'doing)))
                  rows)))))
    (nreverse rows)))

(defun claude-transcript-blocks--bar-widths (rows room)
  "(OUTLINE . FILL) widths of ROWS in ROOM units, all on the scale of the largest total."
  (let ((scale (apply #'max (mapcar #'caddr rows))))
    (mapcar (lambda (r) (cons (max 1 (round (* room (/ (float (caddr r)) scale))))
                              (round (* room (/ (float (cadr r)) scale)))))
            rows)))

(defun claude-transcript-blocks--progress-text (rows label-width)
  "ROWS as text lines: label, a 10-cell ▰▱ bar on the shared scale, the count."
  (mapconcat (lambda (pair)
               (pcase-let ((`((,label ,done ,total ,_) . (,out . ,fill)) pair))
                 (format "  %s %s%s %d/%d\n" (string-pad label label-width)
                         (make-string fill ?▰) (make-string (- out fill) ?▱) done total)))
             (cl-mapcar #'cons rows (claude-transcript-blocks--bar-widths rows 10))
             ""))

(defun claude-transcript-blocks--color (face attribute fallback)
  "The color ATTRIBUTE of FACE from the theme, else FALLBACK."
  (let ((c (and (facep face) (face-attribute face attribute nil t))))
    (if (and (stringp c) (not (string-prefix-p "unspecified" c))) c fallback)))

(defun claude-transcript-blocks--progress-svg (rows label-width &optional columns)
  "ROWS as one SVG image COLUMNS (default the transcript's row) wide, bars
aligned after LABEL-WIDTH columns."
  (let* ((cw (frame-char-width)) (ch (frame-char-height))
         (count-width (* cw (+ 2 (apply #'max (mapcar (lambda (r) (length (format "%d/%d" (cadr r) (caddr r))))
                                                     rows)))))
         (width (* cw (or columns (- (claude-transcript--row-width) 8))))
         (x0 (* cw (+ 3 label-width)))
         (room (max cw (- width x0 count-width)))
         (svg (svg-create width (* ch (length rows))))
         (fg (claude-transcript-blocks--color 'default :foreground "#888888"))
         (dim (claude-transcript-blocks--color 'shadow :foreground fg))
         (fills `((done . ,(claude-transcript-blocks--color 'widgetry-status-done :foreground "#4caf50"))
                  (doing . ,(claude-transcript-blocks--color 'widgetry-status-pending :foreground "#ffb300"))))
         (family (claude-transcript-blocks--color 'default :family "monospace")))
    (cl-loop for r in rows for (out . fill) in (claude-transcript-blocks--bar-widths rows room)
             for y from 0 by ch
             for h = (* ch 0.6) for top = (+ y (* ch 0.2))
             do (pcase-let ((`(,label ,done ,total ,state) r))
                  (svg-text svg label :x (* cw 2) :y (+ y (* ch 0.78)) :fill fg
                            :font-family family :font-size (* ch 0.75))
                  (svg-rectangle svg x0 top out h :rx (/ h 2) :fill "none" :stroke dim
                                 :stroke-width 1)
                  (when (and (> fill 0) (alist-get state fills))
                    (svg-rectangle svg x0 top fill h :rx (/ h 2) :fill (alist-get state fills)))
                  (svg-text svg (format "%d/%d" done total) :x (+ x0 out cw) :y (+ y (* ch 0.78))
                            :fill dim :font-family family :font-size (* ch 0.75))))
    (svg-image svg :ascent 'center)))

(defun claude-transcript-blocks--progress (code)
  "Items of the progress block CODE: one string, its text shown as an SVG where
images show."
  (when-let* ((rows (claude-transcript-blocks--progress-parse code)))
    (or (claude-transcript-blocks--progress-scene rows)
        (claude-transcript-blocks--progress-image rows))))

(declare-function widgetry-scene-backend-for "widgetry-scene")

(defun claude-transcript-blocks--progress-scene (rows)
  "Items of ROWS as scene bars where scenes are shader surfaces (Neomacs), on the
shared scale by their widths; nil elsewhere or beyond a scene's limits."
  (when (and (require 'widgetry-scene nil t) (eq (widgetry-scene-backend-for) 'gpu))
    (claude-transcript-blocks--scene (claude-transcript-blocks-progress-scene-form rows))))

(defun claude-transcript-blocks-progress-scene-form (rows)
  "The scene form of the progress ROWS: a bar each, on the shared scale by width."
  (let ((scale (apply #'max (mapcar #'caddr rows))))
    (cons 'scene
          (cl-loop for (label done total state) in rows
                   collect (list 'bar :label label :value done :max total
                                 :width (max 2 (round (* 20 (/ (float total) scale))))
                                 :colour (pcase state ('done 'ok) ('doing 'warn) (_ 'dim)))))))

(defun claude-transcript-blocks--progress-image (rows)
  "Items of ROWS as text, shown as one SVG where images show."
  (let* ((label-width (apply #'max (mapcar (lambda (r) (string-width (car r))) rows)))
         (text (claude-transcript-blocks--progress-text rows label-width)))
    (list (claude-transcript-blocks--text
           (cond
            ((image-type-available-p (quote svg))
             (concat (propertize (string-remove-suffix "\n" text)
                                 'display `(when (display-images-p)
                                             . ,(claude-transcript-blocks--progress-svg
                                                 rows label-width)))
                     "\n"))
            (t text))))))

;;; Keys blocks: (keys GROUP (KEY LABEL)...), key caps with their labels

(defun claude-transcript-blocks--keys-cap (key)
  "An SVG key cap showing KEY, as wide as KEY and one line high."
  (let* ((cw (frame-char-width)) (ch (frame-char-height))
         (w (* cw (+ 2 (string-width key)))) (h (* ch 1.3))
         (svg (svg-create w h))
         (fg (claude-transcript-blocks--color 'default :foreground "#888888"))
         (dim (claude-transcript-blocks--color 'shadow :foreground fg)))
    (svg-rectangle svg 1 1 (- w 2) (- h 5) :rx 4 :fill "none" :stroke dim :stroke-width 1.5)
    (svg-line svg 4 (- h 2) (- w 4) (- h 2) :stroke dim :stroke-width 2)
    (svg-text svg key :x (/ w 2.0) :y (* ch 0.88) :text-anchor "middle" :fill fg
              :font-family (claude-transcript-blocks--color 'default :family "monospace")
              :font-size (* ch 0.75))
    (svg-image svg :ascent 'center)))

(defun claude-transcript-blocks--keys (forms)
  "Items of the keys FORMS, each (keys GROUP (KEY LABEL)...): the group, then a
line per key, its cap (in Neomacs the key in a rounded box face, an SVG where
images show, else the text [KEY]) and label; in Neomacs the group has a chip."
  (let (items)
    (dolist (form forms)
      (pcase form
        (`(keys ,(and group (pred stringp)) . ,keys)
         (let ((keys (seq-filter (lambda (k) (and (proper-list-p k) (= (length k) 2)
                                                  (seq-every-p #'stringp k)))
                                 (and (proper-list-p keys) keys)))
               (kw 1))
           (dolist (k keys) (setq kw (max kw (string-width (car k)))))
           (when keys
             (push (claude-transcript-blocks--text
                    "  " (if (require 'widgetry-scene nil t) (widgetry-scene-chip-string 'accent) "")
                    (cons group 'bold) "\n")
                   items)
             (dolist (k keys)
               (let* ((cap (format "[%s]" (car k)))
                      (shown (cond
                              ;; Neomacs: the key as real text in a rounded box face
                              ((and (require 'widgetry-scene nil t) (widgetry-scene-cards-p))
                               (propertize cap 'display
                                           (propertize (format " %s " (car k))
                                                       'face (widgetry-scene-card-face 'dim t))))
                              ((image-type-available-p 'svg)
                               (propertize cap 'display
                                           `(when (display-images-p)
                                              . ,(claude-transcript-blocks--keys-cap (car k)))))
                              (t cap))))
                 (push (claude-transcript-blocks--text
                        "    " shown (make-string (max 1 (- (+ kw 3) (string-width cap))) ?\s)
                        (cadr k) "\n")
                       items))))))))
    (nreverse items)))

;;; Layout blocks: (layout (row|col|panel ...)), a wireframe of named panels

(defun claude-transcript-blocks--layout-width (node)
  "The width fraction NODE asks for in a row, or nil: a panel's number, a
column's widest child's."
  (pcase node
    (`(panel ,_ ,(and w (pred numberp)) . ,_) w)
    (`(col . ,kids) (let ((ws (delq nil (mapcar #'claude-transcript-blocks--layout-width kids))))
                      (and ws (apply #'max ws))))))

(defun claude-transcript-blocks--layout-height (node)
  "The height fraction NODE asks for in a column, or nil: a panel's :h."
  (pcase node
    (`(panel ,_ . ,rest) (plist-get (if (numberp (car rest)) (cdr rest) rest) :h))))

(defun claude-transcript-blocks--layout-split (kids size-of from len)
  "The (START . LENGTH) spans of KIDS along FROM and LEN: SIZE-OF gives a
fraction or nil (an equal share of what is left), all scaled to fill LEN."
  (let* ((sizes (mapcar size-of kids))
         (known (apply #'+ (delq nil (copy-sequence sizes))))
         (open (seq-count #'null sizes))
         (share (if (> open 0) (/ (max 0.1 (- 1.0 known)) open) 0))
         (sizes (mapcar (lambda (s) (or s share)) sizes))
         (total (apply #'+ sizes)) (at from) spans)
    (dolist (s sizes)
      (push (cons at (* len (/ s total))) spans)
      (setq at (+ at (* len (/ s total)))))
    (nreverse spans)))

(defun claude-transcript-blocks--layout-rects (node x y w h)
  "The panels of NODE in the box X Y W H as (NAME X Y W H), fractions of 1."
  (pcase node
    (`(panel ,(and name (pred stringp)) . ,_) (list (list name x y w h)))
    (`(row . ,kids)
     (cl-loop for kid in kids
              for (sx . sw) in (claude-transcript-blocks--layout-split
                                kids #'claude-transcript-blocks--layout-width x w)
              append (claude-transcript-blocks--layout-rects kid sx y sw h)))
    (`(col . ,kids)
     (cl-loop for kid in kids
              for (sy . sh) in (claude-transcript-blocks--layout-split
                                kids #'claude-transcript-blocks--layout-height y h)
              append (claude-transcript-blocks--layout-rects kid x sy w sh)))))

(defun claude-transcript-blocks--layout-text (rects cols rows)
  "RECTS drawn as a box-drawing sketch of COLS by ROWS characters, each panel's
name set in its top edge."
  (let ((grid (make-vector rows nil)) labels
        ;; edge bits (1 up, 2 down, 4 left, 8 right) of a cell, as its box character
        (chars [?\s ?│ ?│ ?│ ?─ ?┘ ?┐ ?┤ ?─ ?└ ?┌ ?├ ?─ ?┴ ?┬ ?┼]))
    (dotimes (i rows) (aset grid i (make-vector cols 0)))
    (dolist (r rects)
      (pcase-let* ((`(,name ,x ,y ,w ,h) r)
                   (x0 (round (* x (1- cols)))) (x1 (max (+ x0 2) (round (* (+ x w) (1- cols)))))
                   (y0 (round (* y (1- rows)))) (y1 (max (+ y0 1) (round (* (+ y h) (1- rows))))))
        (cl-flet ((edge (cx cy bit) (aset (aref grid cy) cx (logior (aref (aref grid cy) cx) bit))))
          (cl-loop for cx from x0 to x1
                   for bits = (logior (if (> cx x0) 4 0) (if (< cx x1) 8 0))
                   do (edge cx y0 bits) (edge cx y1 bits))
          (cl-loop for cy from y0 to y1
                   for bits = (logior (if (> cy y0) 1 0) (if (< cy y1) 2 0))
                   do (edge x0 cy bits) (edge x1 cy bits)))
        (push (list x0 y0 (truncate-string-to-width (concat " " name " ") (max 0 (- x1 x0 1))))
              labels)))
    (dotimes (cy rows)
      (dotimes (cx cols)
        (aset (aref grid cy) cx (aref chars (aref (aref grid cy) cx)))))
    (pcase-dolist (`(,x0 ,y0 ,label) labels)
      (cl-loop for ch across label for cx from (1+ x0) do (aset (aref grid y0) cx ch)))
    (mapconcat (lambda (line) (concat "    " (string-trim-right (concat line)))) grid "\n")))

(defun claude-transcript-blocks--layout-svg (rects width height)
  "RECTS as an SVG wireframe WIDTH by HEIGHT pixels in the theme's colours: the
name and its width in percent in each panel."
  (let* ((svg (svg-create width height))
         (ch (frame-char-height))
         (fg (claude-transcript-blocks--color 'default :foreground "#888888"))
         (dim (claude-transcript-blocks--color 'shadow :foreground fg))
         (fill (claude-transcript-blocks--color 'secondary-selection :background "#333333"))
         (family (claude-transcript-blocks--color 'default :family "monospace")))
    (pcase-dolist (`(,name ,x ,y ,w ,h) rects)
      (let ((px (+ 1 (* x (- width 2)))) (py (+ 1 (* y (- height 2))))
            (pw (- (* w (- width 2)) 3)) (ph (- (* h (- height 2)) 3)))
        (svg-rectangle svg px py pw ph :rx 3 :fill fill :stroke dim :stroke-width 1.5)
        (svg-text svg name :x (+ px (/ pw 2.0)) :y (+ py (/ ph 2.0)) :text-anchor "middle"
                  :fill fg :font-family family :font-size (* ch 0.75))
        (svg-text svg (format "%d%%" (round (* 100 w))) :x (+ px (/ pw 2.0)) :y (+ py (/ ph 2.0) ch)
                  :text-anchor "middle" :fill dim :font-family family :font-size (* ch 0.6))))
    (svg-image svg :ascent 'center)))

(defun claude-transcript-blocks--layout (forms)
  "Items of the layout FORMS, the one form (layout NODE), NODE a (panel NAME
[WIDTH] [:h HEIGHT]), (row NODE...) or (col NODE...): in Neomacs cards of real
text, an SVG wireframe where images show, else a box-drawing sketch."
  (pcase forms
    (`((layout ,node))
     (when-let* ((rects (claude-transcript-blocks--layout-rects node 0.0 0.0 1.0 1.0)))
       (let* ((cols (max 24 (min 72 (- (claude-transcript--row-width) 8))))
              (rows (if claude-transcript-phone 12 14))
              (text (claude-transcript-blocks--layout-text rects cols rows)))
         (list (claude-transcript-blocks--text
                (cond
                 ((and (require 'widgetry-scene nil t) (widgetry-scene-cards-p)
                       (not claude-transcript-phone))
                  (concat (mapconcat
                           (lambda (line) (concat "    " line))
                           (widgetry-scene-cards-grid
                            (mapcar (pcase-lambda (`(,name ,x ,y ,w ,h))
                                      (let ((x0 (round (* x cols))) (y0 (round (* y rows))))
                                        (list name x0 y0 (- (round (* (+ x w) cols)) x0)
                                              (- (round (* (+ y h) rows)) y0) 'accent
                                              (format "%d%%" (round (* 100 w))))))
                                    rects)
                            cols rows)
                           "\n")
                          "\n"))
                 ((and (image-type-available-p 'svg) (not claude-transcript-phone))
                  (concat (propertize (concat text) 'display
                                      `(when (display-images-p)
                                         . ,(claude-transcript-blocks--layout-svg
                                             rects (* (frame-char-width) (+ 4 cols))
                                             (* (frame-char-height) rows))))
                          "\n"))
                 (t (concat text "\n"))))))))))

;;; Rows blocks: (rows (TOOL :field VALUE... [:result TEXT] [:error t] [:before PLIST] [:after PLIST])...)

(defvar claude-transcript--results)
(declare-function claude-transcript--fmt-tool "claude-transcript-tools")

(defun claude-transcript-blocks--rows-line (name plist n)
  "The settled row of the fake tool call NAME with the fields of PLIST, record N.
:result is its result text, :error t makes it a failed one; the rest is the
input."
  (require 'claude-transcript-tools)
  (let* ((id (format "rows%d" n))
         (input (cl-loop for (k v) on plist by #'cddr
                         unless (memq k '(:result :error :before :after))
                         ;; the real rows take absolute paths, so a relative one is made so
                         collect (cons (intern (substring (symbol-name k) 1))
                                       (if (and (eq k :file_path) (stringp v))
                                           (expand-file-name v)
                                         v))))
         (claude-transcript--results (make-hash-table :test #'equal)))
    (when (plist-member plist :result)
      (puthash id `((content . ,(or (plist-get plist :result) ""))
                    (is_error . ,(and (plist-get plist :error) t)))
               claude-transcript--results))
    (string-trim-right (claude-transcript--fmt-tool name input id) "\n")))

(defun claude-transcript-blocks--rows (forms)
  "Items of the rows FORMS, the one form (rows (TOOL :field VALUE...)...): each
record as the settled row the transcript draws for that tool call.  A record
with :before and :after (plists laid over its fields) draws both, one under the
other, labelled."
  (pcase forms
    (`((rows . ,records))
     (let ((n 0) items)
       (dolist (r (and (proper-list-p records) records))
         (when (and (consp r) (or (symbolp (car r)) (stringp (car r))) (plistp (cdr r)))
           (let* ((name (format "%s" (car r))) (plist (cdr r)))
             (cl-flet ((row (p label)
                         (push (claude-transcript-blocks--text
                                (if label (cons (format "  %-7s" label) 'shadow) "")
                                (claude-transcript-blocks--rows-line name p (cl-incf n)) "\n")
                               items)))
               (if (or (plist-get plist :before) (plist-get plist :after))
                   (let ((base (cl-loop for (k v) on plist by #'cddr
                                        unless (memq k '(:before :after)) append (list k v))))
                     (row (append (plist-get plist :before) base) "before")
                     (row (append (plist-get plist :after) base) "after"))
                 (row plist nil))))))
       (nreverse items)))))

;;; Live blocks: (live SOURCE ARG...), redrawn in place when SOURCE changes

;; An app draws a source: it hooks `live-text' (SPEC to the drawn string, nil for another
;; source) and `live-start' (SPEC, to watch the source and call `claude-transcript-blocks-live-redraw').

(defun claude-transcript-blocks--live-mark (text file)
  "TEXT with \"● live · updated HH:MM\" (the time FILE last changed)
at the right of its first line; on the phone \"(live, updated HH:MM)\" after it."
  (let* ((time (format-time-string
                "%H:%M" (file-attribute-modification-time (file-attributes file))))
         (eol (or (string-search "\n" text) (length text)))
         (mark (if claude-transcript-phone
                   (propertize (format "  (live, updated %s)" time) 'face 'shadow)
                 (concat (propertize " " 'display '(space :align-to (- right 22)))
                         (propertize "●" 'face 'shadow 'claude-transcript-live-dot t)
                         (propertize (format " live · updated %s" time) 'face 'shadow)))))
    (concat (substring text 0 eol) mark (substring text eol))))

(defun claude-transcript-blocks--live-flash (from to)
  "Light the live dot between FROM and TO for a second."
  (when-let* ((pos (text-property-any from to 'claude-transcript-live-dot t))
              (buf (current-buffer))
              (old (get-text-property pos 'face)))
    (put-text-property pos (1+ pos) 'face 'widgetry-status-done)
    (run-at-time 1 nil
                 (lambda ()
                   (when (buffer-live-p buf)
                     (with-current-buffer buf
                       (let ((inhibit-read-only t) (modified (buffer-modified-p)))
                         (put-text-property pos (1+ pos) 'face old)
                         (set-buffer-modified-p modified))))))))

(defun claude-transcript-blocks--live-text (spec)
  "The drawn text of the live SPEC (SOURCE ARG...), or nil."
  (neomoon-apps-first 'live-text spec))

(defun claude-transcript-blocks--live (forms)
  "Items of the live FORMS, the one form (live SOURCE ARG...): its text, marked
with the spec so a change of the source redraws it."
  (pcase forms
    (`((live . ,spec))
     (when-let* ((text (claude-transcript-blocks--live-text spec)))
       (neomoon-apps-run 'live-start spec)
       (list (propertize text 'claude-transcript-live spec))))))

(defun claude-transcript-blocks-live-redraw ()
  "Redraw the live blocks of every buffer in place, as their sources are now.
Only the block's text is replaced; the transcript is not drawn again."
  (dolist (buf (buffer-list))
    (with-current-buffer buf
      (let ((pos (point-min)) runs)
        (while (setq pos (text-property-not-all pos (point-max) 'claude-transcript-live nil))
          (let ((end (or (next-single-property-change pos 'claude-transcript-live)
                         (point-max))))
            (push (list (copy-marker pos) (copy-marker end) (get-text-property pos 'claude-transcript-live))
                  runs)
            (setq pos end)))
        (when runs
          ;; Every window keeps its first visible line, whatever height the block takes
          (claude-transcript--keeping-windows
           0
           (lambda ()
             (let ((inhibit-read-only t) (modified (buffer-modified-p)))
               (save-excursion
                 (pcase-dolist (`(,from ,to ,spec) runs)
                   (when-let* ((text (claude-transcript-blocks--live-text spec)))
                     (goto-char from)
                     (delete-region from to)
                     (insert (claude-transcript--drawn (propertize text 'claude-transcript-live spec)))
                     (claude-transcript-blocks--live-flash from (point)))))
               (set-buffer-modified-p modified)))))))))

(defun claude-transcript-blocks--wrap (symbol forms)
  "FORMS of a block as one (SYMBOL ...) form: kept when written so, else the bare
list.  A bare block is its parts one after another, for example
\(\"Question\" (a \"A\") :pick a) or the steps and rows alone."
  (if (eq (car-safe (car forms)) symbol)
      (car forms)
    (cons symbol (if (stringp (car-safe (car forms)))
                     (append (car forms) (cdr forms))
                   forms))))

(defun claude-transcript-blocks-items (language forms group)
  "The drawable items of the block LANGUAGE holding FORMS, in GROUP, or nil.
Each block may be written bare or wrapped in (LANGUAGE ...)."
  (when forms
    (pcase language
      ("status" (mapcan #'claude-transcript-blocks--status forms))
      ("result" (claude-transcript-blocks--result (claude-transcript-blocks--wrap 'result forms)))
      ("choice" (claude-transcript-blocks--choice (claude-transcript-blocks--wrap 'choice forms) group))
      ("steps" (claude-transcript-blocks--steps
                (list (if (eq (car-safe (car forms)) 'steps) (car forms) (cons 'steps forms)))
                group))
      ("compare" (claude-transcript-blocks--compare
                  (list (if (eq (car-safe (car forms)) 'compare)
                            (car forms)
                          (cons 'compare forms)))))
      ("layout" (claude-transcript-blocks--layout
                 (list (if (eq (car-safe (car forms)) 'layout) (car forms) (cons 'layout forms)))))
      ("rows" (claude-transcript-blocks--rows
               (list (if (eq (car-safe (car forms)) 'rows) (car forms) (cons 'rows forms)))))
      ("keys" (claude-transcript-blocks--keys
               (seq-filter (lambda (f) (eq (car-safe f) 'keys)) forms)))
      ("live" (claude-transcript-blocks--live
               (list (if (eq (car-safe (car forms)) 'live) (car forms) (cons 'live forms)))))
      ("scene" (claude-transcript-blocks--scene
                (if (eq (car-safe (car forms)) 'scene) (car forms) (cons 'scene forms)))))))

;;; scene: display widgets from data (widgetry-scene), live through :bind

(declare-function widgetry-scene-parse "widgetry-scene")
(declare-function widgetry-scene-publish "widgetry-scene")
(declare-function widgetry-scene-node-label "widgetry-scene")
(declare-function widgetry-scene-node-bind "widgetry-scene")
(declare-function neomoon-stage-bind-start "neomoon-stage-bind")
(defvar widgetry-scene-limits)
(defvar neomoon-stage-publish-functions)

(defun claude-transcript-blocks--scene-follow ()
  "Move the scene nodes bound to a topic when it is published (not on the phone:
it has no bus)."
  (unless claude-transcript-phone
    (when (require 'neomoon-stage-bind nil t)
      (add-hook 'neomoon-stage-publish-functions #'widgetry-scene-publish)
      (unless noninteractive (neomoon-stage-bind-start)))))

(defun claude-transcript-blocks--scene (form)
  "Items of the scene FORM: one line a node, each a `widgetry-scene' spec; nil
when FORM is not a valid scene, so its source stays."
  (when (require 'widgetry-scene nil t)
    (let ((source (prin1-to-string form)))
      (when-let* (((<= (length source) (plist-get widgetry-scene-limits :source)))
                  (nodes (ignore-errors (widgetry-scene-parse form))))
        (when (seq-some #'widgetry-scene-node-bind nodes)
          (claude-transcript-blocks--scene-follow))
        (let ((width (apply #'max (mapcar (lambda (n) (string-width (widgetry-scene-node-label n))) nodes))))
          (cl-loop for i from 0 below (length nodes)
                   append (list (claude-transcript-blocks--text "  ")
                                (list :type 'scene :source source :index i :label-width width)
                                (claude-transcript-blocks--text "\n"))))))))

(defun claude-transcript-blocks-format (source language code)
  "The block SOURCE of LANGUAGE holding CODE as drawn items, or nil.  CODE is data."
  (when (bound-and-true-p claude-transcript--widget-message)
    (condition-case nil
        (let ((group (format "block%d" (setq claude-transcript--widget-blocks
                                             (1+ claude-transcript--widget-blocks))))
              (read-circle nil) (start 0) forms)
          (while (and (not (equal language "progress")) (string-match-p "[^ \t\n]" code start))
            (pcase-let ((`(,form . ,end) (read-from-string code start)))
              (push form forms)
              (setq start end)))
          (setq forms (nreverse forms))
          (when-let* ((items (if (equal language "progress")
                                 (claude-transcript-blocks--progress code)
                               (claude-transcript-blocks-items language forms group))))
            (claude-transcript--source source group items
                                       forms language)))
      (error nil))))

(defun claude-transcript-blocks-answer (language forms chosen)
  "The new source of the LANGUAGE block FORMS after the button CHOSEN was pressed."
  (format "```%s\n%s\n```\n" language
          (mapconcat (lambda (form)
                       (prin1-to-string
                        (if (eq (car-safe form) 'choice)
                            (let ((tail (seq-drop-while (lambda (r) (not (keywordp r))) form)))
                              (append (seq-take-while (lambda (r) (not (keywordp r))) form)
                                      (list :chosen (intern chosen))
                                      (cl-loop for (k v) on tail by #'cddr
                                               unless (eq k :chosen) append (list k v))))
                          form)))
                     (if (equal language "choice")
                         (list (claude-transcript-blocks--wrap 'choice forms))
                       forms)
                     "\n")))

(defun claude-transcript-blocks-copy (widget &rest _)
  "Put the command of the copy button WIDGET in the kill ring."
  (let ((text (plist-get (widget-get widget :claude-spec) :text)))
    (kill-new text)
    (message "Copied: %s" text)))

(provide 'claude-transcript-blocks)
;;; claude-transcript-blocks.el ends here
