;;; neomoon-sched-test.el --- ERT: the scheduler runs nothing under the user's hands -*- lexical-binding: t -*-
(require 'ert)
(require 'neomoon-sched)

(defmacro neomoon-sched-test--fresh (&rest body)
  "Run BODY with an empty scheduler."
  `(let ((neomoon-sched--timers (make-hash-table :test #'equal))
         (neomoon-sched--queues nil)
         (neomoon-sched--stats (list :overruns 0 :longest 0.0 :longest-name nil :skipped 0 :runs 0)))
     (unwind-protect (progn ,@body)
       (maphash (lambda (_ v) (when (timerp v) (cancel-timer v))) neomoon-sched--timers))))

(ert-deftest neomoon-sched-test-busy-after-input ()
  (let ((neomoon-sched--last-input (float-time)))
    (should (neomoon-sched-user-busy-p)))
  (let ((neomoon-sched--last-input 0.0))
    (should-not (neomoon-sched-user-busy-p))))

(ert-deftest neomoon-sched-test-busy-while-touching ()
  (let ((neomoon-sched--last-input 0.0) (touch-screen-current-tool '(down)))
    (should (neomoon-sched-user-busy-p))))

(ert-deftest neomoon-sched-test-defer-by-priority-and-name ()
  (neomoon-sched-test--fresh
   (let (ran)
     (neomoon-sched-defer (lambda () (push 'b ran)) :priority 20)
     (neomoon-sched-defer (lambda () (push 'a ran)) :priority 10)
     (neomoon-sched-defer (lambda () (push 'old ran)) :name 'x)
     (neomoon-sched-defer (lambda () (push 'new ran)) :name 'x :priority 90)
     (should (= (plist-get (neomoon-sched-stats) :depth) 3))
     (let ((neomoon-sched--last-input 0.0)) (neomoon-sched--pump 'idle))
     (should (equal (nreverse ran) '(a b new))))))

(ert-deftest neomoon-sched-test-pump-waits-while-busy ()
  (neomoon-sched-test--fresh
   (let (ran)
     (neomoon-sched-defer (lambda () (push 1 ran)))
     (let ((neomoon-sched--last-input (float-time))) (neomoon-sched--pump 'idle))
     (should-not ran)
     (should (= (plist-get (neomoon-sched-stats) :depth) 1))
     (should (= (plist-get (neomoon-sched-stats) :skipped) 1))
     (let ((neomoon-sched--last-input 0.0)) (neomoon-sched--pump 'idle))
     (should (equal ran '(1))))))

(ert-deftest neomoon-sched-test-chunked-spreads-items ()
  (neomoon-sched-test--fresh
   (let (seen (neomoon-sched--last-input 0.0))
     (neomoon-sched-chunked '(1 2 3 4 5) (lambda (i) (push i seen)) :per-tick 2 :name 'c)
     (neomoon-sched--pump 'idle)
     (should (equal (reverse seen) '(1 2)))
     (neomoon-sched--pump 'idle)
     (neomoon-sched--pump 'idle)
     (should (equal (reverse seen) '(1 2 3 4 5)))
     (should (= (plist-get (neomoon-sched-stats) :depth) 0)))))

(ert-deftest neomoon-sched-test-overrun-and-longest-counted ()
  (neomoon-sched-test--fresh
   (let ((neomoon-sched--last-input 0.0) (neomoon-sched-budget-ms '((idle . 1))))
     (neomoon-sched-defer (lambda () (sleep-for 0.02)) :name 'slow)
     (neomoon-sched--pump 'idle)
     (let ((stats (neomoon-sched-stats)))
       (should (= (plist-get stats :overruns) 1))
       (should (>= (plist-get stats :longest) 15))
       (should (eq (plist-get stats :longest-name) 'slow))))))

(ert-deftest neomoon-sched-test-after-idle-debounces-and-cancels ()
  (neomoon-sched-test--fresh
   (neomoon-sched-after-idle 5 #'ignore 'k)
   (let ((timer (gethash 'k neomoon-sched--timers)))
     (neomoon-sched-after-idle 5 #'ignore 'k)
     (should (eq timer (gethash 'k neomoon-sched--timers))))
   (neomoon-sched-cancel 'k)
   (should-not (gethash 'k neomoon-sched--timers))))

(ert-deftest neomoon-sched-test-after-idle-holds-back-while-busy ()
  (neomoon-sched-test--fresh
   (let (ran)
     (let ((neomoon-sched--last-input (float-time)))
       (neomoon-sched--fire 1 (lambda () (setq ran t)) 'k))
     (should-not ran)
     (should (timerp (gethash 'k neomoon-sched--timers)))
     (let ((neomoon-sched--last-input 0.0))
       (neomoon-sched--fire 1 (lambda () (setq ran t)) 'k))
     (should ran))))

(ert-deftest neomoon-sched-test-next-time-is-the-due-time-of-a-pending-timer ()
  (neomoon-sched-test--fresh
   (should-not (neomoon-sched-next-time 'n))
   (neomoon-sched-after-idle 0 #'ignore 'n :wait 30)
   (should (< 25 (- (neomoon-sched-next-time 'n) (float-time)) 31))
   (neomoon-sched-cancel 'n)
   (should-not (neomoon-sched-next-time 'n))))

(ert-deftest neomoon-sched-test-after-idle-always-runs-busy ()
  (neomoon-sched-test--fresh
   (let ((n 0) (neomoon-sched--last-input (float-time)))
     (neomoon-sched-after-idle 0 (lambda () (cl-incf n)) 'a :always t :wait 30)
     (should (neomoon-sched-next-time 'a))
     (neomoon-sched--fire 0 (lambda () (cl-incf n)) 'a t)
     (should (= n 1))
     (should-not (neomoon-sched-next-time 'a)))))

(ert-deftest neomoon-sched-test-every-skips-busy-ticks-unless-always ()
  (neomoon-sched-test--fresh
   (let ((n 0) (neomoon-sched--last-input (float-time)))
     (neomoon-sched--tick 'e nil (lambda () (cl-incf n)))
     (should (= n 0))
     (neomoon-sched--tick 'e t (lambda () (cl-incf n)))
     (should (= n 1)))))

(ert-deftest neomoon-sched-test-retime-running-job ()
  (neomoon-sched-test--fresh
   (neomoon-sched-every 0.5 #'ignore 'rt)
   (neomoon-sched-retime 'rt 20)
   (should (= 20 (timer--repeat-delay (gethash 'rt neomoon-sched--timers))))
   (neomoon-sched-retime 'absent 3)
   (should-not (gethash 'absent neomoon-sched--timers))))
