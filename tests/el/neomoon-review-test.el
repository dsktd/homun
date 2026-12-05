;;; neomoon-review-test.el --- ERT for the review inbox model -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -l tests/el/neomoon-review-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'neomoon-review)
(require 'ert-x)

(defconst neomoon-review-test--lines
  '("{\"id\":\"a\",\"date\":\"2026-12-01T10:00:00\",\"kind\":\"fix\",\"title\":\"Old unread\",\"summary\":\"s\",\"links\":[],\"images\":[],\"decisions\":[],\"status\":\"unread\",\"project\":\"\"}"
    "{\"id\":\"b\",\"date\":\"2026-12-02T10:00:00\",\"kind\":\"research\",\"title\":\"Read\",\"summary\":\"s\",\"links\":[\"/x\"],\"images\":[],\"decisions\":[],\"status\":\"read\",\"project\":\"p\"}"
    "{\"id\":\"c\",\"date\":\"2026-12-02T11:00:00\",\"kind\":\"design\",\"title\":\"New unread\",\"summary\":\"s\",\"links\":[],\"images\":[],\"decisions\":[{\"id\":\"d1\",\"question\":\"Q?\",\"options\":[\"x\",\"y\"],\"recommended\":\"y\",\"chosen\":null}],\"status\":\"unread\",\"project\":\"\"}"
    "not json"))

(defmacro neomoon-review-test--entries (&rest body)
  `(ert-with-temp-directory dir
     (let ((file (expand-file-name "reviews.jsonl" dir)))
       (write-region (concat (mapconcat #'identity neomoon-review-test--lines "\n") "\n") nil file nil 'silent)
       (let ((entries (neomoon-review-read file))) ,@body))))

(ert-deftest neomoon-review-read-skips-bad-lines ()
  (neomoon-review-test--entries
   (should (equal (mapcar (lambda (e) (plist-get e :id)) entries) '("a" "b" "c")))
   (should (equal (plist-get (nth 2 entries) :decisions)
                  '((:id "d1" :question "Q?" :options ("x" "y") :recommended "y" :chosen nil))))))

(ert-deftest neomoon-review-read-missing-file ()
  (should-not (neomoon-review-read "/nonexistent/reviews.jsonl")))

(ert-deftest neomoon-review-sort-unread-first-newest-first ()
  (neomoon-review-test--entries
   (should (equal (mapcar (lambda (e) (plist-get e :id)) (neomoon-review-sort entries))
                  '("c" "a" "b")))
   (should (= (neomoon-review-unread entries) 2))))

(ert-deftest neomoon-review-apply-status-and-decide ()
  (neomoon-review-test--entries
   (let ((done (neomoon-review-apply entries "a" 'status "done")))
     (should (equal (plist-get (car done) :status) "done"))
     (should (equal (plist-get (car entries) :status) "unread")))
   (let* ((c (nth 2 (neomoon-review-apply entries "c" 'decide "d1" "x"))))
     (should (equal (plist-get (car (plist-get c :decisions)) :chosen) "x"))
     (should (equal (plist-get c :status) "read")))))

(ert-deftest neomoon-review-message-format ()
  (should (equal (neomoon-review-decided-message "r1" "d1" "y") "[decided r1/d1=y]")))

(ert-deftest neomoon-review-glance-roundtrip ()
  (neomoon-review-test--entries
   (let* ((glance (list :reviews (neomoon-review-glance entries)))
          (back (neomoon-review-from-glance glance)))
     (should (equal (mapcar (lambda (e) (plist-get e :id)) back) '("c" "a" "b")))
     (should (equal (plist-get (car (plist-get (car back) :decisions)) :options) '("x" "y")))
     (should (neomoon-review-for-you-item entries))
     ;; nil entries read the file: a temp one, not the real reviews
     (let ((neomoon-review-file (make-temp-name (expand-file-name "reviews" temporary-file-directory))))
       (should-not (neomoon-review-for-you-item nil))))))

(ert-deftest neomoon-review-decide-records-then-tells ()
  (let (calls sent)
    (let ((neomoon-review-backend-function
           (lambda (op id args done) (push (list op id args) calls) (funcall done)))
          (neomoon-review-redraw-function #'ignore))
      (cl-letf (((symbol-function 'claude-transcript--widget-send)
                 (lambda (text done &rest _) (push text sent) (funcall done))))
        (provide 'claude-transcript-widgets)
        (neomoon-review-decide "r1" "d1" "y")))
    (should (equal calls '((decide "r1" ("d1" "y")))))
    (should (equal sent '("[decided r1/d1=y]")))))

(ert-deftest neomoon-review-read-parses-an-unchanged-file-once ()
  (let* ((file (make-temp-file "reviews")) (neomoon-review-file file) (parses 0))
    (unwind-protect
        (progn
          (write-region "{\"id\":\"r1\",\"status\":\"unread\"}\n" nil file nil 'quiet)
          (cl-letf* ((parse (symbol-function 'neomoon-review--parse))
                     ((symbol-function 'neomoon-review--parse) (lambda () (cl-incf parses) (funcall parse))))
            (dotimes (_ 3) (should (equal (plist-get (car (neomoon-review-read)) :id) "r1")))
            (should (= parses 1))))
      (delete-file file))))

(ert-deftest neomoon-review-glance-is-built-once-for-the-same-entries ()
  (let ((entries (list (list :id "r1" :status "unread" :date "d" :kind "k" :title "t"))) (neomoon-review--glance nil))
    (should (eq (neomoon-review-glance entries) (neomoon-review-glance entries)))
    (should (equal (plist-get (aref (neomoon-review-glance entries) 0) :id) "r1"))
    (should-not (eq (neomoon-review-glance entries) (neomoon-review-glance (copy-sequence entries))))))

(provide 'neomoon-review-test)
;;; neomoon-review-test.el ends here
