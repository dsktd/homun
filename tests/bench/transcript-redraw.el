;;; transcript-redraw.el --- time and profile the transcript redraw a live reload triggers -*- lexical-binding: t; -*-
;; HOME=$(mktemp -d) emacs --batch -L container/emacs -L container/emacs/widgetry \
;;   -l tests/bench/transcript-redraw.el --eval '(transcript-bench "/path/to/copy-of-session.jsonl" t)'
;; Opens the session in a transcript buffer, then times three forced refreshes
;; (`claude-transcript-refresh', what `claude-reload--redraw-kind-now' calls).  With PROFILE
;; non-nil it also runs one under elp (the cpu profiler takes no samples in a batch Emacs) and
;; prints the 30 functions with the most total time.  A batch Emacs has no window and no
;; layout, so this times the Lisp side only: reading, the model and building the nodes.
;; Reference (4 MB..32 MB real session, 200 turns): about 150 ms, a third of it reading the
;; tail, half of it `claude-transcript-model-ingest'.

(require 'claude-transcript)
(require 'elp)

(defun transcript-bench (file &optional profile)
  "Print the open and refresh times for the session FILE, and a profile if PROFILE."
  (let* ((claude-transcript-projects-directory (file-name-directory file))
         (t0 (float-time))
         (buffer (claude-transcript-buffer file)))
    (message "open (first screen): %.0f ms" (* 1000 (- (float-time) t0)))
    (with-current-buffer buffer
      (dotimes (_ 3)
        (let ((start (float-time)))
          (claude-transcript-refresh nil t)
          (message "refresh: %.0f ms (%d chars, %s turns)"
                   (* 1000 (- (float-time) start)) (buffer-size) claude-transcript--turns)))
      (when profile
        (elp-instrument-package "claude-transcript")
        (elp-instrument-package "neomoon-view")
        (claude-transcript-refresh nil t)
        (setq elp-sort-by-function #'elp-sort-by-total-time)
        (elp-results)
        (with-current-buffer "*ELP Profiling Results*"
          (goto-char (point-min))
          (message "%s" (buffer-substring (point-min) (progn (forward-line 34) (point)))))))))
