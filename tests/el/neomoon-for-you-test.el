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

(ert-deftest neomoon-for-you-livefix-ask-shows-until-approved-or-stale ()
  (let* ((dir (make-temp-file "livefix" t))
         (neomoon-for-you-livefix-dir (file-name-as-directory dir))
         (now (float-time)))
    (make-directory (expand-file-name "asks" dir))
    (with-temp-file (expand-file-name "asks/abc123.json" dir)
      (insert (format "{\"id\":\"abc123\",\"line\":\"void-variable foo\",\"ts\":%f}" now)))
    (with-temp-file (expand-file-name "asks/def456.json" dir)
      (insert (format "{\"id\":\"def456\",\"line\":\"old\",\"ts\":%f}" (- now 5000))))
    (let ((items (neomoon-for-you-livefix now)))
      (should (equal (mapcar (lambda (i) (plist-get i :id)) items) '("livefix-abc123")))
      (should (equal (neomoon-for-you-button-label (car items)) "Approve")))
    (let ((neomoon-for-you-act-function #'neomoon-for-you-act))
      (cl-letf (((symbol-function 'claude-livefix-approve)
                 (lambda (id) (make-directory (expand-file-name "approved" dir) t)
                   (write-region "" nil (expand-file-name id (expand-file-name "approved" dir))) "ok"))
                ((symbol-function 'neomoon-for-you-redraw) #'ignore)
                ((symbol-function 'require) (lambda (&rest _) t)))
        (neomoon-for-you-act (car (neomoon-for-you-livefix now)))))
    (should-not (neomoon-for-you-livefix now))))

(provide 'neomoon-for-you-test)
;;; neomoon-for-you-test.el ends here
