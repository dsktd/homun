;;; nm-reload-test.el --- Live reload in dependency order -*- lexical-binding: t -*-

(require 'ert)
(require 'nm-reload)

(defvar nm-reload-test--loads nil "The features loaded, newest first.")

(defun nm-reload-test--write (dir name body)
  "Write DIR/NAME.el whose code is BODY and that records its own load."
  (write-region (format ";;; %s.el -*- lexical-binding: t -*-\n%s\n(push '%s nm-reload-test--loads)\n(provide '%s)\n"
                        name body name name)
                nil (expand-file-name (concat name ".el") dir)))

(defmacro nm-reload-test--with (&rest body)
  "Run BODY with `nm-dir' a temporary tree of three files, bound as `dir'.
nm-rlt-a requires nm-rlt-b, which requires nm-rlt-c."
  (declare (indent 0))
  `(let* ((dir (file-name-as-directory (make-temp-file "nmreload" t))) (nm-dir dir)
          (nm-reload--stamps (make-hash-table :test #'equal)) (nm-reload-test--loads nil)
          (nm-state--docs (make-hash-table :test #'equal)) (nm-state--dirty nil) (nm-state--subs nil)
          (nm-view--live nil) (nm-reload-hook nil))
     (unwind-protect
         (progn (nm-reload-test--write dir "nm-rlt-a" "(require 'nm-rlt-b)")
                (nm-reload-test--write dir "nm-rlt-b" "(require 'nm-rlt-c)")
                (nm-reload-test--write dir "nm-rlt-c" "")
                ,@body)
       (delete-directory dir t))))

(ert-deftest nm-reload-loads-dependencies-first ()
  (nm-reload-test--with
    (should (equal (mapcar #'file-name-base (nm-reload-order (nm-reload-files)))
                   '("nm-rlt-c" "nm-rlt-b" "nm-rlt-a")))))

(ert-deftest nm-reload-only-what-changed ()
  (nm-reload-test--with
    (let ((r (nm-reload)))
      (should (equal (alist-get 'files r) '("nm-rlt-c.el" "nm-rlt-b.el" "nm-rlt-a.el")))
      (should (equal (nm-get "ui/reload" 'state) "done")))
    (should-not (nm-reload-changed))
    (set-file-times (expand-file-name "nm-rlt-b.el" dir) (time-add nil 10))
    (should (equal (nm-reload-changed) (list (expand-file-name "nm-rlt-b.el" dir))))
    (setq nm-reload-test--loads nil)
    (nm-reload)
    (should (equal nm-reload-test--loads '(nm-rlt-b)))))

(ert-deftest nm-reload-a-broken-file-does-not-stop-the-rest ()
  (nm-reload-test--with
    (write-region "(this is not closed" nil (expand-file-name "nm-rlt-b.el" dir))
    (nm-reload-test--write dir "nm-rlt-d" "")
    (let* ((seen nil) (nm-reload-hook (list (lambda (files) (setq seen files))))
           (r (cl-letf (((symbol-function 'display-warning) #'ignore)) (nm-reload))))
      ;; a requires the broken b, so it fails with it; c and d load
      (should (equal (alist-get 'files r) '("nm-rlt-c.el" "nm-rlt-d.el")))
      (should (equal (mapcar #'car (alist-get 'errors r)) '("nm-rlt-b.el" "nm-rlt-a.el")))
      (should (= (length seen) 4))
      (should (equal (nm-get "ui/reload") r))
      ;; the files that failed stay changed until they load
      (should (equal (nm-reload-changed) (mapcar (lambda (f) (expand-file-name f dir))
                                                 '("nm-rlt-a.el" "nm-rlt-b.el")))))))

;;; nm-reload-test.el ends here
