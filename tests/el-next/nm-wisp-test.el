;;; nm-wisp-test.el --- wisps from session state, and an idle frame with none to wake -*- lexical-binding: t -*-

;; The renderer is stubbed.  The plan's check for step 6: with wisps out, an
;; idle editor has no timer and no `nm-sched' job armed (P9), so it makes no
;; Lisp wakeup in a minute or in a year.

(require 'ert)
(require 'nm-wisp)

(defvar nm-wisp-test--shader nil)
(defvar nm-wisp-test--uniforms nil "The last value written to each uniform, an alist.")

(defmacro nm-wisp-test--with (&rest body)
  "Run BODY with the renderer stubbed and fresh state, effects and wisps."
  `(let ((nm-state--docs (make-hash-table :test #'equal)) (nm-state--dirty nil) (nm-state--subs nil)
         (nm-view--live nil) (nm-fx--on nil) (nm-fx--subs nil) (nm-fx--origin nil) (nm-fx--refused nil)
         (nm-fx--sent (make-hash-table :test #'eq)) (nm-fx--marks nil) (nm-wisp--wisps nil) (nm-wisp--sub nil)
         (nm-sched--pending (make-hash-table :test #'equal))
         (nm-wisp-test--shader nil) (nm-wisp-test--uniforms nil))
     (cl-letf (((symbol-function 'nm-fx-available-p) (lambda () t))
               ((symbol-function 'neomacs-frame-shader)
                (lambda (src &rest _) (setq nm-wisp-test--shader (or src 'off)) 1.0))
               ((symbol-function 'neomacs-frame-shader-set-uniform)
                (lambda (n v) (setf (alist-get n nm-wisp-test--uniforms) v))))
       (unwind-protect (progn ,@body) (nm-wisp-stop)))))

(defun nm-wisp-test--session (role state &optional turns permissions)
  (nm-state-load (concat "session/" role)
                 `((session (state . ,state)) (turns . ,turns) (permissions . ,permissions) (blocks))))

(ert-deftest nm-wisp-every-live-session-is-a-wisp-in-its-mood ()
  (nm-wisp-test--with
   (nm-wisp-test--session "a" "running")
   (nm-wisp-test--session "b" "idle")
   (nm-wisp-test--session "c" "ended")
   (nm-wisp-start)
   (should (equal (mapcar (lambda (w) (plist-get w :id)) nm-wisp--wisps) '("b" "a")))
   (should (eql 1 (plist-get (nm-wisp--find "a") :mood)))
   (should (eql 0 (plist-get (nm-wisp--find "b") :mood)))
   (should (string-match-p "layer_wisp" nm-wisp-test--shader))
   (should (> (aref (alist-get 'wb0 nm-wisp-test--uniforms) 3) 262144.0))
   (nm-wisp-test--session "a" "waiting")
   (nm-state-flush)
   (should (eql 2 (plist-get (nm-wisp--find "a") :mood)))
   (should (equal "a: asking" (nm-wisp-label (nm-wisp--find "a"))))))

(ert-deftest nm-wisp-a-finished-turn-rings-once-and-a-failed-one-shows ()
  (nm-wisp-test--with
   (nm-wisp-test--session "a" "running")
   (nm-wisp-start)
   (nm-wisp-test--session "a" "idle" '(((id . "t") (state . "done"))))
   (nm-state-flush)
   (should (eql 3 (plist-get (nm-wisp--find "a") :mood)))
   (nm-wisp-test--session "a" "idle")
   (nm-state-flush)
   (should (eql 3 (plist-get (nm-wisp--find "a") :mood)))
   (nm-wisp-test--session "f" "idle" '(((id . "t") (state . "failed"))))
   (nm-state-flush)
   (should (eql 4 (plist-get (nm-wisp--find "f") :mood)))))

(ert-deftest nm-wisp-an-ended-session-fades-then-frees-its-slot-and-the-shader ()
  (nm-wisp-test--with
   (nm-wisp-test--session "a" "running")
   (nm-wisp-start)
   (nm-wisp-test--session "a" "ended")
   (nm-state-flush)
   (should (plist-get (nm-wisp--find "a") :fade))
   (should (= 1 (hash-table-count nm-sched--pending)))
   (plist-put (nm-wisp--find "a") :fade (- (float-time) 5))
   (nm-wisp--free)
   (should-not nm-wisp--wisps)
   (should (eq nm-wisp-test--shader 'off))
   (nm-sched-cancel 'nm-wisp-free)))

(ert-deftest nm-wisp-idle-with-wisps-out-arms-no-timer-and-no-job ()
  (nm-wisp-test--with
   (let ((timers (length timer-list)) (idle (length timer-idle-list)))
     (nm-wisp-test--session "a" "running")
     (nm-wisp-test--session "b" "idle")
     (nm-wisp-start)
     (nm-state-flush)
     (sleep-for 0.3)
     (should (= 2 (length nm-wisp--wisps)))
     (should (stringp nm-wisp-test--shader))
     (should (= 0 (hash-table-count nm-sched--pending)))
     (should (= timers (length timer-list)))
     (should (= idle (length timer-idle-list))))))

(defun nm-wisp-test--drag (w moves)
  "Run `nm-wisp-grab' on W as the pointer visits MOVES (X . Y), then lets go."
  (let* ((to (plist-get w :to)) (cur (cons nil to)) (events (append moves '(release))))
    (cl-letf (((symbol-function 'mouse-pixel-position) (lambda () cur))
              ((symbol-function 'read-event)
               (lambda ()
                 (let ((m (pop events)))
                   (if (eq m 'release) 'release
                     (setq cur (cons nil m)) '(mouse-movement))))))
      (nm-wisp-grab nil))))

(ert-deftest nm-wisp-a-right-drag-holds-and-flings-the-wisp-and-it-stays ()
  (nm-wisp-test--with
   (nm-wisp-test--session "r" "idle")
   (nm-wisp-start)
   (let* ((w (car nm-wisp--wisps)) (to (plist-get w :to)) talked
          (nm-wisp-talk-functions (list (lambda (role) (setq talked role)))))
     (nm-wisp-test--drag w (list (cons (+ (car to) 2) (cdr to))))
     (should (equal talked "r"))
     (should-not nm-wisp--put)
     (nm-wisp-test--drag w (list (cons (+ (car to) 30) (+ (cdr to) 20))))
     (should (assoc "r" nm-wisp--put))
     (should-not (equal (plist-get w :to) to))
     (nm-wisp--sync)
     (should (equal (plist-get (nm-wisp--find "r") :to) (cdr (assoc "r" nm-wisp--put)))))))

(ert-deftest nm-wisp-slots-are-limited-and-a-right-click-reaches-the-wisp-under-it ()
  (nm-wisp-test--with
   (dotimes (i 6) (nm-wisp-test--session (format "r%d" i) "idle"))
   (nm-wisp-start)
   (should (= nm-wisp-slots (length nm-wisp--wisps)))
   (let* ((w (car nm-wisp--wisps)) (to (plist-get w :to)) talked)
     (should (eq w (nm-wisp--at (+ (car to) 10) (cdr to))))
     (should-not (nm-wisp--at (+ (car to) 200) (cdr to)))
     (cl-letf (((symbol-function 'mouse-pixel-position) (lambda () (cons nil (cons (car to) (cdr to))))))
       (let ((nm-wisp-talk-functions (list (lambda (role) (setq talked role)))))
         (nm-wisp-talk)
         (should (equal talked (plist-get w :role))))))))

(ert-deftest nm-wisp-reads-the-sent-message-until-the-reply-starts ()
  (nm-wisp-test--with
   (cl-letf (((symbol-function 'nm-wisp--row)
              (lambda (_role block) (and (equal block "u1") '(500 . 300)))))
     (nm-state-load "session/a" '((session (state . "running"))
                                  (blocks ((type . "text") (id . "t0"))
                                          ((type . "user") (id . "u1")))))
     (nm-wisp-start)
     (should (equal '(500 . 300) (plist-get (nm-wisp--find "a") :to)))
     (nm-state-load "session/a" '((session (state . "running"))
                                  (blocks ((type . "user") (id . "u1"))
                                          ((type . "text") (id . "t1")))))
     (nm-state-flush)
     (should (equal (nm-wisp--corner) (plist-get (nm-wisp--find "a") :to))))))

(ert-deftest nm-wisp-reduced-motion-puts-every-wisp-away ()
  (nm-wisp-test--with
   (let ((nm-reduced-motion nil))
     (nm-wisp-test--session "a" "running")
     (nm-wisp-start)
     (should nm-wisp--wisps)
     (setq nm-reduced-motion t)
     (nm-state-load "ui/settings" '((nm-reduced-motion . t)))
     (nm-state-flush)
     (should (cl-every (lambda (w) (plist-get w :fade)) nm-wisp--wisps)))))

(provide 'nm-wisp-test)
;;; nm-wisp-test.el ends here
