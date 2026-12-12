;;; claude-tracker-queue-test.el --- ERT: the NEXT queue order of the tracker -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -L container/emacs/widgetry -l tests/el/claude-tracker-queue-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'claude-tracker)

(defmacro claude-tracker-queue-test--with (&rest body)
  "Run BODY with FILE holding three TODO entries 1, 2, 3."
  `(let ((file (make-temp-file "tracker" nil ".org")))
     (unwind-protect
         (progn
           (with-temp-file file
             (insert "#+TODO: TODO NEXT DOING WAIT | DONE DROP\n* repo\n"
                     "** TODO One\n   :PROPERTIES:\n   :ID:       1\n   :END:\n"
                     "** TODO Two\n   :PROPERTIES:\n   :ID:       2\n   :END:\n"
                     "** TODO Three\n   :PROPERTIES:\n   :ID:       3\n   :END:\n"))
           ,@body)
       (delete-file file))))

(defun claude-tracker-queue-test--ids (file)
  (mapcar (lambda (e) (plist-get e :id)) (append (claude-tracker-next file) nil)))

(ert-deftest claude-tracker-queue-next-goes-last ()
  (claude-tracker-queue-test--with
   (claude-tracker-state file 3 "next")
   (claude-tracker-state file 1 "next")
   (should (equal '(3 1) (claude-tracker-queue-test--ids file)))))

(ert-deftest claude-tracker-queue-move-persists ()
  (claude-tracker-queue-test--with
   (dolist (id '(1 2 3)) (claude-tracker-state file id "next"))
   (claude-tracker-move file 3 "up")
   (should (equal '(1 3 2) (claude-tracker-queue-test--ids file)))
   (claude-tracker-move file 2 "top")
   (should (equal '(2 1 3) (claude-tracker-queue-test--ids file)))
   (claude-tracker-move file 2 "down")
   (claude-tracker-move file 3 "down")
   (should (equal '(1 2 3) (claude-tracker-queue-test--ids file)))
   (claude-tracker-move file 1 "bottom")
   (should (equal '(2 3 1) (claude-tracker-queue-test--ids file)))
   (should (equal '(1 2 3) (mapcar (lambda (e) (plist-get e :order))
                                   (append (claude-tracker-next file) nil))))
   (should-error (claude-tracker-move file 1 "sideways"))))

(ert-deftest claude-tracker-queue-leaving-next-drops-order ()
  (claude-tracker-queue-test--with
   (claude-tracker-state file 1 "next")
   (claude-tracker-state file 1 "doing")
   (should (eq :null (plist-get (aref (claude-tracker-list file nil nil nil 1) 0) :order)))
   (should-error (claude-tracker-move file 1 "up"))))

(ert-deftest claude-tracker-queue-next-carries-the-prepared-agent ()
  (claude-tracker-queue-test--with
   (let ((brief (make-temp-file "brief" nil ".md" "Do the thing\n")))
     (unwind-protect
         (progn
           (dolist (id '(1 2)) (claude-tracker-state file id "next"))
           (claude-tracker-set file 1 "AGENT" "implementer")
           (claude-tracker-set file 1 "BRIEF" brief)
           (claude-tracker-set file 2 "BRIEF" "one line brief")
           (let* ((next (claude-tracker-next file)) (one (aref next 0)) (two (aref next 1)))
             (should (equal "implementer" (plist-get one :agent)))
             (should (equal "Do the thing" (plist-get one :brief)))
             (should (equal brief (plist-get one :brief-file)))
             (should (equal "one line brief" (plist-get two :brief)))
             (should (eq :false (plist-get two :go))))
           (claude-tracker-go file 2)
           (should (equal '(2 1) (claude-tracker-queue-test--ids file)))
           (should (eq t (plist-get (aref (claude-tracker-next file) 0) :go))))
       (delete-file brief)))))

(ert-deftest claude-tracker-queue-next-is-the-managers-but-moves-span-owners ()
  (claude-tracker-queue-test--with
   (dolist (id '(1 2 3)) (claude-tracker-state file id "next"))
   (claude-tracker-set file 2 "OWNER" "mechanic")
   (claude-tracker-set file 2 "QUEUE" "q1796000000-abcd")
   (claude-tracker-set file 3 "OWNER" "manager")
   (should (equal '(1 3) (claude-tracker-queue-test--ids file)))
   (let ((two (aref (claude-tracker-list file nil nil nil 2) 0)))
     (should (equal "mechanic" (plist-get two :owner)))
     (should (equal "q1796000000-abcd" (plist-get two :queue))))
   (claude-tracker-move file 2 "top")
   (should (equal '(1 3) (claude-tracker-queue-test--ids file)))
   (should (equal 1 (plist-get (aref (claude-tracker-list file nil nil nil 2) 0) :order)))))
