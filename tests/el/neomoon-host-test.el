;;; neomoon-host-test.el --- neomoon-has -*- lexical-binding: t -*-
(require 'ert)
(require 'cl-lib)
(require 'neomoon-host)

(ert-deftest neomoon-host-has-follows-build ()
  "Neomacs is told by its own primitives; it exports frames only with the png snapshot."
  (should (eq (and (neomoon-has 'neomacs) t) (fboundp 'neomacs--effect-set)))
  (should (eq (and (neomoon-has 'frame-export) t)
              (if (fboundp 'neomacs--effect-set)
                  (and (neomoon-host--neomacs-png-p) t)
                (fboundp 'x-export-frames))))
  (should-not (neomoon-has 'no-such-capability)))

(ert-deftest neomoon-host-neomacs-png-probe-reads-the-format-list ()
  "The probe asks for an unknown format and looks for png in the refusal."
  (cl-letf (((symbol-function 'neomacs--write-frame-snapshot)
             (lambda (&rest _) (error "Invalid frame snapshot format: x (use text, display-debug or png)"))))
    (should (neomoon-host--neomacs-png-p)))
  (cl-letf (((symbol-function 'neomacs--write-frame-snapshot)
             (lambda (&rest _) (error "Invalid frame snapshot format: x (use text or display-debug)"))))
    (should-not (neomoon-host--neomacs-png-p))))

(ert-deftest neomoon-frame-png-writes-through-neomacs ()
  "On Neomacs the frame goes to `neomacs--write-frame-snapshot' as png."
  (let (seen)
    (cl-letf (((symbol-function 'neomacs--effect-set) #'ignore)
              ((symbol-function 'neomoon-host--neomacs-png-p) (lambda () t))
              ((symbol-function 'neomacs--write-frame-snapshot)
               (lambda (&rest args) (setq seen args) t)))
      (should (equal (neomoon-frame-png 'f "/tmp/x.png") "/tmp/x.png"))
      (should (equal seen '("/tmp/x.png" f png))))))
;;; neomoon-host-test.el ends here
