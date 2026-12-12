;;; neomoon-wisp-label-test.el --- ERT for the wisp's shader label -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)
(require 'neomoon-wisp-label)
(setq neomoon-wisp-cause-log-file nil)

(ert-deftest neomoon-wisp-label-pack-four-codes-a-float ()
  (let ((v (neomoon-wisp-label--pack "AB1 ")))
    (should (= (length v) 4))
    ;; A is code 1, B 2, 1 is 28 (27 + 1), space 0; first character in the low bits
    (should (= (aref v 0) (float (+ 1 (ash 2 6) (ash 28 12)))))
    (should (= (aref v 1) 0.0))
    (should (< (seq-max v) 16777216.0))))

(ert-deftest neomoon-wisp-label-pack-upcases-cuts-and-maps-unknowns ()
  (let ((a (neomoon-wisp-label--pack "cinder"))
        (b (neomoon-wisp-label--pack "CINDER"))
        (q (neomoon-wisp-label--pack "~")))
    (should (equal a b))
    (should (= (aref q 0) (float (neomoon-wisp-label--code ??))))
    (should (equal (neomoon-wisp-label--short "a very long wisp name indeed") "A VERY LONG WIS."))
    (should (= (length (neomoon-wisp-label--short "a very long wisp name indeed")) 16))))

(ert-deftest neomoon-wisp-label-font-is-complete-and-fits-6-bits ()
  (should (< (length neomoon-wisp-label--font) 64))
  (dolist (g neomoon-wisp-label--font)
    (should (= (length (cdr g)) 7))
    (dolist (r (cdr g)) (should (< -1 r 32))))
  (should (string-match-p "array<vec2<u32>, [0-9]+>" (neomoon-wisp-label--wgsl-font))))

(ert-deftest neomoon-wisp-label-lines-say-who-and-what ()
  (let ((lines (neomoon-wisp-label--lines (list :id "a1" :slot 1 :mv 3 :agent t))))
    (should (equal lines '("A1" "WORKING")))))

(defmacro neomoon-wisp-label-test--with (writes &rest body)
  (declare (indent 1))
  `(let ((neomoon-wisp--origin (- (float-time) 10.0)) (neomoon-gpu-fx--included '(wisp label))
         (neomoon-wisp-label--state nil) (,writes nil)
         (neomoon-wisp--wisps (list (list :id "a1" :slot 1 :mv 3 :agent t))))
     (cl-letf (((symbol-function 'neomacs-frame-shader-set-uniform)
                (lambda (n v) (push (cons n v) ,writes))))
       ,@body)))

(ert-deftest neomoon-wisp-label-right-click-shows-then-second-click-talks ()
  (neomoon-wisp-label-test--with writes
    (let (talked)
      (cl-letf (((symbol-function 'neomoon-wisp--under-pointer) (lambda () "a1")))
        (let ((neomoon-wisp-talk-functions (list (lambda (id) (push id talked)))))
          ;; first click: label starts (3 uniform writes), no talk
          (should (neomoon-wisp-talk-at-pointer))
          (should-not talked)
          (should (= (length writes) 3))
          (should (equal (aref (cdr (assq 'label0 writes)) 0) 1))
          ;; second click while it shows: talk opens and the label ends (one write)
          (should (neomoon-wisp-talk-at-pointer))
          (should (equal talked '("a1")))
          (should (= (length writes) 4))
          (should (= (aref (cdr (assq 'label0 writes)) 0) -1))
          ;; nothing showing again: the next click shows the label once more
          (neomoon-wisp-talk-at-pointer)
          (should (= (length writes) 7)))))))

(ert-deftest neomoon-wisp-label-after-fade-a-click-shows-again-and-no-writes-between ()
  (neomoon-wisp-label-test--with writes
    (neomoon-wisp-label-show "a1")
    (let ((n (length writes)))
      (should (neomoon-wisp-label-showing-p "a1"))
      (setcdr neomoon-wisp-label--state (- (neomoon-wisp--now) 1.0))
      (should-not (neomoon-wisp-label-showing-p "a1"))
      (should (= (length writes) n)))))

(ert-deftest neomoon-wisp-label-without-the-layer-a-click-talks-at-once ()
  (neomoon-wisp-label-test--with writes
    (let ((neomoon-gpu-fx--included '(wisp)) talked)
      (cl-letf (((symbol-function 'neomoon-wisp--under-pointer) (lambda () "a1")))
        (let ((neomoon-wisp-talk-functions (list (lambda (id) (push id talked)))))
          (neomoon-wisp-talk-at-pointer)
          (should (equal talked '("a1")))
          (should-not writes))))))

(ert-deftest neomoon-wisp-label-layer-rides-with-the-wisp-only-when-regions-fit ()
  (let ((neomoon-gpu-fx--requested '(wisp)) (neomoon-gpu-fx--no-regions nil)
        (neomoon-gpu-fx--layers nil))
    (neomoon-gpu-fx-define 'label "fn layer_label() {}" nil)
    (should (memq 'label (neomoon-gpu-fx--wanted)))
    (let ((neomoon-gpu-fx--no-regions t))
      (should-not (memq 'label (neomoon-gpu-fx--wanted))))))

(ert-deftest neomoon-wisp-label-calls-only-defined-functions ()
  "Every function the label layer calls is a WGSL builtin, its own or the wisp layer's."
  (require 'neomoon-wisp)
  (let* ((label neomoon-wisp-label--shader-body)
         (wisp (car (neomoon-wisp--layer)))
         (builtin '("vec2" "vec3" "vec4" "f32" "i32" "u32" "array" "select" "clamp" "min" "max"
                    "floor" "abs" "length" "normalize" "mix" "smoothstep" "exp" "sin" "cos" "fract"
                    "distance" "dot" "pow" "sqrt" "step" "round" "sign" "bool"))
         (pos 0) missing)
    (while (string-match "\\_<\\([a-z_][a-z0-9_]*\\)(" label pos)
      (let ((name (match-string 1 label)))
        (setq pos (match-end 0))
        (unless (or (member name builtin) (string-prefix-p "u_" name)   ; uniform accessors
                    (string-match-p (concat "fn " name "(") label)
                    (string-match-p (concat "fn " name "(") wisp))
          (push name missing))))
    (should-not (delete-dups missing))))
