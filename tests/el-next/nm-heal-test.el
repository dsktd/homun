;;; nm-heal-test.el --- tests of nm-heal and nm-reload -*- lexical-binding: t -*-

(require 'ert)
(require 'nm-heal)

(defmacro nm-heal-test-with (&rest body)
  "Run BODY with a fresh error file, a fresh table and a recording emitter."
  (declare (indent 0))
  `(let* ((dir (make-temp-file "nmheal" t))
          (nm-heal-file (expand-file-name "errors.jsonl" dir))
          (nm-heal--seen (make-hash-table :test #'equal))
          (nm-heal--busy nil) (nm-heal--failures 0) (nm-heal--last-load nil)
          (nm-heal-signal-hook nil) (events nil) (nm-heal--patches nil)
          (nm-heal-emit-function (lambda (k d) (push (cons k d) events))))
     (unwind-protect (progn ,@body) (delete-directory dir t))))

(defun nm-heal-test-lines ()
  "The lines of the error file."
  (and (file-exists-p nm-heal-file)
       (split-string (with-temp-buffer (insert-file-contents nm-heal-file) (buffer-string))
                     "\n" t)))

(ert-deftest nm-heal-one-signal-per-signature ()
  (nm-heal-test-with
    (let (hooked)
      (add-hook 'nm-heal-signal-hook (lambda (r) (push r hooked)))
      (dotimes (i 5) (nm-heal-report 'error "cmd" (format "boom %d at 0x%x" i i)))
      (should (= (length hooked) 1))
      (should (= (length events) 1))
      (should (equal (caar events) "error.new"))
      (should (= (length (nm-heal-test-lines)) 1))
      (should (= (plist-get (car (nm-heal-list)) :count) 5))
      (nm-heal-report 'error "cmd" "another")
      (should (= (length hooked) 2)))))

(ert-deftest nm-heal-user-input-is-not-an-error ()
  (should (nm-heal-user-input-p '(quit) ""))
  (should (nm-heal-user-input-p '(minibuffer-quit) nil))
  (should (nm-heal-user-input-p '(text-read-only) ""))
  (should (nm-heal-user-input-p '(error "Non-character input-event") "Error running timer"))
  (should (nm-heal-user-input-p '(beginning-of-buffer) ""))
  (should (nm-heal-user-input-p '(end-of-buffer) nil))
  (should (nm-heal-user-input-p '(user-error "Nope") ""))
  (should (nm-heal-user-input-p '(mark-inactive) nil))
  (should (nm-heal-user-input-p '(error "Kill ring is empty") ""))
  (should (nm-heal-user-input-p '(buffer-read-only) ""))
  (should-not (nm-heal-user-input-p '(user-error "Nope") "Error running timer"))
  (should-not (nm-heal-user-input-p '(error "Kill ring is empty") "Error running timer"))
  (should-not (nm-heal-user-input-p '(error "Other") ""))
  (should-not (nm-heal-user-input-p '(end-of-buffer) "Error running timer"))
  (should-not (nm-heal-user-input-p '(text-read-only) "Error running timer"))
  (should-not (nm-heal-user-input-p '(void-function foo) "")))

(ert-deftest nm-heal-command-error-skips-quit ()
  (nm-heal-test-with
    (let ((nm-heal--previous-error-function #'ignore))
      (nm-heal--command-error '(quit) "" nil)
      (should-not (nm-heal-test-lines))
      (nm-heal--command-error '(void-function foo) "" nil)
      (should (nm-heal-test-lines)))))

(ert-deftest nm-heal-tenth-is-written-again ()
  (nm-heal-test-with
    (dotimes (_ 10) (nm-heal-report 'error "cmd" "same"))
    (should (= (length (nm-heal-test-lines)) 2))))

(ert-deftest nm-heal-detects-a-failed-job-warning ()
  (nm-heal-test-with
    (nm-heal-start)
    (unwind-protect
        (progn (display-warning 'nm-sched "job x failed" :error)
               (display-warning 'bytecomp "docstring" :error)
               (display-warning 'nm-sched "minor" :warning)
               (should (= (length (nm-heal-list)) 1)))
      (nm-heal-stop))))

(ert-deftest nm-heal-ops-and-blocks ()
  (nm-heal-test-with
    (nm-heal--op 'late '((op . "say") (text . "secret")))
    (nm-heal--inline 'link "bad")
    (should (= (length (nm-heal-list)) 2))
    (should-not (string-match-p "secret" (car (nm-heal-test-lines))))))

(ert-deftest nm-heal-patch-only-its-target ()
  (nm-heal-test-with
    (let ((file (expand-file-name "p.el" dir)))
      (defun nm-heal-test-fn () 1)
      (with-temp-file file (insert "(defun nm-heal-test-fn () 2)\n"))
      (should (equal (nm-heal-patch-apply "p1" file "nm-heal-test-fn") "p1"))
      (should (= (nm-heal-test-fn) 2))
      (should (equal (nm-heal-patch-ids) '("p1")))
      (nm-heal-patch-undo "p1")
      (should (= (nm-heal-test-fn) 1))
      (with-temp-file file (insert "(defun nm-heal-test-fn () 2)\n(delete-file \"x\")\n"))
      (should-error (nm-heal-patch-apply "p2" file "nm-heal-test-fn") :type 'user-error)
      (should-error (nm-heal-patch-apply "p3" file "other-fn") :type 'user-error))))

(ert-deftest nm-heal-injected-error-signal-patch-reload ()
  "An error in a function of the tree is one signal, then a patch, then a reload."
  (nm-heal-test-with
    (let ((nm-reload--stamps (make-hash-table :test #'equal))
          (file (expand-file-name "nm-inj.el" dir)) (nm-dir (file-name-as-directory dir)))
      (with-temp-file file (insert "(defun nm-inj () (error \"injected\"))\n(provide 'nm-inj)\n"))
      (nm-reload (list file))
      (should-error (nm-inj))
      (nm-heal-report 'error "nm-inj" "injected" '(nm-inj))
      (nm-heal-report 'error "nm-inj" "injected" '(nm-inj))
      (should (= (length (nm-heal-test-lines)) 1))
      (let ((patch (expand-file-name "patch.el" dir)))
        (with-temp-file patch (insert "(defun nm-inj () 'guarded)\n"))
        (nm-heal-patch-apply "i1" patch "nm-inj")
        (should (eq (nm-inj) 'guarded)))
      (with-temp-file file (insert "(defun nm-inj () 'fixed)\n(provide 'nm-inj)\n"))
      (set-file-times file (time-add (current-time) 5))
      (should (equal (alist-get 'files (nm-reload (list file))) '("nm-inj.el")))
      (should (eq (nm-inj) 'fixed)))))

(ert-deftest nm-reload-order-puts-requires-first ()
  (let* ((dir (make-temp-file "nmord" t))
         (a (expand-file-name "nm-a.el" dir)) (b (expand-file-name "nm-b.el" dir)))
    (unwind-protect
        (progn (with-temp-file a (insert "(require 'nm-b)\n"))
               (with-temp-file b (insert "(provide 'nm-b)\n"))
               (should (equal (nm-reload-order (list a b)) (list b a)))
               (should (equal (nm-reload-order (list b a)) (list b a))))
      (delete-directory dir t))))

(ert-deftest nm-reload-marks-views-dirty ()
  (let ((nm-state--docs (make-hash-table :test #'equal)) (nm-state--dirty nil)
        (nm-state--subs nil) (nm-reload--stamps (make-hash-table :test #'equal)))
    (nm-defview rl-test :reads '(nil) :nodes (lambda (_) (list (cons 'a (format "%s" (nm-get "k")))))
      :draw (lambda (d _) d))
    (nm-state-load "k" "1")
    (let ((buf (nm-view-open 'rl-test)))
      (unwind-protect
          (progn (with-current-buffer buf (setq nm-view--dirty nil))
                 (nm-reload--redraw)
                 (should (buffer-live-p buf)))
        (kill-buffer buf)))))

(provide 'nm-heal-test)
;;; nm-heal-test.el ends here
