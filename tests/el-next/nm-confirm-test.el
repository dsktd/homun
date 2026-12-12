;;; nm-confirm-test.el --- hold and drag to confirm a widget -*- lexical-binding: t -*-

(require 'ert)
(require 'nm-confirm)
(require 'nm-inline)

(defmacro nm-confirm-test--with (kind &rest body)
  "Run BODY with a KIND confirm button shown; `n' counts its actions."
  (declare (indent 1))
  `(save-window-excursion
     (with-temp-buffer
       (let ((n 0) (msgs nil) (nm-confirm-drag-distance 40) (nm-confirm--down nil))
         (insert "x " (nm-widget-button "Drop" 'danger (lambda () (cl-incf n)) :confirm ,kind))
         (set-window-buffer nil (current-buffer))
         (cl-letf (((symbol-function 'message)
                    (lambda (f &rest a) (push (apply #'format f a) msgs))))
           ,@body)))))

(defun nm-confirm-test--ev (type pos x ms &optional start)
  "A mouse event TYPE at POS, pixel X, time MS; START is a drag's start posn."
  (let ((posn `(,(selected-window) ,pos (,x . 0) ,ms nil ,pos nil nil nil nil)))
    (if start (list type start posn) (list type posn))))

(ert-deftest nm-confirm-a-hold-acts-only-when-held-long-enough ()
  (nm-confirm-test--with 'hold
    (should (eq (lookup-key (get-text-property 4 'keymap) [down-mouse-1]) #'nm-confirm-down))
    (nm-confirm-down (nm-confirm-test--ev 'down-mouse-1 4 30 1000))
    (nm-confirm-up (nm-confirm-test--ev 'mouse-1 4 30 1200))   ; 0.2 s: too short
    (should (= n 0))
    (should (string-match-p "▰.*Hold" (car msgs)))
    (nm-confirm-down (nm-confirm-test--ev 'down-mouse-1 4 30 2000))
    (nm-confirm-up (nm-confirm-test--ev 'mouse-1 5 30 2700))   ; 0.7 s
    (should (= n 1))))

(ert-deftest nm-confirm-a-drag-acts-only-when-dragged-far-left ()
  (nm-confirm-test--with 'drag
    (let ((s (car (cdr (nm-confirm-test--ev 'down-mouse-1 6 100 0)))))
      (nm-confirm-down (list 'down-mouse-1 s))
      (nm-confirm-up (nm-confirm-test--ev 'drag-mouse-1 3 80 900 s))   ; 20 px
      (should (= n 0))
      (nm-confirm-down (list 'down-mouse-1 s))
      (nm-confirm-up (nm-confirm-test--ev 'drag-mouse-1 8 150 900 s))  ; right
      (should (= n 0))
      (nm-confirm-down (list 'down-mouse-1 s))
      (nm-confirm-up (nm-confirm-test--ev 'drag-mouse-1 1 50 300 s))   ; 50 px left
      (should (= n 1)))))

(ert-deftest nm-confirm-cancel-and-the-keyboard ()
  (nm-confirm-test--with 'hold
    ;; a hold released off the button cancels, however long
    (nm-confirm-down (nm-confirm-test--ev 'down-mouse-1 4 30 0))
    (nm-confirm-up (nm-confirm-test--ev 'mouse-1 1 0 5000))
    (should (= n 0))
    (should-not nm-confirm--down)
    ;; a release with no press on a button does nothing
    (nm-confirm-up (nm-confirm-test--ev 'mouse-1 4 30 9000))
    (should (= n 0))
    ;; RET arms, RET again confirms
    (goto-char 4)
    (nm-widget-press)
    (should (= n 0))
    (nm-widget-press)
    (should (= n 1))))

(ert-deftest nm-confirm-the-link-and-form-syntax-ask-for-it ()
  (should (eq (plist-get (nm-inline--link-spec "Rm" "neomoon:click/rm?confirm=drag") :confirm) 'drag))
  (should-not (plist-get (nm-inline--link-spec "Rm" "neomoon:click/rm?confirm=no") :confirm))
  (let ((nm-widget-context '("r" . "u1")))
    (cl-letf (((symbol-function 'nm-widget-answers) #'ignore)
              ((symbol-function 'nm-widget--pending-p) #'ignore))
      (let ((s (nm-inline--form "(buttons :confirm hold (a \"A\") (b \"B\" ?confirm=drag))")))
        (should (string-match-p "Hold: A" s))
        (should (string-match-p "Drag: B" s))
        (should (eq (get-text-property (string-match "Drag" s) 'nm-widget-confirm s) 'drag))))))
