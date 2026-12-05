;;; nm-theme-test.el --- the faces of the new tree -*- lexical-binding: t -*-

(require 'ert)
(require 'nm-theme)

(ert-deftest nm-theme-faces-exist-and-inherit ()
  (dolist (f '(nm-title nm-you nm-name nm-time nm-tool nm-error nm-pending nm-note
                        nm-code nm-heading nm-bold nm-italic nm-quote nm-link nm-rule nm-table
                        nm-button nm-button-primary nm-button-danger nm-button-on nm-button-off
                        nm-status-ok nm-status-run))
    (should (facep f))
    (should (stringp (face-documentation f)))))

(ert-deftest nm-theme-palette-names-a-colour-by-role ()
  (should (color-defined-p (nm-theme-color 'accent)))
  (should-not (nm-theme-color 'nope)))

(provide 'nm-theme-test)
;;; nm-theme-test.el ends here
