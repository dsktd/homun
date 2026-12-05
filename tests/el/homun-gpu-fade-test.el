;;; homun-gpu-fade-test.el --- ERT for the GPU fade lab -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)
(load (expand-file-name "container/experiments/gpu-fade/homun-gpu-fade.el"
                        (locate-dominating-file (or load-file-name default-directory) "container"))
      nil t)

(defvar claude-transcript-stream--state)
(declare-function claude-transcript--fade-in "claude-transcript-fade")
(declare-function claude-transcript--fade-p "claude-transcript-fade")
(declare-function homun-gpu-fade-mode "homun-gpu-fade")
(declare-function homun-gpu-fade-chunk "homun-gpu-fade")
(declare-function homun-gpu-fade--rects "homun-gpu-fade")
(declare-function homun-gpu-fade--refresh "homun-gpu-fade")
(declare-function homun-gpu-fade--settle "homun-gpu-fade")
(declare-function homun-gpu-fade--drop "homun-gpu-fade")
(declare-function homun-gpu-fade--source "homun-gpu-fade")
(defvar homun-gpu-fade--clock)
(defvar homun-gpu-fade--chunks)
(defvar homun-gpu-fade--epoch)
(defvar homun-gpu-fade--sent)
(defvar homun-gpu-fade--last-chunk)
(defvar homun-gpu-fade--seen)
(defvar homun-gpu-fade--timer)
(defvar homun-gpu-fade--pushes)
(defvar homun-gpu-fade-mode)
(defvar homun-gpu-fade-ink)
(defvar homun-gpu-fade-test--now 100.0)
(defvar homun-gpu-fade-test--calls nil "Stub log: (shader SOURCE-OR-NIL) and (uniform NAME VALUE).")
(defvar homun-gpu-fade-test--scroll 0 "Pixels the stubbed window is scrolled by.")

(defmacro homun-gpu-fade-test--with (&rest body)
  "Run BODY in a 3-line buffer with a stubbed renderer, window and stream."
  `(let ((homun-gpu-fade-test--now 100.0) (homun-gpu-fade-test--calls nil)
         (homun-gpu-fade-test--scroll 0)
         (homun-gpu-fade--clock (lambda () homun-gpu-fade-test--now))
         (homun-gpu-fade--chunks nil) (homun-gpu-fade--epoch nil) (homun-gpu-fade--sent nil)
         (homun-gpu-fade--last-chunk nil) (homun-gpu-fade--seen 0) (homun-gpu-fade--timer nil)
         (homun-gpu-fade--pushes 0) (homun-gpu-fade-mode t) (homun-gpu-fade-ink nil)
         (claude-transcript-stream--state 'streaming))
     (with-temp-buffer
       (insert "aaaa\nbbbbbb\ncc\n")
       (cl-letf (((symbol-function 'neomacs-frame-shader)
                  (lambda (src &rest _) (push (list 'shader src) homun-gpu-fade-test--calls)))
                 ((symbol-function 'neomacs-frame-shader-set-uniform)
                  (lambda (n v) (push (list 'uniform n v) homun-gpu-fade-test--calls)))
                 ((symbol-function 'display-graphic-p) (lambda (&rest _) t))
                 ((symbol-function 'frame-char-height) (lambda (&rest _) 20))
                 ((symbol-function 'neomoon-view-region) (lambda (_) (cons 1 (point-max))))
                 ((symbol-function 'get-buffer-window) (lambda (&rest _) 'win))
                 ((symbol-function 'window-body-pixel-edges) (lambda (_) '(10 5 400 300)))
                 ((symbol-function 'vertical-motion)
                  (lambda (_n _w) (goto-char (min (point-max) (1+ (line-end-position))))))
                 ((symbol-function 'posn-at-point)
                  (lambda (pos &rest _)
                    (let ((line (line-number-at-pos pos)))
                      (list 'win pos (cons (* 8 (- pos (save-excursion (goto-char pos) (line-beginning-position)) -1)
                                              ) (- (* 20 (1- line)) homun-gpu-fade-test--scroll))))))
                 ((symbol-function 'posn-x-y) (lambda (p) (nth 2 p))))
         ,@body))))

(defun homun-gpu-fade-test--uniform (name)
  (cl-some (lambda (c) (and (eq (car c) 'uniform) (eq (nth 1 c) name) (nth 2 c)))
           homun-gpu-fade-test--calls))

(ert-deftest homun-gpu-fade-rects-per-visual-line ()
  (homun-gpu-fade-test--with
   (let ((rects (homun-gpu-fade--rects 1 (point-max))))
     (should (= 3 (length rects)))
     ;; frame-relative: window edges (10, 5) added
     (should (= 5 (nth 1 (car rects))))
     (should (= 25 (nth 1 (cadr rects))))
     (should (cl-every (lambda (r) (> (nth 2 r) 0)) rects)))))

(ert-deftest homun-gpu-fade-chunk-installs-and-pushes ()
  (homun-gpu-fade-test--with
   (homun-gpu-fade-chunk 0 5)
   (should homun-gpu-fade--epoch)
   (should (assq 'shader (reverse homun-gpu-fade-test--calls)))
   (let ((r0 (homun-gpu-fade-test--uniform 'r0)))
     (should (> (aref r0 2) 0.0))
     (should (= 0.0 (aref r0 3))))
   (should (= 20.0 (aref (homun-gpu-fade-test--uniform 'g) 0)))
   (should (>= (aref (homun-gpu-fade-test--uniform 'g) 1) 0.0))))

(ert-deftest homun-gpu-fade-recomputed-on-scroll ()
  (homun-gpu-fade-test--with
   (homun-gpu-fade-chunk 5 11)
   (let ((y (aref (homun-gpu-fade-test--uniform 'r0) 1)))
     (setq homun-gpu-fade-test--scroll 20)
     (homun-gpu-fade--refresh)
     (should (= (- y 20) (aref (homun-gpu-fade-test--uniform 'r0) 1))))))

(ert-deftest homun-gpu-fade-limit-is-seven ()
  (homun-gpu-fade-test--with
   (dotimes (_ 10) (homun-gpu-fade-chunk 0 5))
   (should (= 7 (length homun-gpu-fade--chunks)))))

(ert-deftest homun-gpu-fade-dropped-and-off-at-rest ()
  (homun-gpu-fade-test--with
   (homun-gpu-fade-chunk 0 5)
   (setq homun-gpu-fade-test--now 100.1)
   (homun-gpu-fade--settle)
   (should homun-gpu-fade--epoch)           ; chunk young, caret lit
   (setq homun-gpu-fade-test--now 103.0 claude-transcript-stream--state 'done)
   (homun-gpu-fade--settle)
   (should-not homun-gpu-fade--chunks)
   (should-not homun-gpu-fade--epoch)
   (should (equal '(shader nil) (car homun-gpu-fade-test--calls)))))

(ert-deftest homun-gpu-fade-ink-keeps-chunk-longer ()
  (homun-gpu-fade-test--with
   (let ((homun-gpu-fade-ink t))
     (homun-gpu-fade-chunk 0 5)
     (setq homun-gpu-fade-test--now 100.8 claude-transcript-stream--state 'done)
     (homun-gpu-fade--drop)
     (should homun-gpu-fade--chunks)
     (should (string-match-p "const INK: f32 = 1\\.0" (homun-gpu-fade--source)))
     (setq homun-gpu-fade-test--now 102.0)
     (homun-gpu-fade--drop)
     (should-not homun-gpu-fade--chunks))
   (should (string-match-p "const INK: f32 = 0\\.0" (homun-gpu-fade--source)))))

(ert-deftest homun-gpu-fade-mode-disables-overlay-fade ()
  (defalias 'claude-transcript--fade-p (lambda () t))
  (unwind-protect
      (progn
        (should (claude-transcript--fade-p))
        (let ((homun-gpu-fade-mode nil)) (homun-gpu-fade-mode 1))
        (should-not (claude-transcript--fade-p))
        (homun-gpu-fade-mode -1)
        (should (claude-transcript--fade-p)))
    (when homun-gpu-fade-mode (homun-gpu-fade-mode -1))
    (fmakunbound 'claude-transcript--fade-p)))

(ert-deftest homun-gpu-fade-uniform-pushes-per-second ()
  "A 3 s stream of a chunk every 100 ms: the Elisp work of the GPU fade, for the report."
  (homun-gpu-fade-test--with
   (dotimes (i 30)
     (setq homun-gpu-fade-test--now (+ 100.0 (* i 0.1)))
     (homun-gpu-fade-chunk 0 (+ 5 (% i 3))))
   (message "gpu-fade: %d uniform pushes in 3 s of stream (%.1f/s); idle fade ticks: 0"
            homun-gpu-fade--pushes (/ homun-gpu-fade--pushes 3.0))
   (should (<= homun-gpu-fade--pushes 30))))

(ert-deftest homun-gpu-fade-overlay-redraws-per-second ()
  "The overlay fade of one chunk, timers running: Elisp frames it draws."
  (require 'claude-transcript-fade)
  (defvar claude-transcript-fade-style)
  (let ((frames 0) (start (float-time)))
    (cl-letf (((symbol-function 'claude-transcript-blocks--color)
               (lambda (_f attr _d) (if (eq attr :background) "#000000" "#ffffff"))))
      (advice-add 'claude-transcript--fade-frame :before (lambda (&rest _) (cl-incf frames)) '((name . count)))
      (unwind-protect
          (with-temp-buffer
            (insert "one line of streamed text\n")
            (let ((claude-transcript-fade-style 'fade))
              (claude-transcript--fade-in 1 (point-max))
              (while (< (- (float-time) start) 0.6) (sleep-for 0.01) (accept-process-output nil 0.01))))
        (advice-remove 'claude-transcript--fade-frame '((name . count)))))
    (message "overlay fade: %d frames for one 0.25 s chunk (%.0f/s while it runs); a 100 ms stream keeps ~3 running"
             frames (/ frames 0.25))
    (should (> frames 5))))

(provide 'homun-gpu-fade-test)
;;; homun-gpu-fade-test.el ends here
