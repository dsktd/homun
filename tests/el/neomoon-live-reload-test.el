;;; neomoon-live-reload-test.el --- ERT for the sliced live reload -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -L container/emacs/widgetry -l tests/el/neomoon-live-reload-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'neomoon-live-reload)

(defmacro neomoon-live-reload-test--dir (spec &rest body)
  "Run BODY with (car SPEC) a temp dir holding the fixture FILES (cdr SPEC: (NAME . TEXT)...)."
  (declare (indent 1))
  `(let ((,(car spec) (file-name-as-directory (make-temp-file "live-reload-test" t))))
     (unwind-protect
         (progn
           (dolist (f (list ,@(cdr spec)))
             (let ((path (expand-file-name (car f) ,(car spec))))
               (make-directory (file-name-directory path) t)
               (with-temp-file path (insert (cdr f)))))
           ,@body)
       (delete-directory ,(car spec) t))))

(defun neomoon-live-reload-test--names (files) (mapcar #'file-name-nondirectory files))

(ert-deftest neomoon-live-reload-order-follows-requires ()
  (neomoon-live-reload-test--dir (dir '("a.el" . "(require 'c)\n(provide 'a)\n")
                                      '("b.el" . "(provide 'b)\n")
                                      '("c.el" . "(require 'b)\n(provide 'c)\n"))
    (should (equal (neomoon-live-reload-test--names
                    (neomoon-live-reload-order (mapcar (lambda (n) (expand-file-name n dir)) '("a.el" "b.el" "c.el"))
                                               dir #'ignore))
                   '("b.el" "c.el" "a.el")))))

(ert-deftest neomoon-live-reload-order-adds-rerun-files-only-when-loaded ()
  (neomoon-live-reload-test--dir (dir '("widgetry/widgetry-core.el" . "(provide 'widgetry-core)\n")
                                      '("widgetry/widgetry-gpu.el" . "(provide 'widgetry-gpu)\n")
                                      '("aaa.el" . "(provide 'aaa)\n"))
    (let ((core (list (expand-file-name "widgetry/widgetry-core.el" dir))))
      (should (equal (neomoon-live-reload-test--names (neomoon-live-reload-order core dir (lambda (_) t)))
                     '("widgetry-core.el" "widgetry-gpu.el")))
      (should (equal (neomoon-live-reload-test--names (neomoon-live-reload-order core dir #'ignore))
                     '("widgetry-core.el"))))
    ;; the table orders gpu after core even without a require, and a cycle still ends
    (let ((both (list (expand-file-name "widgetry/widgetry-gpu.el" dir)
                      (expand-file-name "widgetry/widgetry-core.el" dir))))
      (should (equal (neomoon-live-reload-test--names (neomoon-live-reload-order both dir #'ignore))
                     '("widgetry-core.el" "widgetry-gpu.el"))))))

(ert-deftest neomoon-live-reload-order-survives-a-cycle ()
  (neomoon-live-reload-test--dir (dir '("x.el" . "(require 'y)\n") '("y.el" . "(require 'x)\n"))
    (should (= 2 (length (neomoon-live-reload-order (list (expand-file-name "x.el" dir) (expand-file-name "y.el" dir))
                                                    dir #'ignore))))))

(ert-deftest neomoon-live-reload-wanted-pulls-in-required-changed-files ()
  (neomoon-live-reload-test--dir (dir '("a.el" . "(require 'b)\n(provide 'a)\n")
                                      '("b.el" . "(require 'c)\n(provide 'b)\n")
                                      '("c.el" . "(provide 'c)\n")
                                      '("phone.el" . "(provide 'phone)\n"))
    (let* ((all (mapcar (lambda (n) (expand-file-name n dir)) '("a.el" "b.el" "c.el" "phone.el")))
           (loaded (lambda (f) (eq f 'a)))
           (wanted (neomoon-live-reload-wanted all loaded)))
      ;; only a is loaded; b and c are new but required, phone is unused
      (should (equal (neomoon-live-reload-test--names wanted) '("a.el" "b.el" "c.el")))
      (should (equal (neomoon-live-reload-test--names (neomoon-live-reload-order wanted dir loaded))
                     '("c.el" "b.el" "a.el")))
      (should-not (neomoon-live-reload-wanted all #'ignore)))))

(ert-deftest neomoon-live-reload-requires-finds-nested-and-after-unreadable ()
  (neomoon-live-reload-test--dir (dir '("a.el" . "(defvar x #<bad>)\n(eval-when-compile (require 'p))\n(when t (require 'q nil t))\n(require 'r)\n"))
    (should (equal (sort (neomoon-live-reload--requires (expand-file-name "a.el" dir)) #'string<)
                   '(p q r)))))

(ert-deftest neomoon-live-reload-wanted-takes-sched-for-gc-reload ()
  ;; neomoon-sched is new, claude-gc is loaded and requires it after an unreadable form
  (neomoon-live-reload-test--dir (dir '("neomoon-sched.el" . "(provide 'neomoon-sched)\n")
                                      '("claude-gc.el" . "(defvar y #<bad>)\n(require 'neomoon-sched)\n(provide 'claude-gc)\n"))
    (let* ((all (mapcar (lambda (n) (expand-file-name n dir)) '("claude-gc.el" "neomoon-sched.el")))
           (wanted (neomoon-live-reload-wanted all (lambda (f) (eq f 'claude-gc)))))
      (should (equal (neomoon-live-reload-test--names (neomoon-live-reload-order wanted dir #'ignore))
                     '("neomoon-sched.el" "claude-gc.el"))))))

(ert-deftest neomoon-live-reload-source-dir-follows-a-link ()
  ;; The compiled directory holds links to the sources made at start-up; a file added
  ;; to the source directory since has no link, so FILES must resolve against the target.
  (neomoon-live-reload-test--dir (dir '("src/neomoon-paths.el" . "(provide 'neomoon-paths)\n")
                                      '("src/claude-new.el" . "(provide 'claude-new)\n"))
    (make-directory (expand-file-name "elc" dir))
    (make-symbolic-link (expand-file-name "src/neomoon-paths.el" dir)
                        (expand-file-name "elc/neomoon-paths.el" dir))
    (let ((src (neomoon-live-reload--source-dir (expand-file-name "elc/neomoon-paths.el" dir))))
      (should (equal (file-truename src) (file-truename (expand-file-name "src/" dir))))
      (should (file-regular-p (expand-file-name "claude-new.el" src)))
      (should-not (file-regular-p (expand-file-name "elc/claude-new.el" dir))))))

(ert-deftest neomoon-live-reload-resolves-files-in-subdirectories ()
  ;; FILES name "widgetry-slider.el" bare; a git diff names "widgetry/widgetry-slider.el".
  (neomoon-live-reload-test--dir (dir '("top.el" . "(provide 'top)\n")
                                      '("widgetry/widgetry-slider.el" . "(provide 'widgetry-slider)\n"))
    (let ((slider (expand-file-name "widgetry/widgetry-slider.el" dir)))
      (should (equal (neomoon-live-reload--resolve "widgetry-slider.el" dir) slider))
      (should (equal (neomoon-live-reload--resolve "widgetry/widgetry-slider.el" dir) slider))
      (should (equal (neomoon-live-reload--resolve "top.el" dir) (expand-file-name "top.el" dir)))
      (should (equal (neomoon-live-reload--resolve "gone.el" dir) (expand-file-name "gone.el" dir)))
      (let ((paths (mapcar (lambda (n) (neomoon-live-reload--resolve n dir))
                           '("widgetry-slider.el" "top.el"))))
        (should (equal (neomoon-live-reload-test--names
                        (neomoon-live-reload-wanted paths (lambda (f) (eq f 'widgetry-slider))))
                       '("widgetry-slider.el")))))))

(ert-deftest neomoon-live-reload-wanted-skips-unrequired-unloaded-files ()
  (neomoon-live-reload-test--dir (dir '("lib.el" . "(provide 'lib)\n") '("other.el" . "(provide 'other)\n"))
    (let ((all (mapcar (lambda (n) (expand-file-name n dir)) '("lib.el" "other.el"))))
      (should (equal (neomoon-live-reload-test--names
                      (neomoon-live-reload-wanted all (lambda (f) (eq f 'lib))))
                     '("lib.el"))))))

(defun neomoon-live-reload-test--run-slices (text)
  "Evaluate TEXT through the slicer, pumping timers; return (RUN . ERR)."
  (let ((buf (generate-new-buffer " *t*")) (run (neomoon-live-reload--run-make)) (err 'pending))
    (with-current-buffer buf (insert text) (goto-char (point-min)))
    (neomoon-live-reload--slices buf "/fixture.el" run (lambda (e) (setq err e)))
    (with-timeout (10 (error "Slices never finished"))
      (while (eq err 'pending) (accept-process-output nil 0.01)))
    (cons run err)))

(ert-deftest neomoon-live-reload-slices-yield-and-note-slow-forms ()
  (defvar neomoon-live-reload-test--n)
  (setq neomoon-live-reload-test--n 0)
  (let* ((neomoon-live-reload-slice 0.005) (neomoon-live-reload-slow 0.02)
         (text (concat (mapconcat (lambda (_) "(progn (sleep-for 0.004) (cl-incf neomoon-live-reload-test--n))\n")
                                  (number-sequence 1 6) "")
                       "\n\n(defun neomoon-live-reload-test--slow () (sleep-for 0.03))\n(neomoon-live-reload-test--slow)\n"))
         (out (neomoon-live-reload-test--run-slices text)) (run (car out)))
    (should (null (cdr out)))
    (should (= neomoon-live-reload-test--n 6))
    (should (> (neomoon-live-reload--run-slices run) 2))
    (let ((slow (car (neomoon-live-reload--run-slow run))))
      (should (equal (nth 1 slow) 10))
      (should (string-match-p "neomoon-live-reload-test--slow" (nth 2 slow))))))

(ert-deftest neomoon-live-reload-slices-stop-at-an-error ()
  (let ((out (neomoon-live-reload-test--run-slices "(error \"boom\")\n(setq neomoon-live-reload-test--never t)\n")))
    (should (equal (cdr out) "boom"))
    (should-not (boundp 'neomoon-live-reload-test--never))))

(ert-deftest neomoon-live-reload-loads-compiled-forms ()
  (neomoon-live-reload-test--dir (dir '("lrfix.el" . ";;; -*- lexical-binding: t -*-\n(defun lrfix-f () \"Doc é.\" (let ((x 1)) (lambda () x)))\n(defvar lrfix-v 42)\n(provide 'lrfix)\n"))
    (let ((run (neomoon-live-reload--run-make)) (err 'pending))
      (neomoon-live-reload--load (expand-file-name "lrfix.el" dir) run (lambda (e) (setq err e)))
      (with-timeout (60 (error "Load never finished"))
        (while (eq err 'pending) (accept-process-output nil 0.05)))
      (should (null err))
      (should (compiled-function-p (symbol-function 'lrfix-f)))
      (should (equal (documentation 'lrfix-f) "Doc é."))
      (should (= (funcall (lrfix-f)) 1))
      (should (featurep 'lrfix)))))

(ert-deftest neomoon-live-reload-verify-reports-each-failure ()
  (require 'widgetry-gpu)
  (defvar claude-errwatch--signatures)
  (let ((since (float-time)) (widgetry-gpu-function #'ignore)
        (claude-errwatch--signatures (make-hash-table :test #'equal)))
    (should (null (neomoon-live-reload-verify since)))
    (let ((widgetry-gpu-function nil))
      (should (equal (neomoon-live-reload-verify since) '("widgetry-gpu-function is nil"))))
    (puthash '(error "x" nil "s") (list :last (+ since 1) :example "oops") claude-errwatch--signatures)
    (should (string-match-p "1 new errors, e.g. oops" (car (neomoon-live-reload-verify since))))
    (cl-letf (((symbol-function 'widgetry-shown) (lambda (_) "")))
      (should (string-match-p "sample button" (car (neomoon-live-reload-verify (+ since 5))))))))

(provide 'neomoon-live-reload-test)
;;; neomoon-live-reload-test.el ends here
