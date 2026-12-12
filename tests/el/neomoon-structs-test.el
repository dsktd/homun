;;; neomoon-structs-test.el --- struct shape changes through a load -*- lexical-binding: t -*-

(require 'ert)
(require 'neomoon-structs)

(ert-deftest neomoon-structs-hook-fires-on-new-slot ()
  (let* ((dir (make-temp-file "structs" t))
         (file (expand-file-name "neomoon-structs-fixture.el" dir))
         seen)
    (unwind-protect
        (progn
          (with-temp-file file (insert ";; -*- lexical-binding: t -*-\n(cl-defstruct (nsf-thing (:constructor nsf-thing--make)) a)\n"))
          (load file nil t)
          (let ((old (nsf-thing--make)) (shapes nil))
            (setq shapes (neomoon-struct-shapes (list file)))
            (should (equal shapes '((nsf-thing . 2))))
            (with-temp-file file (insert ";; -*- lexical-binding: t -*-\n(cl-defstruct (nsf-thing (:constructor nsf-thing--make)) a b)\n"))
            (let ((neomoon-struct-changed-functions (list (lambda (n) (push n seen)))))
              (load file nil t)
              (should (equal (neomoon-struct-report shapes) '(nsf-thing))))
            (should (equal seen '(nsf-thing)))
            (should (/= (length old) (length (nsf-thing--make))))
            (should (null (neomoon-struct-report (neomoon-struct-shapes (list file))))))
          )
      (delete-directory dir t))))

(provide 'neomoon-structs-test)
