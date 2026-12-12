;;; neomoon-stage-kit-buffer-test.el --- ERT for the buffer node -*- lexical-binding: t -*-

(require 'ert)
(require 'neomoon-app-stage-kit)
(require 'neomoon-stage-kit-buffer)

(defmacro neomoon-stage-kit-buffer-test--with (&rest body)
  `(let* ((neomoon-stage-dir (file-name-as-directory (make-temp-file "stage" t)))
          (neomoon-stage-scenes (make-hash-table :test #'equal))
          (neomoon-stage-bindings (make-hash-table :test #'equal))
          (neomoon-stage-bind--times (make-hash-table :test #'equal))
          (neomoon-stage-bind--born (make-hash-table :test #'equal))
          (neomoon-stage-bind--dirty nil) (neomoon-stage-stale nil) (neomoon-stage-bind--no-timer t)
          (neomoon-stage-kit-buffer--watched nil)
          (neomoon-stage-kit--data (make-hash-table :test #'equal))
          (neomoon-clock--clients nil)
          (src (generate-new-buffer "*kb-src*")))
     (cl-letf (((symbol-function 'neomoon-clock-dirty) #'ignore))
       (unwind-protect (progn ,@body)
         (kill-buffer src)
         (dolist (b (buffer-list))
           (when (string-prefix-p "*stage " (buffer-name b)) (kill-buffer b)))
         (delete-directory neomoon-stage-dir t)))))

(ert-deftest neomoon-stage-kit-buffer-type-is-known-to-the-validator ()
  (should (neomoon-stage-validate '((type . "buffer") (buffer . "x"))))
  (should-error (neomoon-stage-validate '((type . "buffer"))) :type 'neomoon-stage-invalid))

(ert-deftest neomoon-stage-kit-buffer-mirrors-the-tail-with-faces ()
  (neomoon-stage-kit-buffer-test--with
   (with-current-buffer src
     (insert "one\ntwo\n" (propertize "three" 'face 'error) "\nfour\n"))
   (let ((root '((type . "buffer") (id . "b") (buffer . "*kb-src*") (lines . 2))))
     (neomoon-stage-show "manager" "buf" "Buf" root nil 1000)
     (let ((text (neomoon-stage-text root)))
       (should (string-match-p "three" text))
       (should (string-match-p "four" text))
       (should-not (string-match-p "two" text)))
     ;; the phone gets it through the scene
     (let* ((bound (alist-get 'bound (neomoon-stage-get "buf")))
            (lines (append (alist-get (intern "buffer:*kb-src*") bound) nil)))
       (should (= 2 (length lines)))
       (should (equal '(((t . "three") (f . "error"))) (car lines)))))))

(ert-deftest neomoon-stage-kit-buffer-follows-growth ()
  (neomoon-stage-kit-buffer-test--with
   (let ((root '((type . "buffer") (id . "b") (buffer . "*kb-src*") (lines . 3))))
     (neomoon-stage-show "manager" "buf" "Buf" root nil 1000)
     (should (string-match-p "no buffer\\|^ *$" (neomoon-stage-text root)))
     (with-current-buffer src (insert "late line\n"))
     (neomoon-stage-kit-buffer--tick)
     (should (string-match-p "late line" (neomoon-stage-text root))))))

(ert-deftest neomoon-stage-kit-buffer-missing-buffer-says-so ()
  (neomoon-stage-kit-buffer-test--with
   (let ((root '((type . "buffer") (id . "b") (buffer . "*kb-nope*"))))
     (neomoon-stage-show "manager" "buf" "Buf" root nil 1000)
     (should (string-match-p "no buffer \\*kb-nope\\*" (neomoon-stage-text root))))))
