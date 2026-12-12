;;; nm-remote-apps-test.el --- A desktop-shaped remote client -*- lexical-binding: t -*-

(require 'ert)
(require 'nm-remote)

(ert-deftest nm-remote-apps-desktop-list ()
  "A non-Android remote adds only the transport's apps to the desktop's."
  (let ((system-type 'gnu/linux) (nm-apps nil))
    (should (equal (nm-remote--apps) '(nm-remote-telemetry nm-remote-update)))))

(ert-deftest nm-remote-apps-android-keeps-phone-shape ()
  (let ((system-type 'android) (nm-apps nil))
    (should (memq 'nm-catchup (nm-remote--apps)))
    (should (memq 'nm-phone-touch (nm-remote--apps)))
    (should (memq 'nm-phone-intent (nm-remote--apps)))
    (should (memq 'nm-phone-push (nm-remote--apps)))))

;;; nm-remote-apps-test.el ends here
