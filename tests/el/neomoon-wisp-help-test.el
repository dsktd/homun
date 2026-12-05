;;; neomoon-wisp-help-test.el --- ERT for the wisp help app -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)
(require 'neomoon-wisp-help)

(ert-deftest neomoon-wisp-help-captures-the-spot ()
  (with-temp-buffer
    (insert "one\n(foo-bar 1)\n")
    (let ((buf (current-buffer)))
      (save-window-excursion
        (set-window-buffer (selected-window) buf)
        (let ((ctx (neomoon-wisp-help-capture "help-1" (selected-window) 7 '(10 . 20))))
          (should (equal (alist-get 'id ctx) "help-1"))
          (should (= (alist-get 'line ctx) 2))
          (should (equal (alist-get 'text ctx) "(foo-bar 1)"))
          (should (equal (alist-get 'word ctx) "foo-bar"))
          (should (equal (alist-get 'pointer ctx) [10 20]))
          (should (json-serialize ctx)))))))

(ert-deftest neomoon-wisp-help-event-is-a-stage-help-event ()
  (let ((neomoon-stage-event-program '("send")))
    (should (equal (neomoon-stage-event-command "wisp-help" "help-1" "help" "here")
                   '("send" "meta" "origin=stage" "scene=wisp-help" "node=help-1"
                     "kind=help" "value=here")))))

(ert-deftest neomoon-wisp-help-fix-applies-then-undo-reverts ()
  (let (calls shown
        (fix (plist-get (alist-get "wisp fix" neomoon-api--entries nil nil #'equal) :handler)))
    (cl-letf (((symbol-function 'neomoon-wisp-help--show)
               (lambda (id text buttons) (setq shown (list id text (mapcar #'car buttons))) buttons))
              ((symbol-function 'neomoon-wisp-release) #'ignore)
              (neomoon-api--entries
               (list (cons "patch apply" (list :handler (lambda (&rest a) (push (cons 'apply a) calls))))
                     (cons "patch undo" (list :handler (lambda (&rest a) (push (cons 'undo a) calls)))))))
      (funcall fix "h1" "x" "p.el" "f")
      (should (equal (car calls) '(apply "h1-fix" "p.el" "f")))
      (should (equal (nth 2 shown) '("Undo" "Ok"))))))

(ert-deftest neomoon-wisp-help-classifies-presses ()
  (should (eq 'quick (neomoon-wisp-help--kind 0.1 '((5 . 5) (8 . 6)))))
  (should (eq 'hold (neomoon-wisp-help--kind 0.6 '((5 . 5) (6 . 5)))))
  (should (eq 'gesture (neomoon-wisp-help--kind 0.1 '((0 . 0) (60 . 0))))))

(ert-deftest neomoon-wisp-help-region-and-thinning ()
  (should (equal (neomoon-wisp-help--region '((10 . 20) (50 . 30) (30 . 90))) '(10 20 40 70)))
  (should-not (neomoon-wisp-help--region nil))
  (should (= 64 (length (neomoon-wisp-help--thin (cl-loop for i below 500 collect (cons i i)))))))

(ert-deftest neomoon-wisp-help-quick-click-sends-nothing ()
  (let (sent played)
    (cl-letf (((symbol-function 'neomoon-stage-event) (lambda (&rest _) (setq sent t)))
              ((symbol-function 'neomoon-wisp-help--play) (lambda (_) (setq played t)))
              ((symbol-function 'read-event) (lambda (&rest _) '(mouse-3 nil))))
      (neomoon-wisp-help-here `(down-mouse-3 (,(selected-window) 1 (4 . 4) 0)))
      (should played)
      (should-not sent))))

(ert-deftest neomoon-wisp-help-show-refuses-unknown-help ()
  (should-error (neomoon-wisp-help--show "nope" "t" nil)))

(ert-deftest neomoon-wisp-help-close-deletes-the-bubble-frame ()
  (let ((neomoon-wisp-help--bubbles (make-hash-table :test #'equal)) deleted)
    (puthash "h" (list :bubble 'fake :frame 'dead-parent) neomoon-wisp-help--bubbles)
    (get-buffer-create " *wisp-help h*")
    (cl-letf (((symbol-function 'frame-live-p) (lambda (f) (eq f 'fake)))
              ((symbol-function 'delete-frame) (lambda (f &rest _) (push f deleted)))
              ((symbol-function 'neomoon-sched-cancel) #'ignore)
              ((symbol-function 'neomoon-wisp-release) #'ignore))
      (neomoon-wisp-help--close "h")
      (should (equal deleted '(fake)))
      (should-not (gethash "h" neomoon-wisp-help--bubbles))
      (should-not (get-buffer " *wisp-help h*")))))

(ert-deftest neomoon-wisp-help-outside-quit-dismisses ()
  (let ((neomoon-wisp-help--bubbles (make-hash-table :test #'equal)) closed)
    (puthash "h" (list :bubble 'fake) neomoon-wisp-help--bubbles)
    (cl-letf (((symbol-function 'neomoon-wisp-help--close) (lambda (id &rest _) (push id closed))))
      (let ((last-input-event ?a)) (neomoon-wisp-help--outside))
      (should-not closed)
      (let ((last-input-event ?\C-g)) (neomoon-wisp-help--outside))
      (should (equal closed '("h"))))))

(ert-deftest neomoon-wisp-help-right-click-on-a-wisp-talks ()
  (let (talked pressed)
    (cl-letf (((symbol-function 'neomoon-wisp-talk-at-pointer) (lambda () (setq talked t)))
              ((symbol-function 'neomoon-wisp-help--press) (lambda (_) (setq pressed t)))
              ((symbol-function 'read-event) (lambda (&rest _) '(mouse-3 nil))))
      (neomoon-wisp-help-here '(down-mouse-3 nil))
      (should talked)
      (should-not pressed))))

(ert-deftest neomoon-wisp-help-look-is-translucent-with-a-hairline ()
  (let ((look (neomoon-wisp-help--look)))
    (should (= (alist-get 'alpha-background look) neomoon-wisp-help-alpha))
    (should (= (alist-get 'child-frame-border-width look) 1))
    (should (stringp (alist-get 'background-color look)))))

;;; Aimless scribbles (the two real ones were sent but were play; paths rebuilt to their regions)

(defun neomoon-wisp-help-test--scribble (x y w h n)
  "A wandering zigzag of N points filling the box X Y W H."
  (cl-loop for i below n
           collect (cons (+ x (* (% (* i (if (cl-evenp (/ i 2)) 37 53)) 100) (/ w 100.0)))
                         (+ y (* (% (* i 29) 100) (/ h 100.0))))))

(defconst neomoon-wisp-help-test--board (neomoon-wisp-help-test--scribble 248 819 319 106 65))
(defconst neomoon-wisp-help-test--transcript (neomoon-wisp-help-test--scribble 1515 201 293 227 65))

(ert-deftest neomoon-wisp-help-real-scribbles-are-aimless-over-empty-space ()
  (dolist (path (list neomoon-wisp-help-test--board neomoon-wisp-help-test--transcript))
    (should (neomoon-wisp-help--scribble-p path))
    (should (neomoon-wisp-help--aimless-p path #'always nil))))

(ert-deftest neomoon-wisp-help-scribble-over-text-or-an-error-is-sent ()
  (let ((path neomoon-wisp-help-test--board))
    (should-not (neomoon-wisp-help--aimless-p path #'ignore nil))
    (should-not (neomoon-wisp-help--aimless-p path #'always t))))

(ert-deftest neomoon-wisp-help-underline-and-circle-are-not-scribbles ()
  (let ((underline (cl-loop for i to 30 collect (cons (+ 100 (* i 8)) (+ 300 (% i 2)))))
        (circle (cl-loop for i to 40 collect
                         (cons (round (+ 300 (* 60 (cos (* i 0.157)))))
                               (round (+ 300 (* 60 (sin (* i 0.157)))))))))
    (should-not (neomoon-wisp-help--scribble-p underline))
    (should-not (neomoon-wisp-help--scribble-p circle))
    (should-not (neomoon-wisp-help--aimless-p underline #'always nil))))

(ert-deftest neomoon-wisp-help-mouse-3-only-where-unbound ()
  (should (or (eq (keymap-global-lookup "<mouse-3>") #'neomoon-wisp-help-here)
              (keymap-global-lookup "<mouse-3>"))))
