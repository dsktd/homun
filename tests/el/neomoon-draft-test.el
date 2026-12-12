;;; neomoon-draft-test.el --- ERT for the persistent compose draft -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -L tests/el -l tests/el/neomoon-draft-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'cl-lib)
(require 'neomoon-draft)
(require 'neomoon-test-helper)

(defmacro neomoon-draft-test--with (&rest body)
  `(neomoon-test-with-temp-dir (dir "draft")
     (let ((neomoon-draft-dir (file-name-as-directory dir)))
       ,@body)))

(defun neomoon-draft-test--box (key)
  (with-current-buffer (generate-new-buffer " *box*") (neomoon-draft-attach key) (current-buffer)))

(ert-deftest neomoon-draft-survives-a-restart ()
  (neomoon-draft-test--with
   (let ((box (neomoon-draft-test--box "main")))
     (with-current-buffer box (insert "half a thought"))
     (neomoon-draft--flush-all)          ; kill-emacs-hook
     (kill-buffer box)
     (let ((again (neomoon-draft-test--box "main")))
       (should (equal "half a thought" (with-current-buffer again (buffer-string))))
       (kill-buffer again)))))

(ert-deftest neomoon-draft-is-per-target ()
  (neomoon-draft-test--with
   (let ((a (neomoon-draft-test--box "main")) (b (neomoon-draft-test--box "agent")))
     (with-current-buffer a (insert "one"))
     (with-current-buffer b (insert "two"))
     (neomoon-draft--flush-all)
     (kill-buffer a) (kill-buffer b)
     (should (equal "two" (with-current-buffer (neomoon-draft-test--box "agent") (buffer-string)))))))

(ert-deftest neomoon-draft-idle-write-is-debounced-and-skips-unchanged ()
  (neomoon-draft-test--with
   (let ((neomoon-draft-delay 0.05) (box (neomoon-draft-test--box "main")) writes)
     (cl-letf* ((orig (symbol-function 'neomoon-draft--write))
                ((symbol-function 'neomoon-draft--write)
                 (lambda (file text) (push text writes) (funcall orig file text))))
       (with-current-buffer box
         (insert "a")
         (let ((first (neomoon-sched-next-time (cons 'draft box))))
           (should first)
           (insert "b")
           (should (neomoon-sched-next-time (cons 'draft box))) ; the pause restarted
           (should-not writes)
           (neomoon-draft-flush))) ; the pause ran out
       (should (equal '("ab") writes))
       (with-current-buffer box (insert "c") (delete-char -1))
       (neomoon-draft-flush)
       (should (equal '("ab") writes))))))

(ert-deftest neomoon-draft-not-restored-over-text ()
  (neomoon-draft-test--with
   (neomoon-draft--write (neomoon-draft--file "main" ".txt") "old")
   (with-current-buffer (generate-new-buffer " *box*")
     (insert "typed")
     (neomoon-draft-attach "main")
     (should (equal "typed" (buffer-string))))))

(ert-deftest neomoon-draft-clear-on-send-keeps-a-ring-of-five ()
  (neomoon-draft-test--with
   (let ((box (neomoon-draft-test--box "main")))
     (with-current-buffer box
       (dotimes (i 7)
         (erase-buffer) (insert (format "m%d" i))
         (neomoon-draft-flush)
         (should (file-exists-p (neomoon-draft--file "main" ".txt")))
         (neomoon-draft-clear)
         (erase-buffer)
         (should-not (file-exists-p (neomoon-draft--file "main" ".txt"))))
       (should (equal '("m6" "m5" "m4" "m3" "m2") (neomoon-draft--ring "main")))
       (neomoon-draft-recover 2)
       (should (equal "m5" (buffer-string)))
       (erase-buffer)
       (insert "typed")
       (should-error (neomoon-draft-recover) :type 'user-error)))
   (should (equal "" (with-current-buffer (neomoon-draft-test--box "main") (buffer-string))))))

(provide 'neomoon-draft-test)
