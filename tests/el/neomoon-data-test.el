;;; neomoon-data-test.el --- ERT: neomoon-data-id -*- lexical-binding: t -*-

(require 'ert)
(require 'neomoon-data)

(ert-deftest neomoon-data-id-same-second-distinct ()
  (let ((ids (cl-loop repeat 1000 collect (neomoon-data-id))))
    (should (= 1000 (length (delete-dups (copy-sequence ids)))))))

(ert-deftest neomoon-data-id-shape-and-order ()
  (let ((a (neomoon-data-id)) (b (neomoon-data-id)))
    (should (string-match-p "\\`[0-9]\\{19\\}\\'" a))
    (should (string< a b))))

(ert-deftest neomoon-data-id-no-sub-second-clock ()
  "Two ids with the clock frozen still differ and sort in order."
  (cl-letf (((symbol-function 'format-time-string) (lambda (&rest _) "1700000000")))
    (let ((a (neomoon-data-id)) (b (neomoon-data-id)))
      (should-not (equal a b))
      (should (string< a b)))))

(ert-deftest neomoon-data-id-salt-differs-between-daemons ()
  (let ((neomoon-data--id-salt nil) (neomoon-data--id-count 0))
    (cl-letf (((symbol-function 'random) (lambda (&rest _) 1)) ((symbol-function 'emacs-pid) (lambda () 10)))
      (should (string-suffix-p "011" (neomoon-data-id))))
    (setq neomoon-data--id-salt nil)
    (cl-letf (((symbol-function 'random) (lambda (&rest _) 2)) ((symbol-function 'emacs-pid) (lambda () 10)))
      (should (string-suffix-p "012" (neomoon-data-id))))))

(ert-deftest neomoon-data-write-eld-reads-back-under-print-circle ()
  "A global `print-circle' must not write #N= labels into a file read back later."
  (let* ((file (make-temp-file "eld")) (s (copy-sequence "shared"))
         (print-circle t))
    (unwind-protect
        (progn (neomoon-data-write-eld file (list s s (list s)))
               (should-not (string-match-p "#[0-9]+=" (with-temp-buffer (insert-file-contents file) (buffer-string))))
               (should (equal (list "shared" "shared" '("shared")) (neomoon-data-read-eld file))))
      (delete-file file))))
