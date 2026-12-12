;;; nm-catchup-test.el --- the catch-up reader: unread replies, steps, done -*- lexical-binding: t -*-

(require 'ert)
(require 'nm-state)
(require 'nm-region)
(require 'nm-catchup)
(require 'nm-phone-touch)

(defun nm-catchup-test--block (id &optional agent)
  `((type . "text") (id . ,id) (text . ,id) ,@(and agent `((agent . ,agent)))))

(defmacro nm-catchup-test--with (marker &rest body)
  "Run BODY on a fresh replica: replies r1 r2 r3 (and one of a subagent) of \"manager\", read up to MARKER."
  (declare (indent 1))
  `(let ((nm-state--docs (make-hash-table :test #'equal)) (nm-state--dirty nil)
         (nm-state--subs nil) (nm-view--live nil) (nm-region--defaults nil))
     (nm-state-load "session/manager"
                    `((blocks . [,(nm-catchup-test--block "r1") ,(nm-catchup-test--block "x" "sub")
                                 ,(nm-catchup-test--block "r2") ,(nm-catchup-test--block "r3")])))
     (when ,marker (nm-state-load "ui/read" `(("manager" . ,,marker))))
     ,@body))

(ert-deftest nm-catchup-counts-replies-after-the-marker ()
  (nm-catchup-test--with "r1"
    (should (equal (mapcar (lambda (b) (alist-get 'id b)) (nm-catchup-unread "manager")) '("r2" "r3")))))

(ert-deftest nm-catchup-nothing-unread-without-a-marker ()
  (nm-catchup-test--with nil
    (should (= (nm-catchup-count "manager") 0))))

(ert-deftest nm-catchup-a-marker-no-longer-held-makes-all-unread ()
  (nm-catchup-test--with "gone"
    (should (= (nm-catchup-count "manager") 3))))

(ert-deftest nm-catchup-steps-stay-inside-the-list ()
  (nm-catchup-test--with "r1"
    (cl-letf (((symbol-function 'nm-region-pin) #'ignore) ((symbol-function 'nm-region-show) #'ignore)
              ((symbol-function 'nm-ui-set) (lambda (n v) (nm-state-load (concat "ui/" n) v))))
      (nm-catchup-open "manager")
      (nm-catchup-step -1)
      (should (= (nm-get "ui/catchup" 'index) 0))
      (nm-catchup-step 1)
      (should (= (nm-get "ui/catchup" 'index) 1))
      (nm-catchup-step 1)
      (should (= (nm-get "ui/catchup" 'index) 1)))))

(ert-deftest nm-catchup-swipes-go-next-prev-and-done ()
  (nm-catchup-test--with "r1"
    (let ((pinned 'unset) (win 'main-win))
      (cl-letf (((symbol-function 'nm-region-pin) (lambda (_r v &rest _) (setq pinned v)))
                ((symbol-function 'nm-region-show) #'ignore)
                ((symbol-function 'nm-region-window) (lambda (_) win))
                ((symbol-function 'window-pixel-width) (lambda (_) 400))
                ((symbol-function 'posn-window) #'car)
                ((symbol-function 'posn-x-y) #'cdr)
                ((symbol-function 'nm-defer) (lambda (fn &rest _) (funcall fn)))
                ((symbol-function 'nm-ui-set) (lambda (n v) (nm-state-load (concat "ui/" n) v))))
        (nm-catchup-open "manager")
        (cl-flet ((swipe (x1 x2)
                    (nm-phone-touch--watch `(touchscreen-begin (0 . (,win . (,x1 . 100)))))
                    (nm-phone-touch--watch `(touchscreen-end (0 . (,win . (,x2 . 110)))))))
          (swipe 300 100)
          (should (= (nm-get "ui/catchup" 'index) 1))
          (swipe 100 300)
          (should (= (nm-get "ui/catchup" 'index) 0))
          (swipe 200 180)              ; too short: a tap or a scroll
          (should (= (nm-get "ui/catchup" 'index) 0))
          (swipe 300 100)
          (swipe 300 100)
          (should-not (nm-get "ui/catchup"))
          (should-not pinned)
          (should (equal (nm-catchup--marker "manager") "r3")))))))

(ert-deftest nm-catchup-draws-the-position ()
  (should (string-match-p "2 of 7" (substring-no-properties (nm-catchup--draw '(bar 1 7) "manager")))))

;;; nm-catchup-test.el ends here
