;;; neomoon-wisp-screen-test.el --- ERT for wisps that feel the windows -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)
(require 'neomoon-wisp)
(require 'neomoon-wisp-screen)
(setq neomoon-wisp-cause-log-file nil)

(defun neomoon-wisp-screen-test--box (&rest props)
  "A 500x400 window at the frame's top left, mode line 20 px, overridden by PROPS."
  (let ((box (list :edges '(0 0 500 400) :body '(0 0 500 380) :cursor nil
                   :start 1 :buffer 'buf :line 20 :col 10)))
    (cl-loop for (k v) on props by #'cddr do (setq box (plist-put box k v)))
    box))

(ert-deftest neomoon-wisp-screen-fling-slows-through-window-edges ()
  "Cal: edges are friction, not walls: the fling goes on along its line, shorter."
  (cl-letf (((symbol-function 'neomoon-wisp--frame-size) (lambda () '(1000 . 800))))
    (let* ((wins '((0 0 500 400) (500 0 1000 400)))
           (free (neomoon-wisp-screen--glide '(100.0 . 100.0) '(2000.0 . 0.0) nil))
           (rubbed (neomoon-wisp-screen--glide '(100.0 . 100.0) '(2000.0 . 0.0) wins)))
      (should (> (car rubbed) 500))                 ; crosses into the next window, no bounce
      (should (< (car rubbed) (car free)))          ; but stops sooner than with no edge
      (should (= (cdr rubbed) 100.0))               ; on the fling's line
      ;; short of the edge nothing changes
      (should (equal (neomoon-wisp-screen--glide '(100.0 . 100.0) '(50.0 . 0.0) wins)
                     (neomoon-wisp-screen--glide '(100.0 . 100.0) '(50.0 . 0.0) nil))))))

(ert-deftest neomoon-wisp-screen-shared-edge-is-one-crossing ()
  (should (equal (neomoon-wisp-screen--crossings '(100.0 . 100.0) '(1.0 . 0.0)
                                                 '((0 0 500 400) (500 0 1000 400)))
                 '(400.0 900.0))))

(ert-deftest neomoon-wisp-screen-fold-between-close-walls-is-the-middle ()
  (should (= (neomoon-wisp--fold 37.0 10.0 10.5) 10.25)))

(ert-deftest neomoon-wisp-screen-rest-near-a-mode-line-sits-on-it ()
  (let ((box (neomoon-wisp-screen-test--box)))
    (should (equal (neomoon-wisp-screen--settle '(200 . 350) box) '(200.0 . 376.0)))
    (should (equal (neomoon-wisp-screen--settle '(200 . 392) box) '(200.0 . 376.0))) ; on the mode line
    (should (equal (neomoon-wisp-screen--settle '(200 . 200) box) '(200.0 . 200.0))))) ; mid text: stays

(ert-deftest neomoon-wisp-screen-rest-steps-off-the-cursor ()
  (let ((box (neomoon-wisp-screen-test--box :cursor '(200 . 200))))
    (should (equal (neomoon-wisp-screen--settle '(210 . 205) box) '(260.0 . 205.0)))  ; to its side
    (should (equal (neomoon-wisp-screen--settle '(190 . 205) box) '(140.0 . 205.0)))
    (should (equal (neomoon-wisp-screen--settle '(210 . 260) box) '(210.0 . 260.0)))) ; other line
  ;; at the right wall it steps to the left instead
  (let ((box (neomoon-wisp-screen-test--box :cursor '(470 . 200))))
    (should (equal (neomoon-wisp-screen--settle '(475 . 200) box) '(410.0 . 200.0)))))

(ert-deftest neomoon-wisp-screen-release-goes-through-the-rest-function ()
  (let* ((w (list :id neomoon-wisp--manager-id :slot 3 :to '(300 . 300) :pos '(300.0 . 300.0)
                  :seen (float-time) :mode 1 :rgb [1 1 1]))
         (neomoon-wisp--wisps (list w)) (neomoon-wisp--origin 0.0) (neomoon-wisp--held t)
         (neomoon-wisp-rest-function (lambda (_w _pos vel) (and (null vel) '(300.0 . 376.0)))))
    (cl-letf (((symbol-function 'neomoon-wisp--frame-size) (lambda () '(1000 . 800)))
              ((symbol-function 'neomoon-wisp--set-all) #'ignore)
              ((symbol-function 'neomoon-sched-every) #'ignore))
      (neomoon-wisp--release w '(1.0 . 1.0))          ; a drop near a ledge settles onto it
      (should (equal (plist-get w :to) '(300 . 376))))))

(ert-deftest neomoon-wisp-screen-resized-window-keeps-the-fraction ()
  (let* ((old (list (cons 'a (neomoon-wisp-screen-test--box))))
         (new (list (cons 'a (neomoon-wisp-screen-test--box :edges '(0 0 250 400) :body '(0 0 250 380)))))
         (go (neomoon-wisp-screen--follow-spot '(400 . 100) old new #'ignore)))
    (should (eq (cdr go) 'carry))
    (should (equal (car go) '(200.0 . 100.0)))))

(ert-deftest neomoon-wisp-screen-scroll-carries-a-wisp-with-the-text ()
  (let* ((old (list (cons 'a (neomoon-wisp-screen-test--box))))
         (new (list (cons 'a (neomoon-wisp-screen-test--box :start 200))))
         (lines (lambda (_w s0 s1) (should (= s0 1)) (should (= s1 200)) 3)))
    (should (equal (neomoon-wisp-screen--follow-spot '(100 . 200) old new lines)
                   '((100.0 . 140.0) . carry)))
    ;; scrolled far: held at the window's top; scrolled back far: onto the ledge
    (should (equal (car (neomoon-wisp-screen--follow-spot '(100 . 200) old new (lambda (&rest _) 50)))
                   '(100.0 . 16.0)))
    (should (equal (car (neomoon-wisp-screen--follow-spot '(100 . 200) old new (lambda (&rest _) -50)))
                   '(100.0 . 376.0)))
    ;; a wisp on the ledge is not text: scrolling leaves it
    (should-not (neomoon-wisp-screen--follow-spot '(100 . 376) old new lines))))

(ert-deftest neomoon-wisp-screen-deleted-window-or-new-buffer-startles ()
  (let* ((old (list (cons 'a (neomoon-wisp-screen-test--box))
                    (cons 'b (neomoon-wisp-screen-test--box :edges '(500 0 1000 400) :body '(500 0 1000 380)))))
         (gone (list (cons 'a (neomoon-wisp-screen-test--box :edges '(0 0 1000 400) :body '(0 0 1000 380)))))
         (switched (list (car old) (cons 'b (plist-put (copy-sequence (cdr (nth 1 old))) :buffer 'other)))))
    (should (equal (neomoon-wisp-screen--follow-spot '(700 . 200) old gone #'ignore)
                   '((700.0 . 182.0) . startle)))
    (should (eq (cdr (neomoon-wisp-screen--follow-spot '(700 . 200) old switched #'ignore)) 'startle))
    (should-not (neomoon-wisp-screen--follow-spot '(700 . 200) old old #'ignore))))  ; nothing changed

(ert-deftest neomoon-wisp-screen-follow-moves-only-wisps-at-rest ()
  (let* ((old (list :size '(1000 . 800) :wins (list (cons 'a (neomoon-wisp-screen-test--box)))))
         (new (list :size '(1000 . 800)
                    :wins (list (cons 'a (neomoon-wisp-screen-test--box :edges '(0 0 250 400) :body '(0 0 250 380))))))
         (rest (list :id "r" :slot 0 :to '(400 . 100) :hop 1.0 :mv 1 :resting t))
         (flying (list :id "f" :slot 1 :to '(400 . 100) :hop 9.8 :mv 0))
         (steered (list :id "s" :slot 2 :to '(400 . 100) :hop 1.0 :persona '(x)))
         (neomoon-wisp--wisps (list rest flying steered))
         (neomoon-wisp--play nil) (neomoon-wisp--held nil) (neomoon-wisp-screen t)
         (neomoon-wisp-screen--seen old) (moved nil))
    (cl-letf (((symbol-function 'neomoon-wisp-screen--look) (lambda () new))
              ((symbol-function 'neomoon-wisp--now) (lambda () 10.0))
              ((symbol-function 'neomoon-wisp--move)
               (lambda (w to &rest _) (push (cons (plist-get w :id) to) moved) (plist-put w :resting nil))))
      (neomoon-wisp-screen--follow)
      (should (equal moved '(("r" 200 . 100))))
      (should (plist-get rest :resting))           ; still at rest after following
      (should (eq neomoon-wisp-screen--seen new)))))

(ert-deftest neomoon-wisp-screen-frame-resize-is-left-to-the-resize-hop ()
  (let* ((old (list :size '(1000 . 800) :wins (list (cons 'a (neomoon-wisp-screen-test--box)))))
         (new (list :size '(800 . 800) :wins (list (cons 'a (neomoon-wisp-screen-test--box :edges '(0 0 250 400))))))
         (neomoon-wisp--wisps (list (list :id "r" :slot 0 :to '(400 . 100) :hop 1.0)))
         (neomoon-wisp-screen--seen old) (moved nil))
    (cl-letf (((symbol-function 'neomoon-wisp-screen--look) (lambda () new))
              ((symbol-function 'neomoon-wisp--now) (lambda () 10.0))
              ((symbol-function 'neomoon-wisp--move) (lambda (&rest _) (setq moved t))))
      (neomoon-wisp-screen--follow)
      (should-not moved))))

(ert-deftest neomoon-wisp-screen-hooks-only-schedule-while-a-wisp-is-out ()
  (let ((scheduled 0) (neomoon-wisp-screen t))
    (cl-letf (((symbol-function 'neomoon-sched-after-idle) (lambda (&rest _) (cl-incf scheduled)))
              ((symbol-function 'neomoon-wisp-screen--look) (lambda () '(:size (1 . 1)))))
      (let ((neomoon-wisp--wisps nil) (neomoon-wisp-screen--seen '(:size (1 . 1))))
        (neomoon-wisp-screen--changed (selected-window) 1)
        (should (= scheduled 0))
        (should-not neomoon-wisp-screen--seen))
      (let ((neomoon-wisp--wisps '((:id "m"))) (neomoon-wisp-screen--seen nil))
        (neomoon-wisp-screen--changed)
        (should (= scheduled 0))                    ; the first look only remembers
        (should neomoon-wisp-screen--seen)
        (neomoon-wisp-screen--changed)
        (should (= scheduled 1))))))

(ert-deftest neomoon-wisp-screen-lines-counts-a-real-scroll ()
  (with-temp-buffer
    (dotimes (i 50) (insert (format "line %d\n" i)))
    (set-window-buffer (selected-window) (current-buffer))
    (let ((s10 (save-excursion (goto-char (point-min)) (forward-line 10) (point))))
      (should (= (neomoon-wisp-screen--lines (selected-window) 1 s10) 10))
      (should (= (neomoon-wisp-screen--lines (selected-window) s10 1) -10)))))

(provide 'neomoon-wisp-screen-test)
;;; neomoon-wisp-screen-test.el ends here
