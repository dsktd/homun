;;; neomoon-scroll-test.el --- ERT for smooth scrolling -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -l tests/el/neomoon-scroll-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'neomoon-scroll)

(defun neomoon-scroll-test--apply (value)
  (let ((neomoon-smooth-scroll value)) (neomoon-smooth-scroll-apply)))

(ert-deftest neomoon-scroll-desktop-on-phone-off ()
  (let ((system-type 'gnu/linux))
    (neomoon-scroll-test--apply t)
    (should pixel-scroll-precision-mode)
    (should pixel-scroll-precision-use-momentum)
    (should (<= pixel-scroll-precision-interpolation-between-scroll 0.008))
    (should (eq (lookup-key global-map [remap scroll-up-command]) 'pixel-scroll-interpolate-down))
    (neomoon-scroll-test--apply nil)
    (should-not pixel-scroll-precision-mode))
  (let ((system-type 'android))
    (neomoon-scroll-test--apply t)
    (should-not pixel-scroll-precision-mode)
    (should-not (lookup-key global-map [remap scroll-up-command]))))

(provide 'neomoon-scroll-test)
