;;; claude-transcript-phone-buttons-test.el --- phone click buttons -*- lexical-binding: t -*-
(require 'ert)
(require 'claude-transcript)

(defun claude-phone-buttons--draw (phone)
  "Draw two adjacent click links; return the buffer string, PHONE or not."
  (with-temp-buffer
    (let ((claude-transcript-phone phone)
          (widgetry-touch-scale (and phone 1)))
      (dolist (id '("a" "b"))
        (insert (claude-transcript--source
                 (format "[%s](neomoon:click/%s)" id id) "line1"
                 (list (list :type 'click :id id :label id))))
        (insert " "))
      (claude-transcript--widgets-make (point-min) (point-max))
      (buffer-string))))

(ert-deftest claude-transcript-phone-buttons-one-per-line ()
  (let ((phone (claude-phone-buttons--draw t))
        (desk (claude-phone-buttons--draw nil)))
    (should (>= (cl-count ?\n phone) 2))
    (should (text-property-any 0 (length phone) 'line-spacing
                               claude-transcript-phone-button-gap phone))
    (should-not (text-property-any 0 (length desk) 'line-spacing
                                   claude-transcript-phone-button-gap desk))
    (should (= (cl-count ?\n desk) 0))))

(ert-deftest claude-transcript-phone-buttons-padded-face ()
  (let* ((widgetry-touch-scale 1)
         (face (widgetry-touch-face 'widgetry-value)))
    (when (stringp (face-attribute 'widgetry-value :background nil t))
      (let ((v (cdr (plist-get (plist-get (car face) :box) :line-width))))
        (should (>= (+ (frame-char-height) (* 2 v)) 44))))))
