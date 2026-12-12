;;; claude-transcript-viewport.el --- Draw only the transcript nodes near the windows -*- lexical-binding: t -*-

;; SPDX-License-Identifier: Unlicense

;;; Commentary:

;; A transcript of hundreds of messages keeps real text only around the windows that show it.
;; Every other node is a placeholder: as many blank lines as the node has, so the scroll bar and
;; the distances stay right, and nothing else.  Scrolling makes the nodes entering the view real
;; (`window-scroll-functions' and `post-command-hook': the nodes at the window at once, the rest
;; of the margin when Emacs is idle) and the ones far away placeholders again.  It is plain Lisp
;; over `neomoon-view', so GNU Emacs (phone, tty) and Neomacs do the same.
;;
;; A node is real when it lies within `claude-transcript-viewport-screens' screens of a window or
;; of point, and stays real until it is 1.5 times that far away.  A window start and point stay on
;; their rows when a placeholder turns real (`neomoon-view-call-keeping-point'), so nothing jumps.
;; Nodes without a model node (the heading, the tail) are always real.
;;
;; What the placeholders hide:
;; - isearch sees only real text, so it starts by making every node real; they go back to
;;   placeholders once the search is over.
;; - A copy that reaches a placeholder makes every node real first, so it copies the text.
;; - Links and widgets live in real nodes only; a node that scrolls away loses its overlays and
;;   gets them again when it is drawn.
;; - A fold or redraw of a placeholder waits: the node draws from its state when it turns real.
;; - `claude-transcript-viewport' nil, or `claude-transcript-viewport-all' bound, draws every node.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'neomoon-view)
(require 'neomoon-sched)
(require 'claude-transcript-model)

(declare-function claude-errwatch-record "claude-errwatch")
(declare-function claude-transcript--filter-substring "claude-transcript-widgets")
(declare-function claude-transcript-view--list "claude-transcript-view")
(declare-function claude-transcript-view--entry "claude-transcript-view")
(declare-function claude-transcript-view--seen-p "claude-transcript-view")
(declare-function claude-transcript-view--print "claude-transcript-view")
(declare-function claude-transcript-view--open-p "claude-transcript-view")
(declare-function claude-transcript-view-tool-shown "claude-transcript-view")

(defcustom claude-transcript-viewport t
  "Non-nil: a transcript draws only the nodes near its windows."
  :group 'claude-transcript :type 'boolean)

(defcustom claude-transcript-viewport-screens 1.0
  "Screens of nodes drawn above and below each window (about three screens in all)."
  :group 'claude-transcript :type 'number)

(defvar claude-transcript-viewport-all nil
  "Non-nil: every node is real.  Bound by what needs all the text.")

(defvar claude-transcript-viewport--quick nil
  "Non-nil while a scroll draws the nodes at a window: margin 1/4 screen.")

(defvar claude-transcript-viewport--scrolled nil
  "While `window-scroll-functions' run, (WINDOW . START): the window's new start.")

;;;; Placeholders

(defun claude-transcript-viewport--print (data)
  "Insert the blank lines of the placeholder DATA."
  (insert (propertize (make-string (plist-get data :lines) ?\n) 'claude-viewport t)))

(defun claude-transcript-viewport--placeholder-p (entry)
  (plist-get (nth 2 entry) :placeholder))

(defun claude-transcript-viewport-placeholder-p (key)
  "Non-nil when the node KEY is drawn as a placeholder now."
  (when-let* ((e (seq-find (lambda (e) (equal (car e) key)) neomoon-view--last)))
    (claude-transcript-viewport--placeholder-p e)))

(defun claude-transcript-viewport--estimate (node open)
  "About how many lines NODE takes when drawn, OPEN or not."
  (let* ((d (claude-transcript-node-data node)) (kind (claude-transcript-node-kind node))
         (text (plist-get d :text)))
    (cond ((and (eq kind 'tool) (not (claude-transcript-view-tool-shown d))) 0)
          ((and (memq kind '(think tool note)) (not open)) 2)
          ((stringp text) (+ 2 (cl-count ?\n text) (/ (length text) 100)))
          (t 3))))

(defun claude-transcript-viewport--height (node last)
  "The lines of NODE: those drawn now (LAST: key to entry), else an estimate."
  (let* ((key (claude-transcript-node-key node)) (e (gethash key last)))
    (cond ((and e (claude-transcript-viewport--placeholder-p e)) (plist-get (nth 2 e) :lines))
          ((and e (neomoon-view-region key))
           (let ((r (neomoon-view-region key))) (count-lines (car r) (cdr r))))
          (t (claude-transcript-viewport--estimate node (claude-transcript-view--open-p node))))))

(defun claude-transcript-viewport--placeholder (node last)
  "The neomoon-view entry of NODE drawn as a placeholder."
  (let ((h (claude-transcript-viewport--height node last)))
    (list (claude-transcript-node-key node) (list 'placeholder h)
          (list :printer #'claude-transcript-viewport--print :placeholder t :lines h :node node))))

;;;; Which nodes are near

(defun claude-transcript-viewport--screen ()
  "The lines of a screen: the tallest window of this buffer, else a default."
  (or (cl-loop for w in (get-buffer-window-list nil nil t) maximize (window-body-height w))
      (max 30 (frame-height))))

(defun claude-transcript-viewport--anchors (index n first)
  "The places in INDEX (key to place; N nodes, FIRST's key) the windows show.
The heading is place 0, the tail the last place."
  (let* (out (first-pos (and first (car (neomoon-view-region first)))))
    (cl-flet ((add (pos)
                (let ((key (neomoon-view-key-at (min pos (max (point-min) (1- (point-max)))))))
                  (push (or (and key (gethash key index))
                            (if (and first-pos (< pos first-pos)) 0 (1- n)))
                        out))))
      (add (point))
      (dolist (w (get-buffer-window-list nil nil t))
        (let ((start (if (eq w (car claude-transcript-viewport--scrolled))
                         (cdr claude-transcript-viewport--scrolled)
                       (window-start w))))
          (add start)
          (add (save-excursion (goto-char start) (vertical-motion (window-body-height w) w) (point))))))
    out))

(defun claude-transcript-viewport--band (nodes last)
  "(LO HI KLO KHI): the places in NODES to draw and to keep drawn.
LAST maps a key to its entry in the buffer now."
  (let* ((v (vconcat nodes)) (n (length v)) (index (make-hash-table :test #'equal))
         (windows (get-buffer-window-list nil nil t))
         (margin (* (if claude-transcript-viewport--quick 0.25 claude-transcript-viewport-screens)
                    (if windows 1 2) (claude-transcript-viewport--screen)))
         (anchors (progn (dotimes (i n) (puthash (claude-transcript-node-key (aref v i)) i index))
                         (if (zerop n) (list 0)
                           (or (and windows (claude-transcript-viewport--anchors
                                             index n (claude-transcript-node-key (aref v 0))))
                               (list (1- n)))))))
    (cl-flet ((reach (from step budget)
                (let ((i from) (seen 0))
                  (while (and (< seen budget) (< -1 (+ i step) n))
                    (cl-incf i step)
                    (cl-incf seen (claude-transcript-viewport--height (aref v i) last)))
                  i)))
      (let ((lo (apply #'min anchors)) (hi (apply #'max anchors)))
        (list (reach lo -1 margin) (reach hi 1 margin)
              (reach lo -1 (* 1.5 margin)) (reach hi 1 (* 1.5 margin)))))))

(defun claude-transcript-viewport--last ()
  "Hash of key to entry for what the buffer shows now."
  (let ((h (make-hash-table :test #'equal)))
    (dolist (e neomoon-view--last) (puthash (car e) e h))
    h))

(defun claude-transcript-viewport-shape (pairs entry)
  "The view entries of PAIRS, (NODE . SEEN) each, in order.
ENTRY makes the real entry of a node and SEEN; a far node is a placeholder."
  (if (or claude-transcript-viewport-all (not claude-transcript-viewport))
      (mapcar (lambda (p) (funcall entry (car p) (cdr p))) pairs)
    (let* ((last (claude-transcript-viewport--last))
           (band (claude-transcript-viewport--band (mapcar #'car pairs) last)) (i -1))
      (mapcar (lambda (p)
                (cl-incf i)
                (let* ((e (gethash (claude-transcript-node-key (car p)) last))
                       (real (and e (not (claude-transcript-viewport--placeholder-p e)))))
                  (if (or (<= (nth 0 band) i (nth 1 band))
                          (and real (<= (nth 2 band) i (nth 3 band))))
                      (funcall entry (car p) (cdr p))
                    (claude-transcript-viewport--placeholder (car p) last))))
              pairs))))

;;;; Keeping the view in step

(defun claude-transcript-viewport--render ()
  (neomoon-view-draw (claude-transcript-view--list) #'claude-transcript-view--print))

(defun claude-transcript-viewport--ahead (lines window)
  "Move point about LINES screen lines forward, never past where WINDOW would.
Logical lines and a characters-per-row cap bound it, so no layout is needed."
  (let ((limit (min (point-max) (+ (point) (* lines (max 1 (window-body-width window)))))))
    (forward-line lines)
    (when (> (point) limit) (goto-char limit))))

(defun claude-transcript-viewport--near-placeholder-p ()
  "Non-nil when a placeholder lies at a window or a quarter screen from it.
Looks at five places per window, so a scroll that needs nothing costs nothing."
  (let ((found nil))
    (dolist (w (get-buffer-window-list nil nil t))
      (let* ((start (if (eq w (car claude-transcript-viewport--scrolled))
                        (cdr claude-transcript-viewport--scrolled) (window-start w)))
             (height (window-body-height w)) (m (max 1 (/ height 4))))
        (save-excursion
          (dolist (lines (list (- m) 0 height (+ height m)))
            (goto-char start)
            (if (> lines 0) (claude-transcript-viewport--ahead lines w) (forward-line lines))
            (when (get-text-property (point) 'claude-viewport) (setq found t))))))
    (or found (get-text-property (point) 'claude-viewport))))

(defun claude-transcript-viewport--promote ()
  "Make the placeholders at the windows real, in place."
  (let* ((last (claude-transcript-viewport--last))
         (nodes (delq nil (mapcar (lambda (e) (plist-get (nth 2 e) :node)) neomoon-view--last)))
         (claude-transcript-viewport--quick t)
         (band (claude-transcript-viewport--band nodes last)) (i -1) news)
    (dolist (node nodes)
      (cl-incf i)
      (when (and (<= (nth 0 band) i (nth 1 band))
                 (claude-transcript-viewport--placeholder-p (gethash (claude-transcript-node-key node) last)))
        (push (claude-transcript-view--entry node (claude-transcript-view--seen-p node)) news)))
    (when news (neomoon-view-update-many (nreverse news)))))

(defun claude-transcript-viewport-settle ()
  "Draw the margin around the windows and make the far nodes placeholders."
  (when (and claude-transcript-viewport neomoon-view--ewoc)
    (claude-transcript-viewport--render)))

(defun claude-transcript-viewport-settle-later ()
  "Settle when Emacs is idle."
  (let ((buffer (current-buffer)))
    (neomoon-sched-after-idle
     0.3 (lambda () (when (buffer-live-p buffer) (with-current-buffer buffer (claude-transcript-viewport-settle))))
     (cons 'transcript-viewport buffer))))

(defvar-local claude-transcript-viewport--checked nil
  "(TICK . SCROLL) at the last check that found no placeholder near.")

(defvar-local claude-transcript-viewport--last-scroll nil
  "(WINDOW . START) of the last window scroll.")

(defun claude-transcript-viewport-sync ()
  "Make real the nodes at the windows now; the margin follows when idle.
The windows are looked at only when the text or a window start changed, or point
is on a placeholder."
  (when (and claude-transcript-viewport (not claude-transcript-viewport-all) neomoon-view--ewoc)
    (condition-case err
        (let ((state (cons (buffer-chars-modified-tick) claude-transcript-viewport--last-scroll)))
          (when (and (or (not (equal state claude-transcript-viewport--checked))
                         (get-text-property (point) 'claude-viewport))
                     (get-buffer-window-list nil nil t))
            (if (claude-transcript-viewport--near-placeholder-p)
                (progn (claude-transcript-viewport--promote)
                       (claude-transcript-viewport-settle-later))
              (setq claude-transcript-viewport--checked state))))
      (error (when (fboundp 'claude-errwatch-record)
               (claude-errwatch-record "error" "claude-transcript-viewport" err))))))

(defun claude-transcript-viewport--scroll (window start)
  "A `window-scroll-functions' function: WINDOW is about to show from START."
  (when (eq (window-buffer window) (current-buffer))
    (let ((claude-transcript-viewport--scrolled (cons window start)))
      (setq claude-transcript-viewport--last-scroll claude-transcript-viewport--scrolled)
      (claude-transcript-viewport-sync))))

(defun claude-transcript-viewport-realize ()
  "Make every node real; the next settle takes the far ones back."
  (let ((claude-transcript-viewport-all t)) (claude-transcript-viewport--render))
  (claude-transcript-viewport-settle-later))

(defun claude-transcript-viewport--isearch ()
  (let ((claude-transcript-viewport-all t)) (claude-transcript-viewport--render)))

(defun claude-transcript-viewport--isearch-end ()
  (claude-transcript-viewport-settle-later))

(defun claude-transcript-viewport-filter-substring (start end delete)
  "The `filter-buffer-substring-function': START to END, real text; DELETE too."
  (let ((s (copy-marker start)) (e (copy-marker end t)))
    (when (cl-some (lambda (e) (claude-transcript-viewport--placeholder-p e)) neomoon-view--last)
      (claude-transcript-viewport-realize))
    (prog1 (claude-transcript--filter-substring (marker-position s) (marker-position e) delete)
      (set-marker s nil) (set-marker e nil))))

(defun claude-transcript-viewport-enable ()
  "Keep this buffer's drawn nodes near its windows."
  (add-hook 'window-scroll-functions #'claude-transcript-viewport--scroll nil t)
  (add-hook 'post-command-hook #'claude-transcript-viewport-sync nil t)
  (add-hook 'isearch-mode-hook #'claude-transcript-viewport--isearch nil t)
  (add-hook 'isearch-mode-end-hook #'claude-transcript-viewport--isearch-end nil t)
  (setq-local filter-buffer-substring-function #'claude-transcript-viewport-filter-substring))

(provide 'claude-transcript-viewport)
;;; claude-transcript-viewport.el ends here
