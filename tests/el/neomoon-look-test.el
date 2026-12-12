;;; neomoon-look-test.el --- the desktop's look written for a remote client -*- lexical-binding: t -*-

(require 'ert)
(require 'json)
(require 'neomoon-look)

(ert-deftest neomoon-look-writes-the-sections-once-without-private-settings ()
  (let* ((dir (make-temp-file "look" t))
         (neomoon-look-file (expand-file-name "look/look.json" dir))
         (neomoon-look--written nil)
         (custom-enabled-themes '(modus-vivendi)))
    (unwind-protect
        (cl-letf (((symbol-function 'claude-settings--saved)
                   (lambda () '((neomoon-board-width . 40) (neomoon-some-dir . "x") (neomoon-foo . "/home/x"))))
                  ((symbol-function 'neomoon-look--source) (lambda (_) nil)))
          (neomoon-look-publish)
          (let* ((doc (with-temp-buffer (insert-file-contents neomoon-look-file)
                                        (json-parse-string (buffer-string) :object-type 'alist))))
            (should (alist-get 'modus-vivendi (alist-get 'theme doc)))
            (should (alist-get 'default (alist-get 'faces doc)))
            (should (equal (mapcar #'car (alist-get 'settings doc)) '(neomoon-board-width))))
          (let ((time (file-attribute-modification-time (file-attributes neomoon-look-file))))
            (neomoon-look-publish)
            (should (equal time (file-attribute-modification-time (file-attributes neomoon-look-file))))))
      (delete-directory dir t))))

;;; neomoon-look-test.el ends here
