;;; neomoon-for-you-test.el --- ERT for the For you page in a narrow window -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)
(require 'neomoon-for-you)

(defun neomoon-for-you-test--lines (narrow)
  "The lines of two items drawn the way the page draws them."
  (with-temp-buffer
    (dolist (it (list (list :kind "question" :title "Unanswered buttons in *transcript: session*")
                      (list :kind "host" :title "Run the update" :command "neom container restart now please")))
      (neomoon-for-you--item-text it nil narrow))
    (split-string (buffer-substring-no-properties (point-min) (point-max)) "\n" t)))

(ert-deftest neomoon-for-you-narrow-lines-fit-a-tty ()
  "In a 50 column window no line reaches the edge, and the button stays on a line."
  (let ((lines (neomoon-for-you-test--lines t)))
    (should (cl-every (lambda (l) (< (string-width l) 50)) lines))
    (should (cl-some (lambda (l) (string-match-p "Open" l)) lines))
    (should (cl-some (lambda (l) (string-match-p "Copy command" l)) lines))))

(ert-deftest neomoon-for-you-wide-keeps-one-line-per-item ()
  (should (= 3 (length (neomoon-for-you-test--lines nil)))))

(provide 'neomoon-for-you-test)
;;; neomoon-for-you-test.el ends here
