;;; claude-reload-test.el --- live reload loads compiled code  -*- lexical-binding: t; -*-

(require 'ert)
(require 'claude-reload)

(ert-deftest claude-reload-load-compiles ()
  "A reloaded file's functions are byte-compiled, not interpreted."
  (let ((src (make-temp-file "reload-src-" nil ".el"
                             ";;; -*- lexical-binding: t; -*-\n(defun claude-reload-test--f (x) (1+ x))\n")))
    (unwind-protect
        (progn (claude-reload--load src)
               (should (= (claude-reload-test--f 1) 2))
               (should (compiled-function-p (symbol-function 'claude-reload-test--f))))
      (delete-file src))))

(ert-deftest claude-reload-load-falls-back-to-source ()
  "A file that does not compile still loads from source."
  (let ((src (make-temp-file "reload-src-" nil ".el"
                             ";;; -*- lexical-binding: t; -*-\n(defvar claude-reload-test--v 7)\n(defmacro claude-reload-test--m () (error \"no\"))\n(defun claude-reload-test--g () claude-reload-test--v)\n(claude-reload-test--g)\n")))
    (unwind-protect
        (progn (cl-letf (((symbol-function 'byte-compile-file) (lambda (&rest _) nil)))
                 (claude-reload--load src))
               (should (= (claude-reload-test--g) 7)))
      (delete-file src))))

;; The child is this Emacs in batch, so the async compile runs under ert too.
(ert-deftest claude-reload-compile-async-loads ()
  "A file compiled in a child process loads compiled."
  (let ((src (make-temp-file "reload-src-" nil ".el"
                             ";;; -*- lexical-binding: t; -*-\n(defun claude-reload-test--h (x) (* 2 x))\n"))
        (got 'pending))
    (unwind-protect
        (progn (claude-reload--compile-async src (lambda (elc) (setq got elc)))
               (with-timeout (60 (ert-fail "no compile"))
                 (while (eq got 'pending) (accept-process-output nil 0.1)))
               (should (stringp got))
               (claude-reload--finish src got)
               (should (= (claude-reload-test--h 2) 4))
               (should (compiled-function-p (symbol-function 'claude-reload-test--h))))
      (delete-file src))))

;;; user config dirs

(defvar claude-reload-test--count 0)
(defvar claude-reload-test--val 0)

(defmacro claude-reload-test--user-dir (var &rest body)
  `(let* ((,var (make-temp-file "user-cfg-" t))
          (neomoon-user-config-dirs (list ,var))
          (claude-reload--watches nil) (claude-reload--user-forms nil))
     (unwind-protect (progn ,@body) (delete-directory ,var t))))

(defun claude-reload-test--wait (pred)
  (with-timeout (60 (ert-fail "timeout"))
    (while (not (funcall pred)) (accept-process-output nil 0.1))))

(ert-deftest claude-reload-user-dir-matches ()
  "A .el file in a user config dir is watched; one elsewhere is not."
  (claude-reload-test--user-dir dir
    (should (claude-reload--matches-p (expand-file-name "init.el" dir)))
    (should-not (claude-reload--matches-p (expand-file-name "init.txt" dir)))
    (should-not (claude-reload--matches-p "/tmp/elsewhere/init.el"))))

(ert-deftest claude-reload-user-dir-watched ()
  "`claude-reload-start' adds a watch for each user config dir."
  (claude-reload-test--user-dir dir
    (let (dirs)
      (cl-letf (((symbol-function 'file-notify-add-watch)
                 (lambda (d &rest _) (push d dirs) d))
                ((symbol-function 'file-notify-rm-watch) #'ignore))
        (let ((claude-reload-files nil)) (claude-reload-start)))
      (should (member (file-name-as-directory dir) dirs)))))

(ert-deftest claude-reload-user-file-loads ()
  "A changed user file is compiled in a batch check then loaded."
  (claude-reload-test--user-dir dir
    (let ((f (expand-file-name "mine.el" dir)))
      (write-region ";;; -*- lexical-binding: t; -*-\n(defvar claude-reload-test--u 41)\n" nil f)
      (claude-reload-file-async f)
      (claude-reload-test--wait (lambda () (boundp 'claude-reload-test--u)))
      (should (= claude-reload-test--u 41)))))

(ert-deftest claude-reload-user-error-reported-not-fatal ()
  "A user file that fails to load goes to errwatch with its name; no error escapes."
  (claude-reload-test--user-dir dir
    (let ((f (expand-file-name "bad.el" dir)) seen)
      (write-region ";;; -*- lexical-binding: t; -*-\n(error \"boom\")\n" nil f)
      (cl-letf (((symbol-function 'claude-errwatch-record)
                 (lambda (kind source data &rest _) (push (list kind source data) seen))))
        (claude-reload-file-async f)
        (claude-reload-test--wait (lambda () seen)))
      (should (string-match-p "bad\\.el" (format "%S" seen))))))

(ert-deftest claude-reload-user-init-reloads-changed-forms-only ()
  "Only the changed top-level forms of init.el are evaluated again."
  (claude-reload-test--user-dir dir
    (let ((f (expand-file-name "init.el" dir)))
      (setq claude-reload-test--count 0 claude-reload-test--val 1)
      (write-region ";;; -*- lexical-binding: t; -*-\n(setq claude-reload-test--count (1+ claude-reload-test--count))\n(setq claude-reload-test--val 1)\n" nil f)
      (claude-reload--snapshot f)
      (write-region ";;; -*- lexical-binding: t; -*-\n(setq claude-reload-test--count (1+ claude-reload-test--count))\n(setq claude-reload-test--val 2)\n" nil f)
      (claude-reload-file-async f)
      (claude-reload-test--wait (lambda () (= claude-reload-test--val 2)))
      (should (= claude-reload-test--count 0)))))

(ert-deftest claude-reload-user-init-without-snapshot-loads-whole ()
  "Without a snapshot init.el loads whole."
  (claude-reload-test--user-dir dir
    (let ((f (expand-file-name "init.el" dir)))
      (setq claude-reload-test--count 0)
      (write-region ";;; -*- lexical-binding: t; -*-\n(setq claude-reload-test--count (1+ claude-reload-test--count))\n" nil f)
      (claude-reload-file-async f)
      (claude-reload-test--wait (lambda () (= claude-reload-test--count 1))))))

;;; claude-reload-test.el ends here
