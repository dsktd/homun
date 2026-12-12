;;; neomoon-gpu-fx-test.el --- ERT for the composed frame shader and region effects -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)
(require 'neomoon-region-fx)
(require 'neomoon-host nil t)           ; loaded before `neomoon-has' is stubbed
(defvar neomoon-neomacs-fx)             ; special, so the macro's `let' binds it dynamically

(defmacro neomoon-gpu-fx-test--with (cap &rest body)
  "Run BODY with a renderer stub allowing CAP uniforms; `installs', `removed' and `writes' collect."
  (declare (indent 1))
  `(let ((neomoon-neomacs-fx t) (neomoon-gpu-fx--requested nil) (neomoon-gpu-fx--included nil)
         (neomoon-gpu-fx--origin nil) (neomoon-gpu-fx--no-regions nil)
         (neomoon-region-fx--live (make-vector neomoon-region-fx-slots nil))
         (installs nil) (removed 0) (writes nil))
     (cl-letf (((symbol-function 'neomacs-frame-shader)
                (lambda (src &optional _lang inits)
                  (cond ((null src) (cl-incf removed))
                        ((> (length inits) ,cap) (error "too many uniforms: %d given" (length inits)))
                        (t (push (cons src inits) installs)))))
               ((symbol-function 'neomacs-frame-shader-set-uniform)
                (lambda (name value) (push (cons name value) writes)))
               ((symbol-function 'neomoon-has) (lambda (_) t))
               ((symbol-function 'display-graphic-p) (lambda (&rest _) t)))
       (unwind-protect (progn ,@body)
         (neomoon-sched-cancel 'region-fx-sweep)))))

(ert-deftest neomoon-region-fx-draws-and-frees-itself ()
  (neomoon-gpu-fx-test--with 40
    (let ((h (neomoon-region-fx-add 'glow '(10 20 100 30) [1.0 0.0 0.0] :duration 0.5 :strength 0.4)))
      (should h)
      (should (= (length installs) 1))
      (should (string-search "c = layer_regions(p, c);" (car (car installs))))
      (should (= (length (cdr (car installs))) 28))
      (should (equal (cdr (assq 'ra0 writes)) [10 20 100 30]))
      (should (= (aref (cdr (assq 'rb0 writes)) 3) 0.4))
      ;; the second effect takes the next slot, no reinstall
      (should (neomoon-region-fx-add 'pulse '(0 0 5 5) [0.0 1.0 0.0]))
      (should (= (length installs) 1))
      (should (assq 'ra1 writes))
      ;; once both have ended the sweep clears the slots and removes the shader
      (dolist (e (neomoon-region-fx--live-list)) (plist-put e :end (- (float-time) 5)))
      (neomoon-region-fx--sweep)
      (should (= removed 1))
      (should-not neomoon-gpu-fx--origin))))

(ert-deftest neomoon-region-fx-hold-ends-on-release ()
  (neomoon-gpu-fx-test--with 40
    (let ((h (neomoon-region-fx-add 'hold '(0 0 50 50) [0.1 0.1 0.1] :strength 0.5)))
      (should (> (plist-get h :end) (+ (float-time) 1000)))
      (neomoon-region-fx-release h)
      (should (<= (plist-get h :end) (float-time)))
      (neomoon-region-fx--sweep)
      (should (neomoon-region-fx--live-list))
      (plist-put h :end (- (float-time) 5))
      (neomoon-region-fx--sweep)
      (should-not (neomoon-region-fx--live-list)))))

(ert-deftest neomoon-region-fx-nil-when-the-renderer-allows-8-uniforms ()
  (neomoon-gpu-fx-test--with 8
    (should-not (neomoon-region-fx-add 'glow '(0 0 10 10) [1.0 1.0 1.0]))
    (should-not (neomoon-gpu-fx-regions-p))
    (should-not (neomoon-region-fx-available-p))
    (should-not neomoon-gpu-fx--requested)
    ;; the wisps alone still install, with 8 uniforms
    (should (neomoon-gpu-fx-start 'wisp "fn layer_wisp(p: vec2<f32>, base: vec4<f32>) -> vec4<f32> { return base; }"
                                  (cl-loop for i below 8 collect (cons (intern (format "w%d" i)) [0 0 0 0]))))
    (should (= (length (cdr (car installs))) 8))))

(ert-deftest neomoon-gpu-fx-wisp-brings-the-region-layer-and-a-late-wisp-rebases ()
  (neomoon-gpu-fx-test--with 40
    (let ((wisp "fn layer_wisp(p: vec2<f32>, base: vec4<f32>) -> vec4<f32> { return base; }")
          (winit (list (cons 'w0 [0 0 0 0]))))
      ;; a region effect alone, then a wisp: one reinstall, the effect written again
      (neomoon-region-fx-add 'glow '(1 2 3 4) [1.0 1.0 1.0] :duration 5)
      (setq writes nil)
      (should (neomoon-gpu-fx-start 'wisp wisp winit))
      (should (= (length installs) 2))
      (should (string-search "layer_wisp(p, c)" (car (car installs))))
      (should (assq 'ra0 writes))
      ;; the layers are composed bottom first
      (should (< (string-search "layer_regions(p, c)" (car (car installs)))
                 (string-search "layer_wisp(p, c)" (car (car installs)))))
      ;; the wisp going leaves the shader to the effect, and the effect going removes it
      (neomoon-gpu-fx-stop 'wisp)
      (should (= removed 0))
      (neomoon-gpu-fx-stop 'regions)
      (should (= removed 1)))))

(ert-deftest neomoon-gpu-fx-refused-regions-are-reported-and-retry-reports-or-fits ()
  (let ((neomoon-gpu-fx--layers nil) (reports nil)
        (wisp "fn layer_wisp(p: vec2<f32>, base: vec4<f32>) -> vec4<f32> { return base; }"))
    (cl-letf (((symbol-function 'claude-errwatch-record)
               (lambda (&rest args) (push args reports))))
      (neomoon-gpu-fx-define 'regions "fn layer_regions(p: vec2<f32>, base: vec4<f32>) -> vec4<f32> { return base; }"
                             (cl-loop for i below 32 collect (cons (intern (format "r%d" i)) [0 0 0 0])))
      (neomoon-gpu-fx-test--with 8
        (should (neomoon-gpu-fx-start 'wisp wisp (list (cons 'w0 [0 0 0 0]))))
        (should neomoon-gpu-fx--no-regions)
        (should (= (length reports) 1))
        (should (string-search "too many uniforms" (format "%S" (car reports))))
        (should (string-search "regions" (format "%S" (car reports))))
        ;; still refused: the error text comes back, the flag stays, one more report
        (should (stringp (neomoon-gpu-fx-retry)))
        (should (string-search "too many uniforms" (neomoon-gpu-fx-retry)))
        (should neomoon-gpu-fx--no-regions)
        (should (= (length reports) 3)))
      (neomoon-gpu-fx-test--with 40
        (setq neomoon-gpu-fx--requested '(wisp) neomoon-gpu-fx--no-regions t)
        (should (memq 'regions (neomoon-gpu-fx-retry)))
        (should-not neomoon-gpu-fx--no-regions)))))

(ert-deftest neomoon-gpu-fx-regions-wisp-label-fit-40-uniforms ()
  (neomoon-gpu-fx-test--with 40
    (require 'neomoon-wisp-label)
    (let ((neomoon-gpu-fx--layers (copy-tree neomoon-gpu-fx--layers)))
      (neomoon-wisp-label-define)
      (neomoon-gpu-fx-define 'wisp "" (cl-loop for i below 8 collect (cons (intern (format "w%d" i)) [0 0 0 0])))
      (should (<= (length (cdr (neomoon-gpu-fx--compose '(regions wisp label)))) 40)))))

(ert-deftest neomoon-gpu-fx-a-reloaded-layer-replaces-the-running-shader ()
  "A layer asked again with new source (a live reload) installs again; the same source does not."
  (neomoon-gpu-fx-test--with 40
    (let ((neomoon-gpu-fx--layers (copy-tree neomoon-gpu-fx--layers)))
      (should (neomoon-gpu-fx-start 'swarm "fn layer_swarm(p: vec2<f32>, c: vec4<f32>) -> vec4<f32> { return c; }" nil))
      (should (= (length installs) 1))
      (should (neomoon-gpu-fx-start 'swarm "fn layer_swarm(p: vec2<f32>, c: vec4<f32>) -> vec4<f32> { return c; }" nil))
      (should (= (length installs) 1))
      (should (neomoon-gpu-fx-start 'swarm "fn layer_swarm(p: vec2<f32>, c: vec4<f32>) -> vec4<f32> { return c * 0.5; }" nil))
      (should (= (length installs) 2))
      (should (string-search "c * 0.5" (car (car installs)))))))

(ert-deftest neomoon-gpu-fx-over-budget-drops-the-label-only ()
  (neomoon-gpu-fx-test--with 40
    (let ((neomoon-gpu-fx--layers nil) (neomoon-gpu-fx--no-label nil))
      (neomoon-gpu-fx-define 'label "" (cl-loop for i below 12 collect (cons (intern (format "l%d" i)) [0 0 0 0])))
      (neomoon-gpu-fx-define 'regions "" (cl-loop for i below 32 collect (cons (intern (format "r%d" i)) [0 0 0 0])))
      (neomoon-gpu-fx-start 'wisp "" (cl-loop for i below 8 collect (cons (intern (format "w%d" i)) [0 0 0 0])))
      (should (equal (sort (copy-sequence neomoon-gpu-fx--included) #'string<) '(regions wisp))))))

(provide 'neomoon-gpu-fx-test)
;;; neomoon-gpu-fx-test.el ends here
