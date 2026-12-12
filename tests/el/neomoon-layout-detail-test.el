;;; neomoon-layout-detail-test.el --- ERT for Back from detail views -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -l tests/el/neomoon-layout-detail-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'neomoon-layout)
(defvar neomoon-layout-phone)

(defun neomoon-layout-detail-test--run (orientation)
  (let ((neomoon-layout-lock t) (neomoon-layout-orientation orientation)
        (neomoon-layout-narrow-width (if (eq orientation 'narrow) 100000 1))
        (neomoon-layout-compose-lines 4)
        (config (current-window-configuration)))
    (unwind-protect
        (progn
          (neomoon-layout--build)
          (let* ((tree (lambda () (sort (mapcar (lambda (w) (cons (window-parameter w 'neomoon-region)
                                                            (buffer-name (window-buffer w))))
                                          (window-list nil 'no-minibuf)) (lambda (a b) (string< (symbol-name (car a)) (symbol-name (car b)))))))
                 (before (funcall tree))
                 (detail (generate-new-buffer "*detail*")))
            (select-window (or (neomoon-layout-window 'board) (neomoon-layout-window 'transcript)))
            (let ((selected (window-parameter (selected-window) 'neomoon-region)))
              (neomoon-layout-detail-open detail)
              (should (eq (window-buffer (selected-window)) detail))
              (neomoon-layout-detail-back)
              (should (equal before (funcall tree)))
              (should (neomoon-layout-window 'transcript))
              (should (neomoon-layout-window 'compose))
              (should (eq selected (window-parameter (selected-window) 'neomoon-region)))
              (should-not (buffer-live-p detail)))))
      (let ((ignore-window-parameters t) (neomoon-layout-lock nil))
        (neomoon-layout-lock-apply)
        (set-window-configuration config)))))

(ert-deftest neomoon-layout-detail-back-desktop ()
  (neomoon-layout-detail-test--run 'wide))

(ert-deftest neomoon-layout-detail-back-phone ()
  (let ((neomoon-layout-phone t)) (neomoon-layout-detail-test--run 'narrow)))
