;;; neomoon-stage-rows-test.el --- ERT for the stage rows: open, hover, drag -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -L container/emacs/widgetry -l tests/el/neomoon-stage-rows-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'neomoon-stage-rows)
(require 'claude-tracker)

(defconst neomoon-stage-rows-test--todos
  "* Work\n** TODO Alpha job\n** TODO Beta job #7\n** TODO Gamma job\n:PROPERTIES:\n:AGENT: [[homun-agent:a1]]\n:END:\n")

(defconst neomoon-stage-rows-test--tracker
  "#+TODO: TODO NEXT DOING WAIT | DONE DROP\n* repo\n** TODO Beta job :x:\n   :PROPERTIES:\n   :ID:       7\n   :END:\n")

(defmacro neomoon-stage-rows-test--with (&rest body)
  `(let* ((dir (file-name-as-directory (make-temp-file "rows" t)))
          (neomoon-stage-dir dir)
          (neomoon-stage-scenes (make-hash-table :test #'equal))
          (claude-todos-dir dir)
          (tracker (expand-file-name "tracker.org" dir))
          (transcript (expand-file-name "run.jsonl" dir))
          (claude-links-file (expand-file-name "links.jsonl" dir))
          (claude-links--rows nil)
          (process-environment (cons (concat "TRACKER_FILE=" tracker) process-environment)))
     (with-temp-file (claude-todos-file) (insert neomoon-stage-rows-test--todos))
     (with-temp-file tracker (insert neomoon-stage-rows-test--tracker))
     (with-temp-file transcript
       (insert "{\"type\":\"system\"}\n{\"type\":\"assistant\",\"message\":{\"model\":\"claude-test-9\",\"content\":[{\"type\":\"text\",\"text\":\"Nearly done\"}]}}\n"))
     (with-temp-file claude-links-file
       (insert (format "{\"agent\":\"a1\",\"kind\":\"todo\",\"desc\":\"Gamma job\",\"status\":\"running\",\"transcript\":%S}\n" transcript)))
     (cl-letf (((symbol-function 'neomoon-stage-work-running) #'ignore))
     (unwind-protect
         (progn (neomoon-stage-work-sync)
                (set-window-buffer (selected-window) (neomoon-stage-buffer-name neomoon-stage-work-id))
                ,@body)
       (dolist (b (buffer-list))
         (when (string-match-p "\\`\\*stage " (buffer-name b)) (kill-buffer b)))
       (delete-directory dir t)))))

(defun neomoon-stage-rows-test--labels ()
  (mapcar (lambda (r) (plist-get r :label)) (neomoon-stage-rows-list)))

(defun neomoon-stage-rows-test--pos (label)
  "A buffer position on the row LABEL (or the Done target for `done')."
  (with-current-buffer (neomoon-stage-buffer-name neomoon-stage-work-id)
    (save-excursion
      (goto-char (point-min))
      (search-forward "Items")
      (search-forward (if (eq label 'done) "Done: drop here" label))
      (match-beginning 0))))

(defun neomoon-stage-rows-test--event (type from to)
  "A TYPE mouse event from row FROM to row TO, as the command loop makes them."
  (let ((w (selected-window)))
    (list type (list w (neomoon-stage-rows-test--pos from) '(0 . 0) 0)
          (list w (neomoon-stage-rows-test--pos to) '(0 . 0) 0))))

(ert-deftest neomoon-stage-rows-drawn-and-hover ()
  (neomoon-stage-rows-test--with
   (with-current-buffer (neomoon-stage-buffer-name neomoon-stage-work-id)
     (should (get-text-property (neomoon-stage-rows-test--pos "Alpha job") 'neomoon-row))
     (should (eq 'done (get-text-property (neomoon-stage-rows-test--pos 'done) 'neomoon-row))))
   (cl-letf (((symbol-function 'make-process) (lambda (&rest _) (error "subprocess")))
             ((symbol-function 'call-process) (lambda (&rest _) (error "subprocess"))))
     (ert-info ("hover shows report and model, and runs no process")
       (let ((text (neomoon-stage-rows--echo (selected-window) nil (neomoon-stage-rows-test--pos "Gamma job"))))
         (should (string-match-p "Nearly done" text))
         (should (string-match-p "claude-test-9" text)))))))

(ert-deftest neomoon-stage-rows-open-tracker-or-run ()
  (neomoon-stage-rows-test--with
   (let (opened)
     (cl-letf (((symbol-function 'claude-task-detail-open) (lambda (task) (push (list 'task task) opened)))
               ((symbol-function 'claude-run-detail-open) (lambda (id _l) (push (list 'run id) opened))))
       (with-current-buffer (neomoon-stage-buffer-name neomoon-stage-work-id)
         (goto-char (neomoon-stage-rows-test--pos "Beta job"))
         (neomoon-stage-rows-open-at-point)
         (goto-char (neomoon-stage-rows-test--pos "Gamma job"))
         (neomoon-stage-rows-open-at-point)))
     (should (equal 'task (car (cadr opened))))
     (should (equal '(run "a1") (car opened))))))

(ert-deftest neomoon-stage-rows-drag-reorders ()
  (neomoon-stage-rows-test--with
   (neomoon-stage-rows-drag (neomoon-stage-rows-test--event 'drag-mouse-1 "Gamma job" "Alpha job"))
   (should (equal '("Gamma job" "Alpha job" "Beta job #7") (neomoon-stage-rows-test--labels)))
   (should (< (neomoon-stage-rows-test--pos "Gamma job") (neomoon-stage-rows-test--pos "Alpha job")))
   (neomoon-stage-rows-drag (neomoon-stage-rows-test--event 'drag-mouse-1 "Gamma job" "Beta job"))
   (should (equal '("Alpha job" "Beta job #7" "Gamma job") (neomoon-stage-rows-test--labels)))
   (ert-info ("a click without a drag is ignored")
     (should-not (neomoon-stage-rows-drag (neomoon-stage-rows-test--event 'drag-mouse-1 "Alpha job" "Alpha job"))))))

(ert-deftest neomoon-stage-rows-drag-to-done-uses-tracker ()
  (neomoon-stage-rows-test--with
   (neomoon-stage-rows-drag (neomoon-stage-rows-test--event 'drag-mouse-1 "Beta job" 'done))
   (should (equal "DONE" (plist-get (claude-task-detail-parse (claude-task-detail-show-json 7)) :state)))
   (should-not (member "Beta job #7" (neomoon-stage-rows-test--labels)))
   (with-current-buffer (neomoon-stage-buffer-name neomoon-stage-work-id)
     (goto-char (point-min))
     (search-forward "Items")
     (should-not (search-forward "Beta job" nil t)))))

(ert-deftest neomoon-stage-rows-keyboard-move-and-done ()
  (neomoon-stage-rows-test--with
   (with-current-buffer (neomoon-stage-buffer-name neomoon-stage-work-id)
     (goto-char (neomoon-stage-rows-test--pos "Alpha job"))
     (neomoon-stage-rows-down)
     (should (equal "Alpha job" (plist-get (neomoon-stage-rows--at) :label)))
     (should (equal '("Beta job #7" "Alpha job" "Gamma job") (neomoon-stage-rows-test--labels)))
     (neomoon-stage-rows-up)
     (should (equal '("Alpha job" "Beta job #7" "Gamma job") (neomoon-stage-rows-test--labels)))
     (neomoon-stage-rows-done-at-point)
     (should (equal '("Beta job #7" "Gamma job") (neomoon-stage-rows-test--labels))))))

(ert-deftest neomoon-stage-rows-run-detail-pills ()
  (neomoon-stage-rows-test--with
   (with-temp-buffer
     (claude-run-detail-mode)
     (setq claude-run-detail--agent "a1" claude-run-detail--label "Gamma job")
     (claude-run-detail--redraw)
     (let ((text (buffer-string)))
       (dolist (s '("Back" "Stop" "Retry" "running" "claude-test-9" "Nearly done"))
         (should (string-match-p s text))))
     ;; Stop is the one button system's danger button, held to confirm
     (goto-char (point-min))
     (search-forward "Stop")
     (let ((stop (widget-at (match-beginning 0))))
       (should (eq (widget-get stop :label-face) 'neomoon-button-danger))
       (should (eq (widget-get stop :confirm) 'hold))
       (should (equal (widget-get stop :help-echo) "Hold to stop this run"))))))

(defun neomoon-stage-rows-test--count (needle)
  (with-current-buffer (neomoon-stage-buffer-name neomoon-stage-work-id)
    (how-many (regexp-quote needle) (point-min) (point-max))))

(ert-deftest neomoon-stage-rows-idle-ticks-touch-nothing ()
  "Syncs and clock ticks with no change: the Items list and the live strip once each,
no render from a tick, no change to the buffer."
  (neomoon-stage-rows-test--with
   (with-temp-file claude-links-file
     (insert (format "{\"agent\":\"a1\",\"kind\":\"todo\",\"desc\":\"Gamma job\",\"status\":\"wait\",\"transcript\":%S}\n" transcript)))
   (setq claude-links--rows nil)
   (let ((renders 0) (neomoon-stage-live-visible-function (lambda (_) t)))
     (advice-add 'neomoon-stage-render :before (lambda (&rest _) (cl-incf renders)) '((name . count)))
     (unwind-protect
         (progn
           (dotimes (_ 5) (neomoon-stage-work-sync) (neomoon-stage-rows-redraw))
           (should (= 1 (neomoon-stage-rows-test--count "Items")))
           (should (= 1 (neomoon-stage-rows-test--count "stalls 1h")))
           (let ((buf (get-buffer (neomoon-stage-buffer-name neomoon-stage-work-id))))
             (neomoon-stage-live--tick t)
             (let ((tick (buffer-modified-tick buf)) (before renders))
               (dotimes (_ 20) (neomoon-stage-live--tick t))
               (should (= renders before))
               (should (= tick (buffer-modified-tick buf))))))
       (advice-remove 'neomoon-stage-render 'count)))))

(ert-deftest neomoon-stage-rows-each-task-once ()
  "After syncs and ticks, whatever the state, each task id and label shows exactly once."
  (neomoon-stage-rows-test--with
   (let ((neomoon-stage-live-visible-function (lambda (_) t)))
     (dolist (state '("running" "wait" "failed" "done"))
       (with-temp-file claude-links-file
         (insert (format "{\"agent\":\"a1\",\"kind\":\"todo\",\"desc\":\"Gamma job\",\"status\":%S,\"transcript\":%S}\n" state transcript)))
       (setq claude-links--rows nil)
       (dotimes (_ 3) (neomoon-stage-work-sync) (neomoon-stage-rows-redraw) (neomoon-stage-live--tick nil))
       (dolist (label '("Alpha job" "Beta job" "Gamma job"))
         (with-current-buffer (neomoon-stage-buffer-name neomoon-stage-work-id)
           (goto-char (point-min))
           (search-forward "\nItems")
           ;; below the scene's own text, past the sparkline strip: the Items list only
           (should (= 1 (how-many (regexp-quote label) (point) (point-max))))))))))

(provide 'neomoon-stage-rows-test)
;;; neomoon-stage-rows-test.el ends here

(ert-deftest neomoon-stage-rows-fold-old-done ()
  (neomoon-stage-rows-test--with
   (let ((rows (cl-loop for i below 7 collect (list :id (format "d%d" i) :label (format "Fin%d" i) :state "done"))))
     (with-temp-buffer
       (cl-letf (((symbol-function 'neomoon-stage-live-work-refresh) #'ignore)
                 ((symbol-function 'neomoon-stage-live-prune) #'ignore)
                 ((symbol-function 'neomoon-stage-live-draw-row)
                  (lambda (r) (prog1 (point) (insert (cadr r))))))
         (neomoon-stage-rows-insert rows))
       (should (string-match-p "2 earlier" (buffer-string)))
       (should-not (string-match-p "Fin1" (buffer-string)))
       (should (string-match-p "Fin6" (buffer-string)))))))
