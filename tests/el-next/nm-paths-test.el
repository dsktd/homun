;;; nm-paths-test.el --- Paths hang off the workspace root -*- lexical-binding: t -*-

(require 'ert)
(require 'nm-paths)

(defmacro nm-paths-test--with (&rest body)
  "Run BODY with `nm-root' a fresh temporary directory, bound as `root'."
  (declare (indent 0))
  `(let* ((root (directory-file-name (make-temp-file "nmpaths" t))) (nm-root root))
     (unwind-protect (progn ,@body) (delete-directory root t))))

(ert-deftest nm-paths-everything-under-the-root ()
  (nm-paths-test--with
    (should (equal (nm-root-file "a/b") (concat root "/a/b")))
    (should (equal (nm-shim-socket "manager") (concat root "/.services/manager/stream/shim.sock")))
    (should (equal (nm-sessions-socket "mechanic")
                   (concat root "/.services/mechanic/stream/sessions.sock")))
    (should (equal (nm-ui-file "draft") (concat root "/.services/emacs/next/draft.eld")))))

(ert-deftest nm-paths-launcher-prefers-the-tools-checkout ()
  (nm-paths-test--with
    (let ((process-environment (cons "NEOMOON_LAUNCHER=/opt/fresh" process-environment)))
      (should (equal (nm-launcher-file "bin/x") "/opt/fresh/bin/x"))
      (make-directory (concat root "/_tools/homun/bin") t)
      (write-region "" nil (concat root "/_tools/homun/bin/x"))
      (should (equal (nm-launcher-file "bin/x") (concat root "/_tools/homun/bin/x"))))))

(ert-deftest nm-paths-launcher-default-mount ()
  (nm-paths-test--with
    (let ((process-environment (cons "NEOMOON_LAUNCHER" process-environment)))
      (should (equal (nm-launcher-file "run.nu") "/opt/homun-launcher/run.nu")))))

;;; nm-paths-test.el ends here
