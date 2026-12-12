;;; nm-fx-test.el --- the effect layers, marks and the transcript's bindings -*- lexical-binding: t -*-

;; The renderer is stubbed: the tests record what would reach the shader.  An
;; idle frame has no shader and no timer (P8, P9).

(require 'ert)
(require 'nm-fx)

(defvar nm-fx-test--shader nil "The last shader source installed, or `off'.")
(defvar nm-fx-test--written nil "Uniform writes, newest first.")

(defmacro nm-fx-test--with (&rest body)
  "Run BODY with a stubbed renderer and fresh effect state."
  `(let ((nm-fx--on nil) (nm-fx--subs nil) (nm-fx--origin nil) (nm-fx--refused nil)
         (nm-fx--sent (make-hash-table :test #'eq)) (nm-fx--marks nil)
         (nm-sched--pending (make-hash-table :test #'equal))
         (nm-fx-test--shader nil) (nm-fx-test--written nil))
     (cl-letf (((symbol-function 'nm-fx-available-p) (lambda () t))
               ((symbol-function 'neomacs-frame-shader)
                (lambda (src &rest _) (setq nm-fx-test--shader (or src 'off)) 1.0))
               ((symbol-function 'neomacs-frame-shader-set-uniform)
                (lambda (n v) (push (cons n v) nm-fx-test--written))))
       ,@body)))

(ert-deftest nm-fx-installs-while-an-effect-is-on-and-removes-after-the-last ()
  (nm-fx-test--with
   (should (nm-fx-mark 'l 'led '(1 2 3 4) [1.0 1.0 1.0]))
   (should (stringp nm-fx-test--shader))
   (should (string-match-p "layer_marks" nm-fx-test--shader))
   (nm-fx-unmark 'l)
   (should (eq nm-fx-test--shader 'off))
   (should-not nm-fx--origin)))

(ert-deftest nm-fx-writes-only-the-uniforms-that-changed ()
  (nm-fx-test--with
   (nm-fx-mark 'a 'led '(1 2 3 4) (nm-fx-rgb 'accent))
   (let ((n (length nm-fx-test--written)))
     (should (> n 0))
     (nm-fx-update 'marks)
     (should (= n (length nm-fx-test--written))))))

(ert-deftest nm-fx-a-one-shot-frees-its-slot-with-one-job-and-the-shader-goes ()
  (nm-fx-test--with
   (let ((timers (length timer-list)))
     (nm-fx-mark 'g 'glow '(1 2 3 4) (nm-fx-rgb 'warn) :duration 0.0)
     (should (= 1 (hash-table-count nm-sched--pending)))
     (setf (alist-get 'g nm-fx--marks nil nil #'equal)
           (plist-put (alist-get 'g nm-fx--marks nil nil #'equal) :end (- (float-time) 5)))
     (nm-fx--sweep)
     (should-not nm-fx--marks)
     (should (eq nm-fx-test--shader 'off))
     (nm-sched-cancel 'nm-fx-sweep)
     (should (= 0 (hash-table-count nm-sched--pending)))
     (should (= timers (length timer-list))))))

(ert-deftest nm-fx-a-persistent-mark-arms-no-job ()
  (nm-fx-test--with
   (let ((timers (length timer-list)) (idle (length timer-idle-list)))
     (nm-fx-mark 'c 'caret '(1 2 3 4) (nm-fx-rgb 'accent))
     (nm-fx-mark 's 'spin '(1 2 3 4) (nm-fx-rgb 'accent))
     (should (= 0 (hash-table-count nm-sched--pending)))
     (should (= timers (length timer-list)))
     (should (= idle (length timer-idle-list))))))

(ert-deftest nm-fx-slots-are-limited-and-the-text-stands-alone ()
  (nm-fx-test--with
   (dotimes (i nm-fx-slots) (should (nm-fx-mark i 'led '(1 2 3 4) [1.0 1.0 1.0])))
   (should-not (nm-fx-mark 'extra 'led '(1 2 3 4) [1.0 1.0 1.0]))))

(ert-deftest nm-fx-a-refused-shader-turns-effects-off-once ()
  (nm-fx-test--with
   (cl-letf (((symbol-function 'neomacs-frame-shader) (lambda (&rest _) (error "no uniforms")))
             ((symbol-function 'display-warning) #'ignore))
     (should-not (nm-fx-on 'marks))
     (should-not (nm-fx-mark 'x 'led '(1 2 3 4) [1.0 1.0 1.0]))
     (should (memq 'marks nm-fx--refused)))))

(ert-deftest nm-fx-transcript-wants-a-caret-a-spinner-and-an-led-while-running ()
  (nm-fx-test--with
   (let ((nm-state--docs (make-hash-table :test #'equal)) (nm-state--dirty nil)
         (nm-state--subs nil) (nm-view--live nil) (nm-fx--asked (make-hash-table :test #'equal)))
     (nm-state-load "session/r"
                    '((session (state . "running")) (turns ((id . "t") (state . "running")))
                      (permissions ((id . "p") (state . "asked")))
                      (blocks ((id . "m1") (turn . "t") (type . "text") (state . "open") (text . "Hi"))
                              ((id . "m2") (turn . "t") (type . "tool_use") (tool . "Bash") (use_id . "u")
                               (state . "closed")))))
     (let ((buf (nm-transcript-open "r")))
       (unwind-protect
           (with-current-buffer buf
             (let ((want (nm-fx--transcript buf)))
               (should (equal (mapcar #'car want) '((caret "r") (spin "m2") (led "r"))))
               (should (equal (mapcar #'cadr want) '(caret spin led)))
               (should (assoc '(ask "r") nm-fx--marks))
               (nm-state-load "session/r" '((session (state . "idle"))))
               (should-not (nm-fx--transcript buf))))
         (kill-buffer buf))))))

(ert-deftest nm-fx-writes-changed-uniforms-in-one-update-when-the-build-has-it ()
  (nm-fx-test--with
   (let ((updates nil))
     (cl-letf (((symbol-function 'neomacs-frame-shader-set-uniforms)
                (lambda (alist) (push (mapcar #'car alist) updates))))
       (nm-fx--write '((u1 . [1 2 3 4]) (u2 . [0 0 0 0])))
       (nm-fx--write '((u1 . [1 2 3 4]) (u2 . [5 5 5 5]))))
     (should (equal (nreverse updates) '((u1 u2) (u2))))
     (should-not nm-fx-test--written))))

(ert-deftest nm-fx-writes-per-uniform-on-an-older-build ()
  (nm-fx-test--with
   (cl-letf (((symbol-function 'neomacs-frame-shader-set-uniforms) nil))
     (nm-fx--write '((u1 . [1 2 3 4]) (u2 . [0 0 0 0])))
     (should (equal (mapcar #'car (reverse nm-fx-test--written)) '(u1 u2))))))

(ert-deftest nm-fx-a-refused-shader-degrades-quietly-and-once ()
  (nm-fx-test--with
   (let ((warned 0) (reports nil))
     (cl-letf (((symbol-function 'display-warning) (lambda (&rest _) (cl-incf warned)))
               ((symbol-function 'nm-heal-report) (lambda (&rest a) (push a reports)))
               ((symbol-function 'neomacs-frame-shader)
                (lambda (&rest _) (error "too many uniforms: 12 given, 8 slots available"))))
       (should-not (nm-fx-mark 'a 'led '(1 2 3 4) [1.0 1.0 1.0]))
       (should-not (nm-fx-mark 'b 'led '(1 2 3 4) [1.0 1.0 1.0]))
       (should-not nm-fx--on)
       (should-not nm-fx--marks)
       (should (= 0 warned))
       (should (= 1 (length reports)))
       (should (string-match-p "refused" (nth 2 (car reports))))))))

(ert-deftest nm-fx-a-lost-shader-stops-the-uniform-writes ()
  (nm-fx-test--with
   (let ((warned 0) (reports nil) (tries 0))
     (cl-letf (((symbol-function 'display-warning) (lambda (&rest _) (cl-incf warned)))
               ((symbol-function 'nm-heal-report) (lambda (&rest a) (push a reports)))
               ((symbol-function 'neomacs-frame-shader-set-uniform)
                (lambda (&rest _) (cl-incf tries) (error "no frame shader installed"))))
       (nm-fx-mark 'a 'led '(1 2 3 4) [1.0 1.0 1.0])
       (let ((n tries))
         (should (> n 0))
         (nm-fx-update 'marks)
         (nm-fx-mark 'b 'led '(1 2 3 4) [1.0 1.0 1.0])
         (should (= n tries)))
       (should (= 0 warned))
       (should (= 1 (length reports)))))))

(ert-deftest nm-fx-reduced-motion-skips-one-shots-and-keeps-leds ()
  (nm-fx-test--with
   (let ((nm-reduced-motion t))
     (should-not (nm-fx-mark 'g 'glow '(1 2 3 4) [1.0 1.0 1.0] :duration 1))
     (should (nm-fx-mark 'l 'led '(1 2 3 4) [1.0 1.0 1.0]))
     (should (equal (mapcar #'car nm-fx--marks) '(l))))))

(ert-deftest nm-fx-rgb-takes-any-colour-without-error ()
  (should (= 3 (length (nm-fx-rgb 'bad))))
  (should (= 3 (length (nm-fx-rgb 'no-such-role))))
  (should (= 3 (length (nm-fx-rgb "not a colour"))))
  (should (equal (nm-fx-rgb "#ffffff") [1.0 1.0 1.0])))

(provide 'nm-fx-test)
;;; nm-fx-test.el ends here
