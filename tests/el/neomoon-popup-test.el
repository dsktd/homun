;;; neomoon-popup-test.el --- ERT for the shared popup frame look -*- lexical-binding: t -*-

(require 'ert)
(require 'neomoon-popup)
(require 'neomoon-wisp-chat)
(require 'neomoon-wisp-help)

(defun neomoon-popup-test--has (params)
  "Non-nil when PARAMS carry the three popup parameters with the defaults."
  (and (equal (alist-get 'child-frame-corner-radius params) 10)
       (equal (alist-get 'child-frame-shadow params) 16)
       (equal (alist-get 'child-frame-shadow-opacity params) 0.35)))

(ert-deftest neomoon-popup-parameters-follow-the-defcustoms ()
  (should (neomoon-popup-test--has (neomoon-popup-parameters)))
  (let ((neomoon-popup-corner-radius 4))
    (should (= 4 (alist-get 'child-frame-corner-radius (neomoon-popup-parameters))))))

(ert-deftest neomoon-popup-wisp-help-look-passes-them-and-keeps-alpha ()
  (let ((look (neomoon-wisp-help--look)))
    (should (neomoon-popup-test--has look))
    (should (assq 'alpha-background look))))

(ert-deftest neomoon-popup-wisp-chat-frame-passes-them-and-keeps-alpha ()
  (let (seen)
    (cl-letf (((symbol-function 'make-frame) (lambda (params) (setq seen params) nil)))
      (neomoon-wisp-chat--make-frame))
    (should (neomoon-popup-test--has seen))
    (should (assq 'alpha-background seen))))

(ert-deftest neomoon-popup-picker-binds-them-for-vertico-posframe ()
  (require 'neomoon-picker)
  (let (seen)
    (cl-letf (((symbol-function 'completing-read)
               (lambda (&rest _) (setq seen vertico-posframe-parameters) nil))
              ((symbol-function 'neomoon-picker--current) (lambda (&rest _) nil)))
      (neomoon-picker--popup (selected-window) nil))
    (should (neomoon-popup-test--has seen))))

(provide 'neomoon-popup-test)
;;; neomoon-popup-test.el ends here
