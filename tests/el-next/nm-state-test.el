;;; nm-state-test.el --- the replica -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)
(require 'nm-state)

(defmacro nm-state-test--with (&rest body)
  "Run BODY on an empty replica with one document, \"d\"."
  `(let ((nm-state--docs (make-hash-table :test #'equal))
         (nm-state--dirty nil) (nm-state--subs nil))
     (nm-state-load "d" (list (cons 'stream (list (cons 'text "ab")))
                              (cons 'blocks (list (list (cons 'id "x")))))
                    '(:seq 0))
     (nm-state-flush)
     ,@body))

(ert-deftest nm-state-set-append-add-remove ()
  (nm-state-test--with
   (nm-state-apply "d" 'append '("stream" "text") "cd")
   (should (equal (nm-get "d" 'stream 'text) "abcd"))
   (nm-state-apply "d" 'set '("stream" "tool") "Bash")
   (should (equal (nm-get "d" 'stream 'tool) "Bash"))
   (nm-state-apply "d" 'add '("blocks") '((id . "y")))
   (should (equal (nm-get "d" 'blocks 1 'id) "y"))
   (nm-state-apply "d" 'set '("blocks" "0" "id") "z")
   (should (equal (nm-get "d" 'blocks 0 'id) "z"))
   (nm-state-apply "d" 'remove '("blocks" "0") nil)
   (should (equal (nm-get "d" 'blocks 0 'id) "y"))
   (nm-state-apply "d" 'remove '("stream" "tool") nil)
   (should-not (nm-get "d" 'stream 'tool))))

(ert-deftest nm-state-bad-delta-changes-nothing ()
  (nm-state-test--with
   (let ((before (nm-get "d")))
     (should-error (nm-state-apply "d" 'append '("stream" "nope") "x")
                   :type 'nm-state-bad)
     (should-error (nm-state-apply "d" 'set '("blocks" "5") "x")
                   :type 'nm-state-bad)
     (should-error (nm-state-apply "gone" 'set '("a") "x") :type 'nm-state-bad)
     (should (equal (nm-get "d") before))
     (should-not nm-state--dirty))))

(ert-deftest nm-state-flush-coalesces-to-one-call ()
  (nm-state-test--with
   (let (calls)
     (nm-subscribe '("d" stream) (lambda (paths) (push paths calls)))
     (nm-state-apply "d" 'append '("stream" "text") "1")
     (nm-state-apply "d" 'append '("stream" "text") "2")
     (nm-state-apply "d" 'set '("stream" "tool") "T")
     (should-not calls)
     (nm-state-flush)
     (should (= (length calls) 1))
     (should (equal (car calls) '(("d" stream text) ("d" stream tool))))
     (nm-state-flush)
     (should (= (length calls) 1)))))

(ert-deftest nm-state-subscribers-hear-only-their-prefix ()
  (nm-state-test--with
   (let (stream blocks whole)
     (nm-subscribe '("d" stream) (lambda (p) (push p stream)))
     (nm-subscribe '("d" blocks 0) (lambda (p) (push p blocks)))
     (nm-subscribe '("d") (lambda (p) (push p whole)))
     (nm-state-apply "d" 'add '("blocks") '((id . "y")))
     (nm-state-flush)
     (should-not stream)
     (should blocks)                    ; the array changed, so index 0 may
     (should (= (length whole) 1))
     (nm-state-load "d" nil)
     (nm-state-flush)
     (should (= (length stream) 1)))))   ; a whole new document touches all

(ert-deftest nm-state-failing-subscriber-is-reported-not-fatal ()
  (nm-state-test--with
   (let (warned heard)
     (nm-subscribe '("d") (lambda (_) (error "bad view")))
     (nm-subscribe '("d") (lambda (_) (setq heard t)))
     (cl-letf (((symbol-function 'display-warning)
                (lambda (&rest a) (setq warned a))))
       (nm-state-apply "d" 'set '("stream" "tool") "T")
       (nm-state-flush))
     (should heard)
     (should (string-match-p "bad view" (cadr warned))))))

(ert-deftest nm-state-unsubscribe-and-meta ()
  (nm-state-test--with
   (let* ((n 0) (sub (nm-subscribe '("d") (lambda (_) (cl-incf n)))))
     (nm-unsubscribe sub)
     (nm-state-apply "d" 'set '("stream" "tool") "T")
     (nm-state-flush)
     (should (= n 0))
     (should (equal (nm-state-meta "d") '(:seq 0)))
     (nm-state-set-meta "d" '(:seq 4))
     (should (equal (nm-state-meta "d") '(:seq 4)))
     (should (equal (nm-state-keys) '("d"))))))

(ert-deftest nm-state-persist-writes-each-change-and-reads-it-back ()
  (let* ((dir (make-temp-file "nmpersist" t)) (file (expand-file-name "sub/x.eld" dir))
         (nm-state--docs (make-hash-table :test #'equal)) (nm-state--dirty nil) (nm-state--subs nil))
    (unwind-protect
        (progn
          (nm-state-persist "ui/x" file)
          (should-not (nm-get "ui/x"))
          (nm-ui-set "x" '(((id . "a") (text . "café \"q\"\nline"))))
          (should (file-exists-p file))
          (setq nm-state--docs (make-hash-table :test #'equal) nm-state--subs nil)
          (nm-state-persist "ui/x" file)
          (should (equal (nm-get "ui/x" 0 'text) "café \"q\"\nline"))
          ;; a file that does not read is reported and the document stays empty
          (with-temp-file file (insert "(("))
          (setq nm-state--docs (make-hash-table :test #'equal) nm-state--subs nil)
          (let (warned)
            (cl-letf (((symbol-function 'display-warning) (lambda (&rest _) (setq warned t))))
              (nm-state-persist "ui/x" file))
            (should warned)
            (should-not (nm-get "ui/x"))))
      (delete-directory dir t))))

(provide 'nm-state-test)
;;; nm-state-test.el ends here
