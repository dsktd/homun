;;; neomoon-gc-concurrent-test.el --- ERT for the idle concurrent collection -*- lexical-binding: t -*-
;; bin/neom-ert tests/el/neomoon-gc-concurrent-test.el

(require 'ert)
(require 'cl-lib)
(require 'neomoon-gc-concurrent)

(defun neomoon-gc-concurrent-test--tick (fbound idle)
  "Run one tick; return (CALLS . GCS)."
  (let ((calls 0) (gcs 0))
    (cl-letf (((symbol-function 'current-idle-time) (lambda () (seconds-to-time idle)))
              ((symbol-function 'garbage-collect) (lambda () (cl-incf gcs))))
      (if fbound
          (cl-letf (((symbol-function 'neomacs-garbage-collect-concurrent)
                     (lambda () (cl-incf calls) nil)))
            (neomoon-gc-concurrent-tick))
        (neomoon-gc-concurrent-tick)))
    (cons calls gcs)))

(ert-deftest neomoon-gc-concurrent-once-per-idle-period ()
  (let ((neomoon-gc-concurrent--start nil) (neomoon-gc-concurrent-after 30))
    (should (equal (neomoon-gc-concurrent-test--tick t 10) '(0 . 0)))
    (should (equal (neomoon-gc-concurrent-test--tick t 31) '(1 . 0)))
    (should (equal (neomoon-gc-concurrent-test--tick t 36) '(0 . 0)))
    ;; a new idle period began later: one more
    (setq neomoon-gc-concurrent--start (- (float-time) 500))
    (should (equal (neomoon-gc-concurrent-test--tick t 31) '(1 . 0)))))

(ert-deftest neomoon-gc-concurrent-absent-does-nothing ()
  (let ((neomoon-gc-concurrent--start nil))
    (should (equal (neomoon-gc-concurrent-test--tick nil 99) '(0 . 0)))
    (should (null neomoon-gc-concurrent--start))))

;;; neomoon-gc-concurrent-test.el ends here
