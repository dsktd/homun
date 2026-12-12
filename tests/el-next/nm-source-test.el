;;; nm-source-test.el --- the file sources, read from fixtures captured from the data files -*- lexical-binding: t -*-

(require 'ert)
(require 'nm-source)

(defconst nm-source-test--root
  (expand-file-name "fixtures/board/root" (file-name-directory (or load-file-name buffer-file-name)))
  "A workspace root with the three data files, trimmed copies of the live ones.")

(defmacro nm-source-test--with (&rest body)
  "Run BODY on a fresh replica with `nm-root' on the fixtures."
  `(let ((nm-root nm-source-test--root) (nm-state--docs (make-hash-table :test #'equal))
         (nm-state--dirty nil) (nm-state--subs nil))
     ,@body))

(ert-deftest nm-source-reads-the-task-store-oldest-first ()
  (nm-source-test--with
   (nm-source-read "tasks")
   (should (equal (mapcar (lambda (r) (alist-get 'id r)) (nm-get "tasks"))
                  '("agent-lost-1" "build-neomacs-1" "cmd-behaviour-1")))
   (should (equal (nm-get "tasks" 2 'state) "running"))))

(ert-deftest nm-source-reads-the-queue-in-order ()
  (nm-source-test--with
   (nm-source-read "queue")
   (should (equal (mapcar (lambda (e) (alist-get 'id e)) (nm-get "queue")) '("102" "101" "104")))
   (should (equal (nm-get "queue" 0 'title) "Fix the retry loop"))
   (should (eq (nm-get "queue" 0 'go) t))
   (should (equal (nm-get "queue" 1 'title) "Port the examples page"))
   (should (equal (nm-get "queue" 1 'agent) "implementer"))
   (should (equal (nm-get "queue" 1 'repo) "context"))
   (should (equal (nm-get "queue" 2 (quote repo)) "wrapper"))
   (should (equal (nm-get "queue" 2 (quote owner)) "mechanic extra"))))

(ert-deftest nm-source-reads-usage-without-the-series ()
  (nm-source-test--with
   (nm-source-read "usage")
   (should (equal (nm-get "usage" 'five_hour 'used) 25.0))
   (should (equal (nm-get "usage" 'mode) "hold"))
   (should-not (nm-get "usage" 'series))))

(ert-deftest nm-source-a-missing-file-is-an-empty-document ()
  (nm-source-test--with
   (let ((nm-root "/nonexistent-root"))
     (nm-source-read "queue")
     (should-not (nm-get "queue"))
     (should (member "queue" (nm-state-keys))))))

(ert-deftest nm-source-a-change-notifies-the-subscriber-once ()
  (nm-source-test--with
   (let (seen)
     (nm-subscribe '("queue") (lambda (paths) (push paths seen)))
     (nm-source-read "queue")
     (should (= 1 (length seen))))))

(ert-deftest nm-source-reads-the-reviews-as-written ()
  (nm-source-test--with
   (nm-source-read "reviews")
   (should (equal (mapcar (lambda (e) (alist-get 'id e)) (nm-get "reviews")) '("r1" "r2")))
   (should (equal (nm-get "reviews" 0 'decisions 0 'options) '("yes" "no")))
   (should-not (nm-get "reviews" 0 'decisions 0 'chosen))))

(ert-deftest nm-source-reads-the-pending-questions-oldest-first ()
  (nm-source-test--with
   (nm-source-read "questions")
   (should (equal (mapcar (lambda (e) (alist-get 'id e)) (nm-get "questions")) '("792132dc" "f309f1f8")))
   (should (equal (nm-get "questions" 1 'options) '("Noted" "Discuss")))))

(provide 'nm-source-test)
;;; nm-source-test.el ends here
