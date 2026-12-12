;;; claude-board-data-test.el --- ERT: the board's data path reads each file once, then its tail -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -L container/emacs/widgetry -l tests/el/claude-board-data-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'cl-lib)
(require 'claude-board)
(require 'claude-agent-info)

(defun claude-board-data-test--line (path)
  (format "{\"gitBranch\":\"b\",\"timestamp\":\"2026-11-30T10:00:00Z\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"tool_use\",\"id\":\"t\",\"name\":\"Edit\",\"input\":{\"file_path\":\"%s\"}}]}}\n" path))

(defmacro claude-board-data-test--with-agents (n files &rest body)
  "Run BODY with N subagents (transcript and task record) in FILES, a temp tree."
  (declare (indent 2))
  `(let* ((root (make-temp-file "board-data" t))
          (sub (expand-file-name "-p/sess/subagents" root))
          (claude-agent-projects root)
          (claude-agent--first-times (make-hash-table :test #'equal))
          (claude-agent--first-misses (make-hash-table :test #'equal))
          (claude-agent-info--incr (make-hash-table :test #'equal))
          (claude-board--data nil) (claude-board--data-live nil)
          (claude-tasks-records-dir (expand-file-name "records" root))
          (,files nil))
     (unwind-protect
         (progn
           (make-directory sub t)
           (make-directory claude-tasks-records-dir t)
           (dotimes (i ,n)
             (let ((f (format "%s/agent-%08x.jsonl" sub (+ 1 i))))
               (with-temp-file f (insert (claude-board-data-test--line "/tmp/x")))
               (with-temp-file (expand-file-name (format "agent-%08x.json" (+ 1 i)) claude-tasks-records-dir)
                 (insert (format "{\"id\":\"agent-%08x\",\"kind\":\"agent\",\"title\":\"d\",\"state\":\"running\",\"resume\":{\"transcript\":\"%s\"}}"
                                 (+ 1 i) f)))
               (push f ,files)))
           (cl-letf (((symbol-function 'claude-board--shells) #'ignore)
                     ((symbol-function 'claude-tasks--headless) #'ignore)
                     ((symbol-function 'claude-tasks--jobs) #'ignore)
                     ((symbol-function 'claude-tasks--watches) #'ignore)
                     ((symbol-function 'claude-tasks--workers) #'ignore)
                     ((symbol-function 'claude-workflow-runs) #'ignore)
                     ((symbol-function 'claude-board--shown-p) (lambda (_) t)))
             ,@body))
       (delete-directory root t))))

(defmacro claude-board-data-test--reads (&rest body)
  "Run BODY and return how many times it called `insert-file-contents'."
  (declare (indent 0))
  `(let ((reads 0) (orig (symbol-function 'insert-file-contents)))
     (cl-letf (((symbol-function 'insert-file-contents)
                (lambda (&rest args) (cl-incf reads) (apply orig args))))
       ,@body)
     reads))

(ert-deftest claude-board-data-unchanged-files-are-not-read-again ()
  "A second draw with the files as they were does no insert-file-contents."
  (claude-board-data-test--with-agents 5 files
    (let ((claude-agent-info-where-ttl 0))
      (claude-board--tasks)
      (should (= 0 (claude-board-data-test--reads
                     (claude-board--tasks)
                     (claude-board--tasks)))))))

(ert-deftest claude-board-data-appended-file-reads-only-the-tail ()
  "A grown transcript is read from the old end, not from the start."
  (claude-board-data-test--with-agents 1 files
    (let* ((claude-agent-info-where-ttl 0) (file (car files)) (starts nil)
           (orig (symbol-function 'insert-file-contents)))
      (with-temp-file file
        (dotimes (_ 200) (insert (claude-board-data-test--line "/tmp/x"))))
      (claude-agent-info-where file)
      (let ((size (file-attribute-size (file-attributes file))))
        (write-region (claude-board-data-test--line (concat (neomoon-root-dir) "ws/homun/a.el"))
                      nil file t 'silent)
        (cl-letf (((symbol-function 'insert-file-contents)
                   (lambda (f &optional v start &rest r)
                     (when (equal f file) (push start starts))
                     (apply orig f v start r))))
          (should (equal "ws/homun" (claude-agent-info-where file))))
        (should (equal (list size) starts))))))

(ert-deftest claude-board-data-draw-reads-no-file-while-the-log-is-followed ()
  "With the event log followed, the draw's rows come from the cache; a read refreshes it."
  (claude-board-data-test--with-agents 3 files
    (let ((claude-agent-info-where-ttl 0))
      (cl-letf (((symbol-function 'buffer-list)
                 (lambda () (list (with-current-buffer (get-buffer-create " board-data-test")
                                    (setq major-mode 'claude-board-mode) (current-buffer))))))
        (setq claude-board--data-live t)
        (claude-board--data-tick)
        (should (= 3 (length (claude-board--tasks))))
        (write-region (claude-board-data-test--line (concat (neomoon-root-dir) "w/r/a")) nil (car files) t 'silent)
        (should (= 0 (claude-board-data-test--reads (claude-board--tasks))))
        (claude-board--data-tick)
        (should (member "w/r" (mapcar (lambda (tk) (plist-get tk :where)) (claude-board--tasks))))
        (setq claude-board--data-live nil)))))

(ert-deftest claude-board-data-events-coalesce-into-one-read ()
  "Many events schedule one read."
  (let ((runs 0) (timers 0))
    (cl-letf (((symbol-function 'neomoon-sched-after-idle)
               (lambda (&rest _) (cl-incf timers)))
              ((symbol-function 'claude-board--shown) (lambda () t))
              ((symbol-function 'claude-board--data-tick)
               (lambda () (cl-incf runs) nil)))
      (dotimes (_ 5) (claude-board--event '(:kind "agent.start")))
      (should (= 5 timers))
      (claude-board--data-run)
      (should (= 1 runs)))))

(ert-deftest claude-board-data-hidden-board-reads-on-next-draw ()
  "Events with no board on screen read nothing; the next draw reads once."
  (let ((claude-board--data-stale nil)
        (claude-board--data-live t) (claude-board--data '((:id "a"))) (runs 0))
    (cl-letf (((symbol-function 'claude-board--shown) (lambda () nil))
              ((symbol-function 'claude-board--shown-p) (lambda (_) t))
              ((symbol-function 'claude-board--data-tick)
               (lambda () (cl-incf runs) (setq claude-board--data-stale nil) nil)))
      (claude-board--data-run)
      (should (= 0 runs))
      (should claude-board--data-stale)
      (claude-board--tasks)
      (claude-board--tasks)
      (should (= 1 runs)))))

(ert-deftest claude-board-data-start-follows-the-log-or-falls-back ()
  "Without events in homund the rows are read per draw; with, the log is followed."
  (let ((claude-board--data-live nil))
    (cl-letf (((symbol-function 'neomoon-events-subscribe) (lambda (&rest _) nil)))
      (claude-board--data-start)
      (should-not claude-board--data-live))
    (cl-letf (((symbol-function 'neomoon-events-subscribe) (lambda (&rest _) t)))
      (claude-board--data-start)
      (should claude-board--data-live))))

(ert-deftest claude-board-has-no-data-timer ()
  "The board keeps no repeating timer for its data."
  (should-not (boundp 'claude-board--data-timer))
  (should-not (boundp 'claude-board-data-interval)))

(provide 'claude-board-data-test)
