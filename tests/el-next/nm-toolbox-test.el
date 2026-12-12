;;; nm-toolbox-test.el --- the tools menu and its digest, report, services -*- lexical-binding: t -*-

(require 'ert)
(require 'nm-toolbox)

(defmacro nm-toolbox-test--with (&rest body)
  "Run BODY with fresh state and `find-file-other-window' recording to VISITED."
  `(let ((nm-state--docs (make-hash-table :test #'equal)) (nm-state--dirty nil) (nm-state--subs nil)
         visited)
     (cl-letf (((symbol-function 'find-file-other-window) (lambda (f) (setq visited f))))
       ,@body)))

(ert-deftest nm-toolbox-digest-opens-the-newest ()
  (nm-toolbox-test--with
   (nm-state-load "digests" '("2026-12-04.md" "2026-12-05.md"))
   (nm-toolbox-digest)
   (should (equal visited (expand-file-name "2026-12-05.md" (nm-toolbox--digest-dir))))))

(ert-deftest nm-toolbox-report-opens-the-newest-or-says-none ()
  (nm-toolbox-test--with
   (should-error (nm-toolbox-report) :type 'user-error)
   (nm-state-load "reports" '("a.md" "b.md"))
   (nm-toolbox-report)
   (should (equal visited (expand-file-name "b.md" (nm-toolbox--report-dir))))))

(ert-deftest nm-toolbox-readers-keep-only-their-files ()
  (let ((dir (make-temp-file "nm-toolbox" t)))
    (unwind-protect
        (progn (dolist (f '("2026-12-05.md" "notes.txt" "x.md")) (write-region "" nil (expand-file-name f dir)))
               (should (equal (nm-toolbox--digests dir) '("2026-12-05.md")))
               (should (equal (nm-toolbox--reports dir) '("2026-12-05.md" "x.md"))))
      (delete-directory dir t))))

(ert-deftest nm-toolbox-services-shows-the-list ()
  (cl-letf (((symbol-function 'nm-proc-run)
             (lambda (argv cb) (should (equal argv '("claude-services" "list"))) (funcall cb 0 "proxy up\n")))
            ((symbol-function 'display-buffer) #'ignore))
    (nm-toolbox-services)
    (should (equal (with-current-buffer "*nm:services*" (buffer-string)) "proxy up\n"))))

(ert-deftest nm-toolbox-rows-are-in-the-tools-menu ()
  (let ((keys (mapcar (lambda (s) (plist-get (cdr s) :key)) (nm-keys--tool-suffixes nil))))
    (dolist (k '("g" "M" "e")) (should (member k keys)))))

(provide 'nm-toolbox-test)
;;; nm-toolbox-test.el ends here
