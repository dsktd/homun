;;; movement-bench.el --- per-command cost of movement in Neomoon buffers -*- lexical-binding: t -*-

;; This is free and unencumbered software released into the public domain.

;;; Commentary:

;; Batch benchmark, run by `tests/bench/movement.sh' on the byte-compiled container/emacs.
;; It opens Neomoon buffers (transcripts cut from the newest real sessions of
;; $NEOMOON_BENCH_HOME, a board, compose), runs a mix of movement commands and, for each
;; one, runs what a command and its redisplay run: `pre-command-hook', the command,
;; `post-command-hook', `window-scroll-functions', `pre-redisplay-functions', jit-lock,
;; and the mode line, header line and `neomoon-label-state' `:eval' forms.  Every hook
;; function and `:eval' form is timed and its consing counted on its own; the table at
;; the end ranks them by time.  The batch Emacs draws nothing, so redisplay is
;; simulated by calling those pieces by hand.

;;; Code:

(require 'cl-lib)
(require 'neomoon)
(require 'claude-transcript)

(defvar bench-count (string-to-number (or (getenv "BENCH_N") "400")))
(defvar bench-transcripts (string-to-number (or (getenv "BENCH_TRANSCRIPTS") "40")))
(defvar bench-tail-bytes (* 1024 1024))
(defvar bench--stats (make-hash-table :test #'equal))

(defun bench--consed ()
  "Bytes consed so far, roughly."
  (+ (* 16 cons-cells-consed) (* 8 floats-consed) (* 8 vector-cells-consed)
     string-chars-consed (* 32 strings-consed) (* 40 intervals-consed) (* 48 symbols-consed)))

(defun bench--name (x)
  (let ((s (if (symbolp x) (symbol-name x) (format "%S" x))))
    (setq s (replace-regexp-in-string "[\n ]+" " " s))
    (if (> (length s) 70) (concat (substring s 0 70) "...") s)))

(defun bench--record (key time bytes)
  (let ((cell (or (gethash key bench--stats) (puthash key (list 0 0.0 0 0.0) bench--stats))))
    (cl-incf (nth 0 cell))
    (cl-incf (nth 1 cell) time)
    (cl-incf (nth 2 cell) bytes)
    (setf (nth 3 cell) (max (nth 3 cell) time))))

(defmacro bench--timed (key &rest body)
  "Run BODY, adding its time and consing to KEY."
  (declare (indent 1))
  `(let ((t0 (float-time)) (b0 (bench--consed)))
     (prog1 (progn ,@body)
       (bench--record ,key (- (float-time) t0) (- (bench--consed) b0)))))

(defun bench--hook-functions (hook)
  "The functions HOOK runs in the current buffer, local ones expanded."
  (let ((value (and (boundp hook) (symbol-value hook))) out)
    (setq value (if (or (functionp value) (null value)) (list value) value))
    (dolist (f value)
      (if (eq f t)
          (let ((g (default-value hook)))
            (dolist (h (if (functionp g) (list g) g)) (unless (eq h t) (push h out))))
        (push f out)))
    (nreverse out)))

(defun bench--run-hook (hook &rest args)
  "Run HOOK with ARGS, each function timed under its own key."
  (dolist (f (bench--hook-functions hook))
    (when f
      (bench--timed (format "%s: %s" hook (bench--name f))
        (condition-case nil (apply f args) (error nil))))))

(defun bench--walk (x)
  "Evaluate the `:eval' forms of mode line construct X, timing each."
  (cond
   ((stringp x))
   ((and x (symbolp x) (not (eq x t)) (boundp x) (not (keywordp x)))
    (let ((v (symbol-value x))) (unless (stringp v) (bench--walk v))))
   ((and (consp x) (eq (car x) :eval))
    (bench--timed (format "mode-line :eval %s" (bench--name (cadr x)))
      (condition-case nil (eval (cadr x) t) (error nil))))
   ((and (consp x) (eq (car x) :propertize)) (bench--walk (cadr x)))
   ((and (consp x) (symbolp (car x)) (car x) (not (keywordp (car x))) (boundp (car x)))
    (bench--walk (if (symbol-value (car x)) (cadr x) (nth 2 x))))
   ((consp x) (while (consp x) (bench--walk (pop x))))))

(defun bench--redisplay (window moved)
  "What a redisplay of WINDOW runs; MOVED is non-nil when it scrolled."
  (with-current-buffer (window-buffer window)
    (when moved
      (bench--run-hook 'window-scroll-functions window (window-start window)))
    (bench--run-hook 'pre-redisplay-functions window)
    (bench--timed "jit-lock (visible text)"
      (when (bound-and-true-p jit-lock-mode)
        (jit-lock-fontify-now (window-start window) (min (point-max) (+ (window-start window) 3000)))))
    (dolist (fmt (list mode-line-format header-line-format))
      (when (and fmt (not (eq fmt 'none)))
        (bench--timed "format-mode-line of mode/header line (whole)"
          (format-mode-line fmt nil window))
        (bench--walk fmt)))
    (when (bound-and-true-p neomoon-label-state)
      (bench--timed "format-mode-line of neomoon-label-state (whole)"
        (format-mode-line neomoon-label-state nil window))
      (bench--walk neomoon-label-state))))

(defun bench--command (window command)
  "Run COMMAND as one user command in WINDOW with the hooks and the redisplay."
  (with-selected-window window
    (let ((this-command command) (start (window-start window))
          (t0 (float-time)) (b0 (bench--consed)))
      (bench--run-hook 'pre-command-hook)
      (bench--timed (format "COMMAND %s" command)
        (condition-case nil (call-interactively command) (error nil)))
      (setq last-command command)
      (bench--run-hook 'post-command-hook)
      (let ((new (progn (set-window-start window (window-start window)) (window-start window))))
        (bench--redisplay window (/= start new)))
      (bench--record "TOTAL per command" (- (float-time) t0) (- (bench--consed) b0)))))

(defun bench--errwatch ()
  "Time `command-execute' of a no-op command with and without errwatch's advice."
  (require 'claude-errwatch)
  (let ((n 20000))
    (dolist (on '(nil t))
      (if on (claude-errwatch-start) (claude-errwatch-stop))
      (let ((key (format "command-execute, errwatch %s" (if on "on" "off"))))
        (bench--timed key (dotimes (_ n) (command-execute #'ignore)))
        (setf (nth 0 (gethash key bench--stats)) n)))))

(defun bench--switch(window buffer)
  "Show BUFFER in WINDOW and run the hooks a switch runs."
  (let ((t0 (float-time)) (b0 (bench--consed)))
    (set-window-buffer window buffer)
    (select-window window)
    (bench--timed "buffer-list-update-hook (switch)"
      (run-hooks 'buffer-list-update-hook))
    (bench--run-hook 'window-buffer-change-functions window)
    (bench--run-hook 'window-selection-change-functions window)
    (bench--run-hook 'window-configuration-change-hook)
    (bench--redisplay window t)
    (bench--record "TOTAL per switch" (- (float-time) t0) (- (bench--consed) b0))))

;;;; Fixtures

(defun bench--sessions ()
  (let ((home (or (getenv "NEOMOON_BENCH_HOME") "~")))
    (seq-take
     (sort (directory-files-recursively (expand-file-name ".claude/projects" home)
                                        "\\.jsonl\\'" nil
                                        (lambda (d) (not (string-match-p "subagents" d))))
           (lambda (a b) (time-less-p (file-attribute-modification-time (file-attributes b))
                                      (file-attribute-modification-time (file-attributes a)))))
     bench-transcripts)))

(defun bench--cut (src dst)
  "Write the last `bench-tail-bytes' of SRC, from a line start, to DST."
  (let* ((size (file-attribute-size (file-attributes src)))
         (from (max 0 (- size bench-tail-bytes))))
    (with-temp-buffer
      (set-buffer-multibyte nil)
      (insert-file-contents-literally src nil from size)
      (when (> from 0) (goto-char (point-min)) (forward-line 1) (delete-region (point-min) (point)))
      (write-region nil nil dst nil 'silent))))

(defun bench--setup ()
  (let ((dir (make-temp-file "bench-proj" t)) (n 0) buffers)
    (setq claude-transcript-projects-directory dir)
    (dolist (src (bench--sessions))
      (let* ((sub (expand-file-name "-bench" dir))
             (dst (expand-file-name (format "%s.jsonl" (file-name-base src)) sub)))
        (make-directory sub t)
        (bench--cut src dst)
        (condition-case err
            (progn (push (claude-transcript-buffer dst) buffers) (cl-incf n))
          (error (message "transcript %s: %S" dst err)))))
    (message "transcripts: %d, characters in them: %d" n
             (apply #'+ (mapcar #'buffer-size buffers)))
    (list :transcripts (nreverse buffers)
          :others (delq nil
                        (list (ignore-errors (claude-compose--buffer))
                              (ignore-errors (claude-board) (get-buffer "*claude-board*")))))))

;;;; Streaming while moving

(defvar bench--stream-text "")

(defconst bench--stream-functions
  '(claude-transcript-stream--redraw claude-transcript--keeping-windows
    claude-transcript--stuck-windows claude-transcript-tail-sync claude-transcript-tail-nodes
    claude-transcript-tail--ticks claude-transcript-tail--patch-stream
    claude-transcript-tail--print-stream neomoon-view-update neomoon-view-enter neomoon-layout-tail
    neomoon-layout-point claude-transcript-view-widgets-sync claude-transcript--follow-check
    claude-transcript--note-scroll)
  "Functions timed on their own while a reply streams in.")

(defun bench--advise-stream ()
  "Time `bench--stream-functions' under STREAM keys."
  (dolist (f bench--stream-functions)
    (when (fboundp f)
      (advice-add f :around
                  (lambda (orig &rest args)
                    (bench--timed (format "STREAM %s" f) (apply orig args)))
                  `((name . ,(intern (format "bench-%s" f))))))))

(defun bench--stream-delta (window)
  "One delta of the streamed reply in WINDOW's buffer, drawn as the stream's timer does."
  (setq bench--stream-text (concat bench--stream-text "word and more words, "
                                   (if (zerop (random 8)) "\n\n" "")))
  (with-selected-window window
    (claude-transcript-stream--change bench--stream-text 'streaming)
    (setq claude-transcript-stream--drawn-at 0)
    (let ((start (window-start window)))
      (bench--timed "STREAM per delta (draw + redisplay)"
        (claude-transcript-stream-tick)
        (set-window-start window (window-start window))
        (bench--redisplay window (/= start (window-start window)))))))

;;;; Run

(defun bench--commands ()
  (let (out)
    (dotimes (i bench-count)
      (push (nth (% (* 7 i) 10)
                 '(next-line next-line next-line previous-line forward-char forward-word
                   scroll-up-command scroll-up-command scroll-down-command forward-paragraph))
            out))
    (nreverse out)))

(defun bench--print ()
  (let (rows (total (gethash "TOTAL per command" bench--stats)))
    (maphash (lambda (k v) (push (cons k v) rows)) bench--stats)
    (setq rows (sort rows (lambda (a b) (> (nth 2 a) (nth 2 b)))))
    (princ (format "%-90s %7s %9s %9s %10s\n" "function" "calls" "us/call" "max us" "bytes/call"))
    (dolist (r rows)
      (let ((n (nth 1 r)))
        (princ (format "%-90s %7d %9.1f %9.0f %10d\n" (car r) n (/ (* 1e6 (nth 2 r)) n)
                       (* 1e6 (nth 4 r)) (/ (nth 3 r) n)))))
    (when total (princ (format "\ntotal commands: %d\n" (nth 0 total))))))

(defun bench-main ()
  "Open the buffers, warm up, then measure movement in each and print the table."
  (let* ((fx (bench--setup))
         (window (selected-window))
         (buffers (append (plist-get fx :transcripts) (plist-get fx :others)))
         (stream (getenv "BENCH_STREAM"))
         (post-gc 0))
    (message "buffers under test: %d (all: %d)" (length buffers) (length (buffer-list)))
    (dolist (b buffers)                 ; warm up
      (bench--switch window b)
      (goto-char (point-max))
      (dotimes (_ 20) (bench--command window 'previous-line)))
    (clrhash bench--stats)
    (garbage-collect)
    (add-hook 'post-gc-hook (lambda () (cl-incf post-gc)))
    (when stream (bench--advise-stream))
    (dolist (b buffers)
      (bench--switch window b)
      (goto-char (max (point-min) (- (point-max) 2000)))
      (let ((i 0))
        (dolist (cmd (bench--commands))
          (bench--command window cmd)
          (when (and stream (zerop (% (cl-incf i) 5)))
            (cl-letf (((symbol-function 'claude-transcript--main-buffer-p)
                       (lambda () (eq (current-buffer) b))))
              (bench--stream-delta window))))
        (when stream (claude-transcript-stream--change "" 'idle)
              (setq bench--stream-text ""))
        ;; Collect between buffers, as the idle collection does for a user: a
        ;; collection (100 ms and more) landing inside a command would be the
        ;; max of the run, wherever the allocation count happened to put it.
        (let ((before post-gc))
          (garbage-collect)
          (setq post-gc before))))
    (bench--errwatch)
    (bench--print)
    (princ (format "gcs during the measured pass: %d\n" post-gc))))

(provide 'movement-bench)
;;; movement-bench.el ends here
