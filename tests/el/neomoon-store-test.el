;;; neomoon-store-test.el --- tests for neomoon-store -*- lexical-binding: t -*-
(require 'ert)
(require 'neomoon-store)

(defun neomoon-store-test--append (file text)
  (let ((coding-system-for-write 'utf-8-unix))
    (write-region text nil file t 'quiet)))

(defmacro neomoon-store-test--with-file (var &rest body)
  (declare (indent 1))
  `(let ((,var (make-temp-file "store-test")) (neomoon-store--registry (make-hash-table :test #'equal)))
     (unwind-protect (progn ,@body) (delete-file ,var))))

(ert-deftest neomoon-store-reads-only-appended-bytes ()
  (neomoon-store-test--with-file f
    (let ((s (neomoon-store-open 'lines f #'identity)) (neomoon-store-bytes-read 0))
      (neomoon-store-test--append f "one\ntwo\npart")
      (should (neomoon-store-poll s))
      (should (equal (neomoon-store-records s) '("one" "two")))
      (should (= neomoon-store-bytes-read 12))
      (should-not (neomoon-store-poll s))
      (neomoon-store-test--append f "ial\nthree\n")
      (should (neomoon-store-poll s))
      (should (equal (neomoon-store-records s 2) '("partial" "three")))
      (should (= neomoon-store-bytes-read 26))
      (should (= (neomoon-store-end s) 4))
      (should (= (neomoon-store-revision s) 2)))))

(ert-deftest neomoon-store-truncation-and-rotation-reset ()
  (neomoon-store-test--with-file f
    (let ((s (neomoon-store-open 'lines f)))
      (neomoon-store-test--append f "aaaa\nbbbb\n")
      (neomoon-store-poll s)
      (write-region "c\n" nil f nil 'quiet)
      (should (neomoon-store-poll s))
      (should (equal (neomoon-store-records s) '("c")))
      ;; Rotation: a new file of the same or bigger size under the name
      (let ((new (make-temp-file "store-new")))
        (write-region "ddd\neee\n" nil new nil 'quiet)
        (rename-file new f t))
      (should (neomoon-store-poll s))
      (should (equal (neomoon-store-records s) '("ddd" "eee"))))))

(ert-deftest neomoon-store-limit-keeps-absolute-indexes ()
  (neomoon-store-test--with-file f
    (let ((s (neomoon-store-limit (neomoon-store-open 'lines f) 2)))
      (neomoon-store-test--append f "1\n2\n3\n4\n")
      (neomoon-store-poll s)
      (should (equal (neomoon-store-records s) '("3" "4")))
      (should (equal (neomoon-store-records s 3) '("4")))
      (should (= (neomoon-store-end s) 4)))))

(ert-deftest neomoon-store-seek-skips-the-past ()
  (neomoon-store-test--with-file f
    (let ((s (neomoon-store-open 'lines f)))
      (neomoon-store-test--append f "old\nolder\n")
      (neomoon-store-seek s -0)
      (neomoon-store-seek s (nth 7 (file-attributes f)))
      (neomoon-store-test--append f "new\n")
      (neomoon-store-poll s)
      (should (equal (neomoon-store-records s) '("new"))))))

(ert-deftest neomoon-store-json-reads-again-on-change-only ()
  (neomoon-store-test--with-file f
    (let ((s (neomoon-store-open 'json f)) (neomoon-store-bytes-read 0))
      (write-region "{\"a\":1}" nil f nil 'quiet)
      (should (neomoon-store-poll s))
      (should (equal (neomoon-store-value s) '((a . 1))))
      (should-not (neomoon-store-poll s))
      (should (= neomoon-store-bytes-read 7))
      (write-region "{\"a\":22}" nil f nil 'quiet)
      (should (neomoon-store-poll s))
      (should (equal (neomoon-store-value s) '((a . 22)))))))

(ert-deftest neomoon-store-same-store-and-drop ()
  (neomoon-store-test--with-file f
    (let ((s (neomoon-store-open 'lines f)))
      (should (eq s (neomoon-store-open 'lines f)))
      (neomoon-store-drop s)
      (should-not (eq s (neomoon-store-open 'lines f))))))

(ert-deftest neomoon-store-subscribers-run-at-idle ()
  (neomoon-store-test--with-file f
    (let ((s (neomoon-store-open 'lines f)) (calls nil) (queued nil))
      (cl-letf (((symbol-function 'neomoon-sched-after-idle)
                 (lambda (_secs fn _name &rest _) (push fn queued))))
        (neomoon-store-subscribe s (lambda (st) (push st calls)))
        (neomoon-store-test--append f "x\n")
        (neomoon-store-poll s)
        (should-not calls)
        (funcall (car queued))
        (should (equal calls (list s)))))))

(defvar neomoon-store-test--reads 0)
(defun neomoon-store-test--read ()
  (cl-incf neomoon-store-test--reads) (buffer-string))

(ert-deftest neomoon-store-file-reads-again-only-on-change ()
  (neomoon-store-test--with-file f
    (let ((neomoon-store-test--reads 0))
      (write-region "a" nil f nil 'quiet)
      (should (equal (neomoon-store-file f #'neomoon-store-test--read) "a"))
      (should (equal (neomoon-store-file f #'neomoon-store-test--read) "a"))
      (should (= neomoon-store-test--reads 1))
      (write-region "bb" nil f nil 'quiet)
      (should (equal (neomoon-store-file f #'neomoon-store-test--read) "bb"))
      (should (= neomoon-store-test--reads 2))
      (delete-file f)
      (should-not (neomoon-store-file f #'neomoon-store-test--read)))))

(provide 'neomoon-store-test)
;;; neomoon-store-test.el ends here
