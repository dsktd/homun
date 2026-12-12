;;; nm-phone-touch-test.el --- Swipes across the catch-up reader -*- lexical-binding: t -*-

(require 'ert)
(require 'nm-phone-touch)

(defun nm-phone-touch-test--posn (x y)
  "A position in the selected window at pixel X, Y."
  (list (selected-window) 1 (cons x y) 0 nil 1 (cons 0 0) nil (cons 0 0) (cons 1 1)))

(defmacro nm-phone-touch-test--with (catchup &rest body)
  "Run BODY on a 400 px wide main window, the reader open when CATCHUP.
`swiped' holds the directions stepped, newest first."
  (declare (indent 1))
  `(let ((nm-state--docs (make-hash-table :test #'equal)) (nm-state--dirty nil) (nm-state--subs nil)
         (nm-phone-touch--finger nil) swiped)
     (when ,catchup (nm-state-load "ui/catchup" '((index . 0))))
     (cl-letf (((symbol-function 'nm-region-window) (lambda (r) (and (eq r 'main) (selected-window))))
               ((symbol-function 'window-pixel-width) (lambda (&rest _) 400))
               ((symbol-function 'nm-defer) (lambda (fn &rest _) (funcall fn)))
               ((symbol-function 'nm-catchup-swipe) (lambda (d) (push d swiped))))
       ,@body)))

(defun nm-phone-touch-test--swipe (x0 y0 x1 y1 &optional canceled)
  "A finger from X0, Y0 to X1, Y1, lifted (or CANCELED)."
  (nm-phone-touch--watch `(touchscreen-begin (7 . ,(nm-phone-touch-test--posn x0 y0))))
  (nm-phone-touch--watch `(touchscreen-end (7 . ,(nm-phone-touch-test--posn x1 y1)) ,canceled)))

(ert-deftest nm-phone-touch-direction ()
  (should (eq (nm-phone-touch--direction -150 10 400) 'left))
  (should (eq (nm-phone-touch--direction 150 -10 400) 'right))
  (should-not (nm-phone-touch--direction 50 0 400))
  (should-not (nm-phone-touch--direction 150 100 400)))

(ert-deftest nm-phone-touch-swipe-steps-the-reader ()
  (nm-phone-touch-test--with t
    (nm-phone-touch-test--swipe 300 100 100 110)
    (nm-phone-touch-test--swipe 50 100 300 90)
    (nm-phone-touch-test--swipe 50 100 60 300)
    (should (equal swiped '(right left)))
    (should-not nm-phone-touch--finger)))

(ert-deftest nm-phone-touch-no-swipe-without-the-reader ()
  (nm-phone-touch-test--with nil
    (nm-phone-touch-test--swipe 300 100 100 100)
    (should-not swiped)))

(ert-deftest nm-phone-touch-canceled-or-two-fingers ()
  (nm-phone-touch-test--with t
    (nm-phone-touch-test--swipe 300 100 100 100 t)
    (nm-phone-touch--watch `(touchscreen-begin (7 . ,(nm-phone-touch-test--posn 300 100))))
    (nm-phone-touch--watch '(touchscreen-update ((7) (8))))
    (nm-phone-touch--watch `(touchscreen-end (7 . ,(nm-phone-touch-test--posn 100 100))))
    (should-not swiped)))

;;; nm-phone-touch-test.el ends here
