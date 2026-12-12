;;; transcript-scroll.el --- redisplay while holding scroll through a 500-message transcript -*- lexical-binding: t -*-

;; Run by tests/bench/transcript-scroll.sh in a terminal Emacs: a batch Emacs lays out nothing,
;; so only a real frame measures redisplay.  A step is a three line scroll up, the commands'
;; post-command hooks and one forced redisplay.

(require 'json)
(require 'claude-transcript)

(defun transcript-scroll--write (file turns)
  "Write FILE: TURNS turns of four messages: a prompt, a reply, a tool call and its result."
  (with-temp-file file
    (dotimes (i turns)
      (let ((time (format "2026-11-18T03:%02d:%02d.000Z" (% (/ i 60) 60) (% i 60)))
            (tool (format "toolu_%d" i)))
        (dolist (entry
                 `(((type . "user") (uuid . ,(format "u%d" i)) (timestamp . ,time)
                    (message (role . "user") (content . ,(format "Prompt %d: explain the `code` of step %d" i i))))
                   ((type . "assistant") (uuid . ,(format "a%d" i)) (timestamp . ,time)
                    (message (id . ,(format "m%d" i))
                             (content . [((type . "text")
                                          (text . ,(concat "Some *text* that is long enough to wrap over a second line of the window, "
                                                           "with a few more words after it.\n\n- one\n- two\n\n```sh\necho hi\n```")))
                                         ((type . "tool_use") (id . ,tool) (name . "Bash")
                                          (input (command . "ls /tmp") (description . "List")))])))
                   ((type . "user") (uuid . ,(format "r%d" i)) (timestamp . ,time)
                    (message (role . "user")
                             (content . [((type . "tool_result") (tool_use_id . ,tool)
                                          (content . "alpha\nbeta"))])))
                   ((type . "assistant") (uuid . ,(format "b%d" i)) (timestamp . ,time)
                    (message (id . ,(format "n%d" i))
                             (content . [((type . "text") (text . "Done."))])))))
          (insert (json-encode entry) "\n"))))))

(defun transcript-scroll--stats (label times)
  "Print the median, 95th percentile and maximum of TIMES (seconds) under LABEL."
  (let* ((s (sort (copy-sequence times) #'<)) (n (length s)))
    (message "%-30s median %6.2f ms   p95 %6.2f ms   max %6.2f ms   (%d steps)" label
             (* 1000 (nth (/ n 2) s)) (* 1000 (nth (min (1- n) (floor (* n 0.95))) s))
             (* 1000 (car (last s))) n)))

(defun transcript-scroll-bench (out &optional turns)
  "Hold scroll up through TURNS turns (default 125 = 500 messages); write the log to OUT."
  (let* ((dir (make-temp-file "bench-scroll" t))
         (file (expand-file-name "s.jsonl" dir))
         (claude-transcript-projects-directory dir)
         (claude-transcript-channel-log "/nonexistent")
         (turns (or turns 125)) steps redisplays promotes gc-steps
         (buffer (generate-new-buffer " *scroll bench*")))
    (transcript-scroll--write file turns)
    (set-window-buffer (selected-window) buffer)
    (with-current-buffer buffer
      (claude-transcript-mode)
      (setq claude-transcript--file file)
      (let ((t0 (float-time)))
        (claude-transcript--render (* 2 turns) t)
        (message "render, first screen: %.0f ms" (* 1000 (- (float-time) t0))))
      (let ((t0 (float-time)))
        (while (and (fboundp 'claude-transcript-view--fill-pending-p) (claude-transcript-view--fill-pending-p))
          (claude-transcript-view--fill (current-buffer) t))
        (when (fboundp 'claude-transcript-viewport-settle) (claude-transcript-viewport-settle))
        (message "idle fill / settle: %.0f ms" (* 1000 (- (float-time) t0))))
      (goto-char (point-max))
      (let ((t0 (float-time)))
        (redisplay t)
        (message "first redisplay: %.1f ms" (* 1000 (- (float-time) t0))))
      (when (getenv "BENCH_PROFILE")
        (require 'elp)
        (dolist (p '("claude-transcript" "neomoon-view")) (elp-instrument-package p)))
      ;; The daemon collects once the user pauses (claude-gc.el); BENCH_STOCK_GC measures Emacs's
      ;; own 800 kB threshold instead, where a pause lands in about one step in thirty.
      (unless (getenv "BENCH_STOCK_GC")
        (require 'claude-gc)
        (garbage-collect)
        (setq gc-cons-threshold claude-gc-idle-threshold gc-cons-percentage claude-gc-percentage))
      (let* ((nodes 0)
             (count (lambda (f entries &rest a) (setq nodes (+ nodes (length entries))) (apply f entries a)))
             (advice (lambda (f &rest a)
                       (let ((t0 (float-time)))
                         (setq nodes 0)
                         (prog1 (apply f a)
                           (push (list (length steps) (- (float-time) t0) nodes) promotes))))))
        (advice-add 'neomoon-view-update-many :around count)
        (advice-add 'claude-transcript-viewport--promote :around advice)
        (while (> (window-start) (point-min))
          (let ((t0 (float-time)) (gcs-before gcs-done))
            (scroll-down 3)
            (goto-char (window-start))
            (run-hooks 'post-command-hook)
            (let ((t1 (float-time)))
              (redisplay t)
              (push (- (float-time) t1) redisplays))
            (push (- (float-time) t0) steps)
            (push (if (= gcs-done gcs-before) 0 1) gc-steps)))
        (advice-remove 'neomoon-view-update-many count)
        (advice-remove 'claude-transcript-viewport--promote advice))
      (when (getenv "BENCH_PROFILE")
        (setq elp-sort-by-function #'elp-sort-by-total-time)
        (elp-results)
        (with-current-buffer "*ELP Profiling Results*"
          (goto-char (point-min))
          (message "%s" (buffer-substring (point-min) (progn (forward-line 30) (point))))))
      (let ((worst (car (sort (cl-loop for s in (reverse steps) for i from 0 collect (cons i s))
                              (lambda (a b) (> (cdr a) (cdr b)))))))
        (message "worst step #%d: %.1f ms, its promote: %s; %d promotes, total %.1f ms, longest %.1f ms"
                 (car worst) (* 1000 (cdr worst))
                 (let ((p (assq (car worst) promotes))) (if p (format "%.1f ms, %d nodes" (* 1000 (nth 1 p)) (nth 2 p)) "none"))
                 (length promotes) (* 1000 (apply #'+ (mapcar (lambda (p) (nth 1 p)) promotes)))
                 (* 1000 (apply #'max 0 (mapcar (lambda (p) (nth 1 p)) promotes)))))
      (message "steps with a garbage collection: %d; the slow ones (over 16 ms): %d, %d of them with one"
               (apply #'+ gc-steps) (cl-count-if (lambda (s) (> s 0.016)) steps)
               (cl-loop for s in steps for g in gc-steps count (and (> s 0.016) (= g 1))))
      (message "promotes by node count: %S"
               (let (h) (dolist (p promotes) (cl-incf (alist-get (nth 2 p) h 0))) (sort h #'car-less-than-car)))
      (transcript-scroll--stats "scroll step, whole" steps)
      (transcript-scroll--stats "scroll step, redisplay only" redisplays)
      (message "buffer at the end: %d chars, %d lines" (buffer-size) (count-lines (point-min) (point-max))))
    (with-temp-file out (insert (with-current-buffer "*Messages*" (buffer-string))))
    (delete-directory dir t)))
