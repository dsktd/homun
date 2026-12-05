;;; claude-transcript-fade.el --- Arrival fade of new entries -*- coding: utf-8; lexical-binding: t -*-

;; SPDX-License-Identifier: Unlicense

;;; Commentary:

;; Arrival fade of new entries.  Split from claude-transcript.el.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'seq)
(require 'subr-x)
(require 'neomoon-dir)

(declare-function claude-transcript-blocks--color "claude-transcript-blocks")

;;;; Arrival fade
;; On Neomacs (`gpu-fx') entries that arrive while the buffer is open come in as
;; `claude-transcript-fade-style' says, each piece over
;; `claude-transcript-fade-seconds', eased out-cubic: an overlay whose foreground
;; goes from the background's to the default's, and with a swipe, on each new line
;; a `before-string' space (after the line's own prefix, so the margin bars stay)
;; that shrinks from `claude-transcript-fade-pixels' to nothing.  `stagger' fades
;; and swipes line by line, each `claude-transcript-fade-stagger' seconds after the
;; previous one, like text being streamed.  A timer runs at
;; `claude-transcript--fade-fps' until the last piece ends, then deletes the
;; overlays and itself, so nothing keeps redrawing.  A render, a scroll or earlier
;; turns loaded never fade; nor does a reply its stream already showed.

(defvar claude-transcript-fade-style 'fade-swipe
  "How a new entry comes in: off, fade, fade-swipe, or stagger (line by line).")
(defvar claude-transcript-fade-seconds 0.25 "How long a new entry, or each line of a stagger, fades in.")
(defvar claude-transcript-fade-stagger 0.03 "Seconds between the starts of two lines of a stagger.")
(defvar claude-transcript-fade-pixels 32 "How far left of its rest a new entry starts.")
(defconst claude-transcript--fade-fps 60)
(defconst claude-transcript--fade-lines 200 "Lines that swipe or stagger; later lines come in with the last.")
(declare-function neomoon-has "neomoon-host")

(defun claude-transcript--fade-p ()
  (and (memq claude-transcript-fade-style '(fade fade-swipe stagger))
       (display-graphic-p) (require 'neomoon-host nil t) (neomoon-has 'gpu-fx)))

(defun claude-transcript--fade-frame (piece bg fg k)
  "Draw PIECE, a vector [OVERLAY GAPS DELAY LAST-K], at progress K (0 to 1, eased)."
  (unless (eql k (aref piece 3))
    (aset piece 3 k)
    (overlay-put (aref piece 0) 'face
                 (list :foreground
                       (apply #'color-rgb-to-hex
                              (append (cl-mapcar (lambda (b f) (+ b (* k (- f b)))) bg fg)
                                      '(2)))))
    (when (aref piece 1)
      (let ((gap (propertize " " 'display
                             `(space :width (,(round (* (- 1 k) claude-transcript-fade-pixels)))))))
        (dolist (row (aref piece 1)) (overlay-put row 'before-string gap))))))

(defun claude-transcript--fade-pieces (beg end)
  "The pieces of BEG to END as `claude-transcript-fade-style' brings them in."
  (let* ((swipe (memq claude-transcript-fade-style '(fade-swipe stagger)))
         (stagger (eq claude-transcript-fade-style 'stagger))
         (starts (save-excursion
                   (goto-char beg)
                   (unless (bolp) (forward-line 1))
                   (let (starts)
                     (while (and (< (point) end) (< (length starts) claude-transcript--fade-lines))
                       (push (point) starts)
                       (forward-line 1))
                     (nreverse starts))))
         (piece (lambda (from to gaps delay)
                  (let ((ov (make-overlay from to nil t nil)))
                    (overlay-put ov 'priority 1000)
                    (vector ov (and swipe (mapcar (lambda (p) (make-overlay p p)) gaps)) delay nil)))))
    (if (not stagger)
        (list (funcall piece beg end starts 0))
      (let ((bounds (append (unless (eql (car starts) beg) (list beg)) starts))
            (i 0) pieces)
        (while bounds
          (let ((from (pop bounds)))
            (push (funcall piece from (or (car bounds) end) (and (memq from starts) (list from))
                           (* i claude-transcript-fade-stagger))
                  pieces)
            (cl-incf i)))
        (nreverse pieces)))))

(defun claude-transcript--fade-in (beg end)
  "Bring the text from BEG to END in; return the overlay of its first piece."
  (let* ((bg (color-name-to-rgb (claude-transcript-blocks--color 'default :background "#000000")))
         (fg (color-name-to-rgb (claude-transcript-blocks--color 'default :foreground "#ffffff")))
         (pieces (claude-transcript--fade-pieces beg end))
         (seconds (max claude-transcript-fade-seconds 0.01))
         (total (+ seconds (aref (car (last pieces)) 2)))
         (start (float-time))
         timer)
    (dolist (piece pieces) (claude-transcript--fade-frame piece bg fg 0))
    (setq timer
          (run-at-time
           (/ 1.0 claude-transcript--fade-fps) (/ 1.0 claude-transcript--fade-fps)
           (lambda ()
             (let ((now (- (float-time) start)))
               (if (or (>= now total) (not (overlay-buffer (aref (car pieces) 0))))
                   (progn (cancel-timer timer)
                          (dolist (piece pieces)
                            (delete-overlay (aref piece 0))
                            (mapc #'delete-overlay (aref piece 1))))
                 (dolist (piece pieces)
                   (let ((tt (min 1.0 (max 0.0 (/ (- now (aref piece 2)) seconds)))))
                     (claude-transcript--fade-frame piece bg fg (- 1 (expt (- 1 tt) 3))))))))))
    (aref (car pieces) 0)))

(defvar claude-transcript-fade-inhibit nil
  "Non-nil while nodes that enter must not fade: a reply its stream already showed.")

(defun claude-transcript-fade-entered (key start end)
  "Fade in the node KEY entered from START to END.
Run from `neomoon-view-entered-functions'.
The tail (plan, stream, outbox) never fades."
  (unless (or claude-transcript-fade-inhibit (not (claude-transcript--fade-p))
              (memq key '(plan stream)) (eq (car-safe key) 'outbox) (>= start end))
    (claude-transcript--fade-in start end)))

(defmacro claude-transcript--fading (&rest body)
  "Run BODY, then fade in the text it inserted when effects are on."
  (declare (indent 0))
  `(if (not (claude-transcript--fade-p)) (progn ,@body)
     (let ((beg nil) (end nil))
       (let ((after-change-functions
              (cons (lambda (b e _) (setq beg (min b (or beg b)) end (max e (or end e))))
                    after-change-functions)))
         ,@body)
       (when (and beg (< beg end) (<= end (point-max)))
         (claude-transcript--fade-in beg end)))))


(provide 'claude-transcript-fade)
;;; claude-transcript-fade.el ends here
