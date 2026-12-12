;;; nm-settings-test.el --- The settings page and its one door -*- lexical-binding: t -*-

(require 'ert)
(require 'nm-settings)

(defcustom nm-settings-test-knob 3 "A knob for the tests.\nSecond line." :type 'integer :group 'nm)

(defmacro nm-settings-test--with (&rest body)
  "Run BODY with a fresh replica, a temporary root and the knob at its default."
  (declare (indent 0))
  `(let* ((nm-state--docs (make-hash-table :test #'equal)) (nm-state--dirty nil) (nm-state--subs nil)
          (nm-root (make-temp-file "nmsettings" t)))
     (unwind-protect (progn (set-default 'nm-settings-test-knob 3) ,@body)
       (set-default 'nm-settings-test-knob 3)
       (delete-directory nm-root t))))

(ert-deftest nm-settings-row-of-a-defcustom ()
  (nm-settings-test--with
    (should (memq 'nm-settings-test-knob (nm-settings-vars)))
    (let ((row (seq-find (lambda (r) (equal (alist-get 'var r) "nm-settings-test-knob"))
                         (nm-settings-rows))))
      (should (equal (alist-get 'value row) 3))
      (should (equal (alist-get 'default row) 3))
      (should (equal (alist-get 'type row) "integer"))
      (should (equal (alist-get 'doc row) "A knob for the tests.")))))

(ert-deftest nm-settings-set-keeps-and-reset-forgets ()
  (nm-settings-test--with
    (nm-settings-set 'nm-settings-test-knob 7)
    (should (= nm-settings-test-knob 7))
    (should (equal (nm-get "ui/settings") '((nm-settings-test-knob . 7))))
    (nm-settings-set 'nm-settings-test-knob nil t)
    (should (= nm-settings-test-knob 3))
    (should-not (nm-get "ui/settings"))))

(ert-deftest nm-settings-refuses-a-stranger ()
  (nm-settings-test--with
    (should-error (nm-settings-set 'fill-column 1) :type 'user-error)
    (should-not (nm-get "ui/settings"))))

(ert-deftest nm-settings-survive-a-restart ()
  (nm-settings-test--with
    (cl-letf (((symbol-function 'nm-region-default) #'ignore))
      (nm-settings-restore)
      (nm-settings-set 'nm-settings-test-knob 9)
      (should (file-exists-p (nm-ui-file "settings")))
      ;; a new run: fresh replica, the knob back at its default
      (setq nm-state--docs (make-hash-table :test #'equal) nm-state--subs nil)
      (set-default 'nm-settings-test-knob 3)
      (nm-settings-restore)
      (should (= nm-settings-test-knob 9)))))

;;; nm-settings-test.el ends here
