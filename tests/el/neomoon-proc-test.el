;;; neomoon-proc-test.el --- ERT for neomoon-proc -*- lexical-binding: t -*-
(require 'ert)
(require 'neomoon-proc)
(require 'neomoon-freeze-watch)

(defun neomoon-proc-test--fake (sleep)
  "A fake homund that sleeps SLEEP seconds, then prints ok."
  (let ((f (make-temp-file "homund" nil ".sh")))
    (write-region (format "#!/bin/sh\nsleep %s\necho ok\n" sleep) nil f)
    (set-file-modes f #o755)
    f))

(ert-deftest neomoon-proc-slow-command-neither-blocks-nor-overlaps ()
  (let* ((fake (neomoon-proc-test--fake 5)) (neomoon-proc--running (make-hash-table :test #'equal))
         (t0 (float-time)) (proc (neomoon-proc-async "k" fake '("presence") #'ignore)))
    (unwind-protect
        (progn (should proc)
               (should (< (- (float-time) t0) 1.0))
               (should (process-live-p proc))
               (should-not (neomoon-proc-async "k" fake nil #'ignore))
               (should (neomoon-proc-async "other" "true" nil #'ignore)))
      (when proc (delete-process proc))
      (delete-file fake))))

(ert-deftest neomoon-proc-async-runs-done-and-frees-the-key ()
  (let* ((neomoon-proc--running (make-hash-table :test #'equal)) got)
    (neomoon-proc-async "k" "echo" '("hi") (lambda (s o) (setq got (cons s o))))
    (with-timeout (5 (ert-fail "no sentinel"))
      (while (not got) (accept-process-output nil 0.05)))
    (should (equal got '(0 . "hi\n")))
    (should (neomoon-proc-async "k" "true" nil nil))))

(ert-deftest neomoon-proc-sync-times-out-and-logs-slow-calls ()
  (let* ((fake (neomoon-proc-test--fake 5)) (log (make-temp-file "gaps"))
         (neomoon-freeze-watch-log log) (neomoon-proc-slow 0.1) (t0 (float-time)))
    (unwind-protect
        (progn (should-not (car (neomoon-proc-sync fake nil nil 0.5)))
               (should (< (- (float-time) t0) 2.0))
               (should (string-match-p ":external" (with-temp-buffer (insert-file-contents log) (buffer-string))))
               (should (equal '(0 . "ok\n") (neomoon-proc-sync (neomoon-proc-test--fake 0) nil))))
      (delete-file fake) (delete-file log))))

(ert-deftest neomoon-proc-sync-skips-a-call-that-timed-out ()
  ;; A process that never ends, on a stubbed clock: no wall time, no shared log file.
  (let ((clock 1000.0) (started 0) logs (neomoon-proc-slow 0.1)
        (neomoon-proc--tripped (make-hash-table :test #'equal)))
    (cl-letf (((symbol-function 'neomoon-proc--start) (lambda (&rest _) (cl-incf started) 'fake))
              ((symbol-function 'float-time) (lambda (&optional _) (cl-incf clock 0.01)))
              ((symbol-function 'process-live-p) (lambda (_) t))
              ((symbol-function 'accept-process-output) #'ignore)
              ((symbol-function 'delete-process) #'ignore)
              ((symbol-function 'neomoon-proc--take) (lambda (_) ""))
              ((symbol-function 'neomoon-proc--log) (lambda (key _elapsed &rest more) (push (cons key more) logs))))
      (should-not (car (neomoon-proc-sync "prog" '("x") nil 0.3)))
      (should (= 1 started))
      (should (equal '(nil . "") (neomoon-proc-sync "prog" '("x") nil 0.3)))
      (should (= 1 started))                  ; skipped: not started again
      (should (= 1 (length logs)))            ; logged once
      (should (plist-get (cdar logs) :timeout)))))

;; A fake process that stays live for 3 polls, on a stubbed clock: no wall time passes.
(ert-deftest neomoon-proc-sync-runs-no-timers-while-it-waits ()
  ;; A timer run inside the wait could start its own sync call there: waits nest and add up.
  ;; `accept-process-output' runs timers unless JUST-THIS-ONE is set, so every poll must set it.
  (let ((polls nil) (clock 1000.0) (live 3) (neomoon-proc-slow 1e9)
        (neomoon-proc--tripped (make-hash-table :test #'equal)))
    (cl-letf (((symbol-function 'neomoon-proc--start) (lambda (&rest _) 'fake))
              ((symbol-function 'float-time) (lambda (&optional _) (cl-incf clock 0.01)))
              ((symbol-function 'process-live-p) (lambda (_) (> live 0)))
              ((symbol-function 'accept-process-output)
               (lambda (proc secs millis just-this-one)
                 (push (list proc secs millis just-this-one) polls) (cl-decf live) nil))
              ((symbol-function 'process-exit-status) (lambda (_) 0))
              ((symbol-function 'neomoon-proc--take) (lambda (_) "ok\n")))
      (should (equal '(0 . "ok\n") (neomoon-proc-sync "x" nil)))
      (should (= 3 (length polls)))
      (should (cl-every (lambda (p) (and (eq 'fake (car p)) (nth 3 p))) polls)))))
