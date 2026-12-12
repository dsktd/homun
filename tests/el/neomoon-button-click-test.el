;;; neomoon-button-click-test.el --- Fast clicks on Neomoon buttons -*- lexical-binding: t; -*-

(require 'ert)
(require 'neomoon-button)

(defun neomoon-button-click-test--map (action)
  (get-text-property 0 'keymap (neomoon-button "Send" 'primary action)))

(defun neomoon-button-click-test--event (type)
  (list type (list (selected-window) 1 '(0 . 0) 0)))

(ert-deftest neomoon-button-click-double-and-triple-act-once ()
  (dolist (type '(double-mouse-1 triple-mouse-1 mouse-1))
    (let* ((count 0)
           (map (neomoon-button-click-test--map (lambda () (cl-incf count))))
           (command (lookup-key map (vector type))))
      (should (commandp command))
      (funcall command (neomoon-button-click-test--event type))
      (should (= count 1)))))

(ert-deftest neomoon-button-click-two-quick-presses-send-once ()
  (let* ((count 0)
         (map (neomoon-button-click-test--map (lambda () (cl-incf count)))))
    (funcall (lookup-key map [mouse-1]) (neomoon-button-click-test--event 'mouse-1))
    (funcall (lookup-key map [double-mouse-1]) (neomoon-button-click-test--event 'double-mouse-1))
    (should (= count 1))))

;;; neomoon-button-click-test.el ends here
