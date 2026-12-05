;;; neomoon-backdrop-lab-test.el --- Tests for the backdrop lab -*- lexical-binding: t; -*-

(require 'ert)
(require 'neomoon-backdrop-lab)

(ert-deftest neomoon-backdrop-lab-is-inert-without-the-feature ()
  (should-not (featurep 'neomacs-backdrop))
  (let ((before (get-buffer "*neomoon: backdrops*")))
    (neomoon-backdrop-lab)
    (should (eq before (get-buffer "*neomoon: backdrops*")))))

(ert-deftest neomoon-backdrop-lab-shows-every-backdrop ()
  (unwind-protect
      (cl-letf (((symbol-function 'face-background) (lambda (&rest _) "#101010"))
                ;; Batch Emacs has no colour support: pretend the frame has it.
                ((symbol-function 'color-defined-p) (lambda (&rest _) t))
                ((symbol-function 'color-name-to-rgb) (lambda (&rest _) (list 0.1 0.1 0.1)))
                ((symbol-function 'pop-to-buffer) #'ignore))
        (provide 'neomacs-backdrop)
        (neomoon-backdrop-lab)
        (with-current-buffer "*neomoon: backdrops*"
          (dolist (n widgetry-backdrop-names)
            (goto-char (point-min))
            (should (search-forward (format " %s" n) nil t))
            (should (plist-get (cadr (get-text-property (match-beginning 0) 'face)) :backdrop)))))
    (setq features (delq 'neomacs-backdrop features))
    (when-let* ((b (get-buffer "*neomoon: backdrops*"))) (kill-buffer b))))

(provide 'neomoon-backdrop-lab-test)
;;; neomoon-backdrop-lab-test.el ends here
