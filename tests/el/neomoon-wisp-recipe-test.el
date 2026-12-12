;;; neomoon-wisp-recipe-test.el --- ERT for the wisp recipe language -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -L container/emacs/apps -l tests/el/neomoon-wisp-recipe-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'cl-lib)
(require 'neomoon-wisp)
(setq neomoon-wisp-cause-log-file nil)  ; tests never write the real behaviour log
(require 'neomoon-wisp-recipe)

(defun neomoon-wisp-recipe-test--bad (obj)
  (should-error (neomoon-wisp-recipe-check obj) :type 'neomoon-wisp-recipe-invalid))

(ert-deftest neomoon-wisp-recipe-check-fills-defaults ()
  (let ((r (neomoon-wisp-recipe-check '(:name "x" :do (:move "hover" :s 5)))))
    (should (equal (plist-get r :name) "x"))
    (should (= (plist-get r :max) 120))
    (should (equal (plist-get r :do) '(:move "hover" :s 5 :bob 6)))))

(ert-deftest neomoon-wisp-recipe-check-accepts-json ()
  (let ((r (neomoon-wisp-recipe-from-json
            "```json\n{\"name\":\"j\",\"when\":[{\"on\":\"idle\",\"s\":60}],\"do\":{\"move\":\"seq\",\"steps\":[{\"move\":\"fly-to\",\"to\":{\"at\":\"corner\",\"c\":\"tl\"}},{\"move\":\"sleep\",\"s\":10}]}}\n```")))
    (should (equal (plist-get r :when) '((:on "idle" :s 60))))
    (should (equal (plist-get (cadr (plist-get (plist-get r :do) :steps)) :s) 10))))

(ert-deftest neomoon-wisp-recipe-check-rejects-everything-else ()
  (dolist (bad '(nil 3 "x" (:do) (:name "x") (:do (:move "hover") :extra 1)
                 (:do (:move "teleport")) (:do (:move "hover" :s 0)) (:do (:move "hover" :s 121))
                 (:do (:move "hover" :s "3")) (:do (:move "hover" :s 3 :s 4))
                 (:do (:move "hover" :wat 1)) (:do (:move "dart" :px 1.0e+INF))
                 (:do (:move "fly-to")) (:do (:move "fly-to" :to (:at "moon")))
                 (:do (:move "fly-to" :to (:at "window" :n 9))) (:do (:move "fly-to" :to (:at "corner" :c "mid")))
                 (:do (:move "loop" :n 0 :do (:move "wait"))) (:do (:move "loop" :n 2))
                 (:do (:move "seq" :steps nil)) (:do (:move "choose" :options ((:w 0 :do (:move "wait")))))
                 (:do (:move "wait") :when ((:on "sundial"))) (:do (:move "wait") :when ((:on "idle" :s 1)))
                 (:do (:move "wait") :name "Bad Name") (:do (:move "wait") :max 9999)
                 (:do (:move "wait") :for "everyone") (:do (:move tint :hue 0))
                 (:do ((:move "wait")))))
    (neomoon-wisp-recipe-test--bad bad))
  (should-error (neomoon-wisp-recipe-from-json "(delete-file \"/\")") :type 'neomoon-wisp-recipe-invalid)
  (should-error (neomoon-wisp-recipe-from-json "{\"do\":null}") :type 'neomoon-wisp-recipe-invalid)
  (should-error (neomoon-wisp-recipe-from-json "{\"do\":{\"move\":\"wait\"}} trailing") :type 'neomoon-wisp-recipe-invalid))

(ert-deftest neomoon-wisp-recipe-check-bounds-size-and-depth ()
  (let ((deep '(:move "wait")))
    (dotimes (_ 8) (setq deep (list :move "loop" :n 2 :do deep)))
    (neomoon-wisp-recipe-test--bad (list :do deep)))
  (neomoon-wisp-recipe-test--bad (list :do (list :move "seq" :steps (make-list 16 '(:move "seq" :steps ((:move "wait") (:move "wait") (:move "wait") (:move "wait") (:move "wait"))))))))

(ert-deftest neomoon-wisp-recipe-presets-all-validate ()
  (should (>= (length neomoon-wisp-presets) 11))
  (let ((names nil))
    (dolist (raw neomoon-wisp-presets)
      (let ((r (neomoon-wisp-recipe-check raw)))
        (should-not (member (plist-get r :name) names))
        (push (plist-get r :name) names)))
    (dolist (n '("firefly" "will-o-the-wisp" "sein" "curious-reader" "shy" "sleepy" "busy-worker"
                 "celebrator" "worried" "soot-jitter" "playful-loop"))
      (should (member n names)))))

(ert-deftest neomoon-wisp-recipe-user-file-goes-through-the-validator ()
  (let* ((file (make-temp-file "wisp-recipes" nil ".eld"))
         (neomoon-wisp-recipe-user-file file) (neomoon-wisp-recipe--table nil))
    (unwind-protect
        (progn
          (with-temp-file file
            (prin1 '((:name "mine" :do (:move "dart" :px 50)) (:name "evil" :do (:move "system")) (:do (:move "wait" :s 99999)))
                   (current-buffer)))
          (neomoon-wisp-recipe-load)
          (should (neomoon-wisp-recipe-get "mine"))
          (should-not (neomoon-wisp-recipe-get "evil"))
          (should (neomoon-wisp-recipe-get "firefly"))
          (with-temp-file file (insert "#.(delete-file \"/\")"))
          (neomoon-wisp-recipe-load)
          (should (neomoon-wisp-recipe-get "firefly")))
      (delete-file file)
      (setq neomoon-wisp-recipe--table nil))))

(ert-deftest neomoon-wisp-recipe-resolve-names-or-json ()
  (should (equal (plist-get (neomoon-wisp-recipe-resolve "shy") :name) "shy"))
  (should (equal (plist-get (neomoon-wisp-recipe-resolve "{\"do\":{\"move\":\"wait\"}}") :name) "adhoc"))
  (should-error (neomoon-wisp-recipe-resolve "nonesuch") :type 'neomoon-wisp-recipe-invalid))

(defmacro neomoon-wisp-recipe-test--driven (moves &rest body)
  "Run BODY with the wisp moves stubbed; MOVES collects (TO MV) newest first."
  (declare (indent 1))
  `(cl-letf (((symbol-function 'neomoon-wisp--frame-size) (lambda () '(1000 . 800)))
             ((symbol-function 'neomoon-wisp--move)
              (lambda (w to &optional mv) (push (list to mv) ,moves) (plist-put w :to to)))
             ((symbol-function 'neomoon-wisp--push-b) #'ignore)
             ((symbol-function 'neomoon-wisp--now) (lambda () 1.0))
             ((symbol-function 'neomoon-wisp--pointer) (lambda () '(110 . 100)))
             ((symbol-function 'neomoon-wisp--roam-start) #'ignore)
             ((symbol-function 'neomoon-sched-every) #'ignore)
             ((symbol-function 'neomoon-sched-cancel) #'ignore))
     ,@body))

(ert-deftest neomoon-wisp-recipe-run-and-stop-note-their-causes ()
  (let ((w (list :id "manager" :to '(100 . 100) :seen 0 :rgb [0.5 0.5 0.5]))
        (r (neomoon-wisp-recipe-check '(:name "celebrator" :do (:move "wait" :s 5)))))
    (neomoon-wisp-recipe-test--driven moves
      (let ((neomoon-wisp--wisps (list w)))
        (neomoon-wisp-recipe-run w r 'reflex "agent ended ok")
        (should (equal (plist-get w :cause) '(reflex . "celebrator: agent ended ok")))
        (neomoon-wisp-recipe-run w r 'persona "shy today")
        (should (equal (plist-get w :cause) '(haiku . "celebrator: shy today")))
        (neomoon-wisp-recipe-stop w)
        (should (equal (plist-get w :cause) '(recipe . "celebrator: ended")))))))

(ert-deftest neomoon-wisp-recipe-steps-sequence-in-time ()
  (let ((w (list :id "manager" :to '(100 . 100) :seen 0 :rgb [0.5 0.5 0.5])) moves
        (r (neomoon-wisp-recipe-check
            '(:name "t" :do (:move "seq" :steps ((:move "fly-to" :to (:at "corner" :c "br"))
                                                 (:move "wait" :s 5) (:move "dart" :px 50)))))))
    (neomoon-wisp-recipe-test--driven moves
      (let ((neomoon-wisp--wisps (list w)))
        (neomoon-wisp-recipe-run w r)
        (let ((t0 (plist-get (plist-get w :persona) :wake)))
          (should (equal (car moves) '((930 . 730) 2)))
          (should (= (length moves) 1))
          (neomoon-wisp-recipe--advance w (+ t0 0.1))      ; still in the flight
          (should (= (length moves) 1))
          (neomoon-wisp-recipe--advance w (+ t0 5.0))      ; the flight is over, the wait runs
          (should (= (length moves) 1))
          (neomoon-wisp-recipe--advance w (+ t0 11.0))     ; the wait is over: the dart
          (should (= (length moves) 2))
          (should (plist-get w :persona))
          (neomoon-wisp-recipe--advance w (+ t0 99))       ; past :max, the recipe ends
          (should-not (plist-get w :persona))
          (should (equal (plist-get w :last-recipe) "t")))))))

(ert-deftest neomoon-wisp-recipe-loop-and-choose ()
  (let ((w (list :id "a" :to '(500 . 400) :seen 0 :rgb [0.5 0.5 0.5])) moves)
    (neomoon-wisp-recipe-test--driven moves
      (let ((neomoon-wisp--wisps (list w)))
        (neomoon-wisp-recipe-run w (neomoon-wisp-recipe-check '(:do (:move "loop" :n 3 :do (:move "dart" :px 30)))))
        (let ((now (plist-get (plist-get w :persona) :wake)))
          (dotimes (i 4) (neomoon-wisp-recipe--advance w (+ now (* 1.0 (1+ i)))))
          (should (= (length moves) 3))
          (should-not (plist-get w :persona))))
      (setq moves nil)
      (cl-letf (((symbol-function 'random) (lambda (&rest _) 5)))   ; weight 1 of 1 + 9: the second option
        (neomoon-wisp-recipe-run w (neomoon-wisp-recipe-check
                                    '(:do (:move "choose" :options ((:w 1 :do (:move "dart" :px 30))
                                                                    (:w 9 :do (:move "fly-to" :to (:at "corner" :c "tl"))))))))
        (should (equal (car moves) '((70 . 70) 2)))))))

(ert-deftest neomoon-wisp-recipe-tint-pulse-and-restore ()
  (let ((w (list :id "a" :to '(500 . 400) :seen 0 :rgb [1.0 0.0 0.0])) moves)
    (neomoon-wisp-recipe-test--driven moves
      (let ((neomoon-wisp--wisps (list w)))
        (neomoon-wisp-recipe-run w (neomoon-wisp-recipe-check
                                    '(:do (:move "seq" :steps ((:move "tint" :hue 60) (:move "pulse" :pattern "double")
                                                               (:move "wait" :s 2))))))
        (should-not (equal (plist-get w :rgb) [1.0 0.0 0.0]))
        (let ((now (plist-get (plist-get w :persona) :wake)))
          (neomoon-wisp-recipe--advance w (+ now 0.1))
          (should (eql (plist-get w :pulse) 1.0))
          (neomoon-wisp-recipe-stop w)
          (should (equal (plist-get w :rgb) [1.0 0.0 0.0]))
          (should-not (plist-get w :persona)))))))

(ert-deftest neomoon-wisp-recipe-continuous-behaviours-use-the-pointer ()
  (let ((w (list :id "a" :to '(500 . 400) :seen 0 :rgb [0.5 0.5 0.5])) moves)
    (neomoon-wisp-recipe-test--driven moves
      (let ((neomoon-wisp--wisps (list w)))
        (neomoon-wisp-recipe-run w (neomoon-wisp-recipe-check '(:do (:move "flee-pointer" :px 200 :s 30))))
        (cl-letf (((symbol-function 'neomoon-wisp--pointer) (lambda () '(510 . 400))))
          (neomoon-wisp-recipe--advance w (+ (float-time) 1)))
        (should (> (neomoon-wisp--gap '(510 . 400) (car (car moves))) 200))
        (neomoon-wisp-recipe-stop w)
        (setq moves nil)
        (plist-put w :to '(100 . 100))
        (cl-letf (((symbol-function 'neomoon-wisp--pointer) (lambda () '(600 . 100))))
          (neomoon-wisp-recipe-run w (neomoon-wisp-recipe-check '(:do (:move "approach-pointer" :px 50 :s 30))))
          (neomoon-wisp-recipe--advance w (+ (float-time) 1))
          (should (< (neomoon-wisp--gap '(600 . 100) (car (car moves))) 60)))))))

(ert-deftest neomoon-wisp-recipe-fire-honours-reflexes-prio-and-cooldown ()
  (let ((w (list :id "manager" :to '(100 . 100) :seen 0 :rgb [0.5 0.5 0.5])) moves
        (neomoon-wisp-recipe-reflexes '("celebrator" "worried"))
        (neomoon-wisp-recipe--fired (make-hash-table :test 'equal)))
    (neomoon-wisp-recipe-test--driven moves
      (let ((neomoon-wisp--wisps (list w)))
        (neomoon-wisp-recipe-fire "agent-end" "manager")
        (should (equal (plist-get (plist-get (plist-get w :persona) :recipe) :name) "celebrator"))
        (neomoon-wisp-recipe-fire "error")            ; prio 4 beats prio 3
        (should (equal (plist-get (plist-get (plist-get w :persona) :recipe) :name) "worried"))
        (neomoon-wisp-recipe-fire "agent-end" "manager") ; prio 3 does not interrupt prio 4
        (should (equal (plist-get (plist-get (plist-get w :persona) :recipe) :name) "worried"))
        (neomoon-wisp-recipe-stop w)
        (neomoon-wisp-recipe-fire "error")            ; cooldown
        (should-not (plist-get w :persona))
        (let ((neomoon-wisp-recipe-reflexes nil))
          (clrhash neomoon-wisp-recipe--fired)
          (neomoon-wisp-recipe-fire "error")
          (should-not (plist-get w :persona)))))))

(ert-deftest neomoon-wisp-recipe-state-triggers ()
  (let ((w (list :id "a" :to '(100 . 100) :seen 0 :last-recipe "shy")))
    (cl-letf (((symbol-function 'neomoon-wisp--pointer) (lambda () '(110 . 100))))
      (should (neomoon-wisp-recipe--state-holds-p '(:on "idle" :s 30) w 100.0))
      (should-not (neomoon-wisp-recipe--state-holds-p '(:on "idle" :s 300) w 100.0))
      (should (neomoon-wisp-recipe--state-holds-p '(:on "pointer-near" :px 50) w 0.0))
      (should-not (neomoon-wisp-recipe--state-holds-p '(:on "pointer-far" :px 50) w 0.0))
      (should (neomoon-wisp-recipe--state-holds-p '(:on "mood" :is "shy") w 0.0))
      (should-not (neomoon-wisp-recipe--state-holds-p '(:on "mood" :is "sleepy") w 0.0)))))

(provide 'neomoon-wisp-recipe-test)
;;; neomoon-wisp-recipe-test.el ends here
