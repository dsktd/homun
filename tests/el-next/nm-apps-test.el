;;; nm-apps-test.el --- Apps: registration and loading -*- lexical-binding: t -*-

(require 'ert)
(require 'nm-apps)
(require 'nm-keys)

(defvar nm-apps-test--loaded nil "The test apps loaded, newest first.")
(defun nm-apps-test--cmd () "An app's command." (interactive))
(defun nm-apps-test--start () "An app's start handler.")

(defmacro nm-apps-test--with (&rest body)
  "Run BODY with no apps, a fresh replica and `nm-dir' a temporary tree, bound as `dir'.
The tree's apps/ holds apps.el (index nm-apt-one) and nm-apt-one, nm-apt-two and nm-diff."
  (declare (indent 0))
  `(let* ((dir (file-name-as-directory (make-temp-file "nmapps" t))) (nm-dir dir)
          (apps (expand-file-name "apps" dir)) (load-path (cons apps load-path))
          (nm-apps-index nil) (nm-apps nil) (nm-apps-disabled nil) (nm-apps--table nil)
          (nm-apps-unavailable nil) (nm-apps-test--loaded nil) (nm-transport 'local)
          (nm-keys--rows nil) (nm-start-hook nil)
          (nm-state--docs (make-hash-table :test #'equal)) (nm-state--dirty nil) (nm-state--subs nil))
     (unwind-protect
         (progn
           (make-directory apps)
           (write-region ";; -*- lexical-binding: t -*-\n(setq nm-apps-index '(nm-apt-one))\n" nil (expand-file-name "apps.el" apps))
           (dolist (name '("nm-apt-one" "nm-apt-two" "nm-diff"))
             (write-region (format ";; -*- lexical-binding: t -*-\n(push '%s nm-apps-test--loaded)\n(provide '%s)\n" name name)
                           nil (expand-file-name (concat name ".el") apps)))
           ,@body)
       (nm-apps-test--forget)
       (delete-directory dir t))))

(defun nm-apps-test--forget ()
  "Forget that the test apps were loaded."
  (dolist (f '(nm-apt-one nm-apt-two nm-diff)) (setq features (delq f features))))

(defvar nm-start-hook)

(ert-deftest nm-apps-app-wires-its-commands-and-points ()
  (nm-apps-test--with
    (cl-letf (((symbol-function 'nm-keys-bind) #'ignore))
      (nm-app apt-test
        :commands ((nm-apps-test--cmd "x" "tools" main))
        :points ((nm-start-hook . nm-apps-test--start))))
    (should (equal (nm-keys-rows "tools") '((nm-apps-test--cmd "x" "tools" main))))
    (should (memq #'nm-apps-test--start nm-start-hook))
    (should (assq 'apt-test nm-apps--table))))

(ert-deftest nm-apps-refuses-a-hook-core-does-not-offer ()
  (nm-apps-test--with
    (should-error (nm-apps-register 'apt-bad '(:points ((after-save-hook . ignore))))
                  :type 'user-error)
    (should-not (assq 'apt-bad nm-apps--table))))

(ert-deftest nm-apps-load-index-extra-and-disabled ()
  (nm-apps-test--with
    (let ((nm-apps '(nm-apt-two nm-apt-one)))
      (nm-apps-load))
    (should (equal (reverse nm-apps-test--loaded) '(nm-apt-one nm-apt-two)))
    (setq nm-apps-test--loaded nil)
    (nm-apps-test--forget)
    (let ((nm-apps '(nm-apt-two)) (nm-apps-disabled '(nm-apt-one)))
      (nm-apps-load))
    (should (equal nm-apps-test--loaded '(nm-apt-two)))))

(ert-deftest nm-apps-remote-leaves-out-what-needs-host-files ()
  (nm-apps-test--with
    (let ((nm-apps '(nm-diff)) (nm-transport 'remote))
      (nm-apps-load))
    (should-not (memq 'nm-diff nm-apps-test--loaded))
    (should (memq 'nm-apt-one nm-apps-test--loaded))
    (should (equal (nm-get "ui/apps")
                   '((nm-diff . "not available remotely: needs host files (reads the edited file)"))))
    (should-not (nm-apps-why-not 'nm-apt-one))))

;;; nm-apps-test.el ends here
