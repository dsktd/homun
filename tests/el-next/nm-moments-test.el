;;; nm-moments-test.el --- moments fire one flourish, once, and not at start -*- lexical-binding: t -*-

(require 'ert)
(require 'nm-moments)

(defmacro nm-moments-test--with (&rest body)
  "Run BODY with fresh state, `nm-moments-fire' recording its moments."
  `(let ((nm-state--docs (make-hash-table :test #'equal)) (nm-state--dirty nil) (nm-state--subs nil)
         (nm-moments--seen (make-hash-table :test #'equal)) (nm-moments--sub nil)
         (nm-reduced-motion nil) fired)
     (cl-letf (((symbol-function 'nm-moments-fire) (lambda (name &optional _role) (push name fired))))
       (unwind-protect (progn ,@body) (nm-moments-stop)))))

(defun nm-moments-test--session (turns agents)
  (nm-state-load "session/a" `((turns . ,turns) (agents . ,agents))))

(ert-deftest nm-moments-start-fires-nothing-then-send-and-agent-done-fire ()
  (nm-moments-test--with
   (nm-moments-test--session '(((state . "done"))) '(((id . "x") (state . "running"))))
   (nm-moments-start)
   (nm-state-flush)
   (should-not fired)
   (nm-moments-test--session '(((state . "done")) ((state . "open"))) '(((id . "x") (state . "done"))))
   (nm-state-flush)
   (should (equal (sort (mapcar #'symbol-name fired) #'string<) '("agent-done" "send")))))

(ert-deftest nm-moments-landing-and-ci-green-fire-on-growth ()
  (nm-moments-test--with
   (nm-state-load "queue-done" '(((id . "1"))))
   (nm-state-load "trains" '((gates . (((state . "red"))))))
   (nm-moments-start)
   (nm-state-load "queue-done" '(((id . "1")) ((id . "2"))))
   (nm-state-load "trains" '((gates . (((state . "landed"))))))
   (nm-state-flush)
   (should (equal (sort (mapcar #'symbol-name fired) #'string<) '("ci-green" "landing")))))

(ert-deftest nm-moments-reduced-motion-draws-nothing ()
  (let ((nm-reduced-motion t) (nm-fx--marks nil))
    (should-not (nm-moments-fire 'send))
    (should-not nm-fx--marks)))

;;; nm-moments-test.el ends here
