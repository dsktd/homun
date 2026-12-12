;;; transcript-open-bench.el --- time to open a transcript and load older turns -*- lexical-binding: t -*-

;; This is free and unencumbered software released into the public domain.

;;; Commentary:

;; Batch benchmark run by `tests/bench/transcript-open.sh'.  It cuts the last bytes of a
;; big real session of $NEOMOON_BENCH_HOME, opens it with 20, 200 and 1000 turns, loads
;; an older chunk, and times each draw by node kind.  "first screen" is what blocks;
;; "complete" adds the idle slices of a lazy draw.

;;; Code:

(require 'cl-lib)
(require 'neomoon)
(require 'claude-transcript)

(defvar bench-open-bytes (* 24 1024 1024))

(defun bench-open--session ()
  (let* ((home (or (getenv "NEOMOON_BENCH_HOME") "~"))
         (files (directory-files-recursively
                 (expand-file-name ".claude/projects" home) "\\.jsonl\\'" nil
                 (lambda (d) (not (string-match-p "subagents" d)))))
         (big (seq-filter (lambda (f) (> (file-attribute-size (file-attributes f)) (* 8 1024 1024)))
                          files)))
    (or (getenv "BENCH_SESSION") (car (sort big #'string<)))))

(defun bench-open--cut (src)
  (let* ((dir (make-temp-file "bench-proj" t))
         (sub (expand-file-name "-bench" dir))
         (dst (expand-file-name "s.jsonl" sub))
         (size (file-attribute-size (file-attributes src)))
         (from (max 0 (- size bench-open-bytes))))
    (make-directory sub t)
    (setq claude-transcript-projects-directory dir)
    (with-temp-buffer
      (set-buffer-multibyte nil)
      (insert-file-contents-literally src nil from size)
      (when (> from 0) (goto-char (point-min)) (forward-line 1) (delete-region (point-min) (point)))
      (write-region nil nil dst nil 'silent))
    dst))

(defvar bench-open--kinds (make-hash-table :test #'equal))

(defun bench-open--advise ()
  (advice-add 'claude-transcript-view--print :around
              (lambda (orig data)
                (let* ((node (plist-get data :node))
                       (kind (if node (claude-transcript-node-kind node) 'head))
                       (t0 (float-time)) (r (funcall orig data))
                       (cell (or (gethash kind bench-open--kinds)
                                 (puthash kind (list 0 0.0) bench-open--kinds))))
                  (cl-incf (nth 0 cell)) (cl-incf (nth 1 cell) (- (float-time) t0))
                  r))
              '((name . bench-open-kinds))))

(defun bench-open--advise-phases ()
  "Time the phases of a render on their own, by function."
  (dolist (f '(claude-transcript--tail-read claude-transcript-model-ingest claude-transcript-view--list
               claude-transcript-view--prepare neomoon-view-draw neomoon-view-enter))
    (advice-add f :around
                (lambda (orig &rest args)
                  (let* ((t0 (float-time)) (r (apply orig args))
                         (cell (or (gethash f bench-open--kinds)
                                   (puthash f (list 0 0.0) bench-open--kinds))))
                    (cl-incf (nth 0 cell)) (cl-incf (nth 1 cell) (- (float-time) t0))
                    r))
                `((name . ,(intern (format "bench-open-%s" f)))))))

(defun bench-open--drain ()
  "Run the idle work a lazy draw leaves, as its timers would; seconds taken."
  (let ((t0 (float-time)))
    (when (fboundp 'claude-transcript-viewport-settle) (claude-transcript-viewport-settle))
    (- (float-time) t0)))

(defun bench-open--time (label thunk)
  (garbage-collect)
  (let* ((b0 (+ (* 16 cons-cells-consed) string-chars-consed)) (t0 (float-time))
         (_ (funcall thunk)) (first (- (float-time) t0))
         (rest (bench-open--drain))
         (b1 (+ (* 16 cons-cells-consed) string-chars-consed)))
    (princ (format "%-38s first screen %7.1f ms   complete %7.1f ms   consed %6.1f MB   chars %d\n"
                   label (* 1e3 first) (* 1e3 (+ first rest)) (/ (- b1 b0) 1048576.0)
                   (buffer-size)))))

(defun bench-open-main ()
  (let* ((src (bench-open--session)) (file (bench-open--cut src)))
    (princ (format "session cut: %d bytes\n" (file-attribute-size (file-attributes file))))
    (bench-open--advise)
    (bench-open--advise-phases)
    (dolist (turns '(20 200 1000))
      (let ((claude-transcript-first-turns 0) (claude-transcript-tail-turns turns))
        (with-temp-buffer
          (claude-transcript-mode)
          (setq claude-transcript--file file)
          (bench-open--time (format "open %d turns" turns)
                            (lambda () (claude-transcript--render turns t))))))
    (let ((claude-transcript-first-turns 0) (claude-transcript-tail-turns 200))
      (with-temp-buffer
        (claude-transcript-mode)
        (setq claude-transcript--file file)
        (claude-transcript--render 200 t)
        (bench-open--drain)
        (bench-open--time "load 200 older turns (200 -> 400)"
                          (lambda () (claude-transcript--render 400 t)))))
    (princ "\nper node kind (all draws above): kind, draws, ms/draw\n")
    (maphash (lambda (k v) (princ (format "  %-40s %6d calls %8.2f ms/call %8.1f ms total\n" k (nth 0 v)
                                            (/ (* 1e3 (nth 1 v)) (nth 0 v)) (* 1e3 (nth 1 v)))))
             bench-open--kinds)))

(provide 'transcript-open-bench)
;;; transcript-open-bench.el ends here
