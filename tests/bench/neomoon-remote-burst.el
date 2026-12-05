;;; neomoon-remote-burst.el --- worst single slice of the stream filter on a burst -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -L container/emacs/widgetry -l tests/bench/neomoon-remote-burst.el
;; Feeds 2000 transcript records in one chunk and prints the longest single stretch
;; (the filter call, then each drain slice) that blocked Emacs.

;; Profile (batch Emacs, 2000 records; per-event timing with an :around advice on
;; `claude-remote--event', `gcs-done' read around each call):
;;   filter call (parse + enqueue of 2000 events)           about 14 ms
;;   drain: 1999 events at 0.005-0.12 ms each (json, handle) about 12 ms in all
;;   drain: ONE event (id 1-1514) at 23 ms; `gcs-done' rose by 1 during it
;; So the 33 ms slice is a garbage collection landing inside one event (the
;; default 800 KB threshold is crossed by the parsed records), not a slow
;; function: no parse, dispatch, json or enqueue step costs more than 0.15 ms.
;; Making `claude-remote--seen-p' O(1) could not help.  Open levers: allocate
;; less per event, or raise `gc-cons-threshold' while draining.

(require 'claude-remote)

(defvar bench-worst 0.0)
(defun bench-note (start) (setq bench-worst (max bench-worst (* 1000 (- (float-time) start)))))

(let* ((claude-remote--seen nil) (claude-remote--cursor nil)
       (claude-remote-state-file nil)
       (claude-bus-dir (make-temp-file "bus" t))
       (n 2000)
       (text (mapconcat
              (lambda (i)
                (format "id: 1-%d\nevent: record\ndata: %s\n\n" i
                        (json-serialize (list :kind "transcript" :source "s1"
                                              :data (list :id (format "r%d" i) :type "assistant"
                                                          :text (make-string 200 ?x))))))
              (number-sequence 1 n) ""))
       (proc (make-pipe-process :name "bench" :noquery t))
       (start (float-time)))
  (process-put proc 'body t)
  (cl-letf (((symbol-function 'claude-remote-home-soon) #'ignore))
    (claude-remote--filter proc text)
    (bench-note start)
    ;; the slices a timer would run, when the filter only queued
    (while (and (fboundp 'neomoon-remote-drain) (bound-and-true-p neomoon-remote--backlog))
      (let ((s (float-time))) (neomoon-remote-drain) (bench-note s)))
    (neomoon-sched-cancel 'remote-transcript))
  (delete-process proc)
  (princ (format "records %d, worst single slice %.1f ms, cursor %s\n" n bench-worst claude-remote--cursor)))
