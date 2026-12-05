;;; nm-remote-test.el --- nm-remote beside the old client -*- lexical-binding: t -*-

(require 'ert)
(require 'nm-remote)

(defvar claude-remote-connected-hook nil "Stub of the old client's hook.")
(defvar nm-remote-test--calls nil "What the stubbed `nm-start' and home did.")

(defun nm-remote-test--old-layout (&rest _) "Stub of an old layout hook.")

(defmacro nm-remote-test--with-old-client (&rest body)
  "Run BODY with a stubbed old client on its hooks and a stubbed `nm-start'."
  `(let ((window-size-change-functions
          (cons #'claude-transcript--resized window-size-change-functions))
         (window-configuration-change-hook
          (cons #'claude-remote--close-pills window-configuration-change-hook))
         (claude-remote-connected-hook '(claude-remote-home-draw))
         (nm-phone-link-url "u") (nm-phone-link-key "k")
         nm-remote--saved nm-remote-test--calls)
     (cl-letf (((symbol-function 'claude-transcript--resized) #'ignore)
               ((symbol-function 'claude-remote--close-pills) #'ignore)
               ((symbol-function 'claude-remote-home-draw) #'ignore)
               ((symbol-function 'claude-remote-home)
                (lambda () (push 'home nm-remote-test--calls)))
               ((symbol-function 'nm-start)
                (lambda () (push 'start nm-remote-test--calls)
                  (split-window-right))))
       (unwind-protect (progn ,@body)
         (advice-remove 'nm-stop #'nm-remote--resume)))))

(ert-deftest nm-remote-takeover-suspends-the-old-client ()
  (nm-remote-test--with-old-client
   (save-window-excursion
     (delete-other-windows)
     (split-window-below)
     (nm-remote)
     (should-not (memq #'claude-transcript--resized window-size-change-functions))
     (should-not (memq #'claude-remote--close-pills
                       window-configuration-change-hook))
     (should-not claude-remote-connected-hook)
     (should (= 2 (length (window-list)))))))

(ert-deftest nm-remote-twice-keeps-the-first-save ()
  (nm-remote-test--with-old-client
   (save-window-excursion
     (nm-remote)
     (let ((saved nm-remote--saved))
       (nm-remote)
       (should (eq saved nm-remote--saved))
       (should (= 1 (length (seq-filter
                             (lambda (h) (eq (cdr h) 'claude-remote-home-draw))
                             (plist-get saved :hooks)))))))))

(ert-deftest nm-remote-stop-gives-the-frame-back ()
  (nm-remote-test--with-old-client
   (save-window-excursion
     (delete-other-windows)
     (split-window-below)
     (nm-remote)
     (cl-letf (((symbol-function 'nm-source-stop) #'ignore)
               ((symbol-function 'nm-heal-stop) #'ignore))
       (let ((nm-roles nil) (nm-local nil)) (nm-stop)))
     (should (memq #'claude-transcript--resized window-size-change-functions))
     (should (memq #'claude-remote--close-pills window-configuration-change-hook))
     (should (equal claude-remote-connected-hook '(claude-remote-home-draw)))
     (should (memq 'home nm-remote-test--calls))
     (should-not nm-remote--saved)
     (should (= 2 (length (window-list)))))))

(ert-deftest nm-remote-without-an-old-client-changes-nothing ()
  (let ((nm-phone-link-url "u") (nm-phone-link-key "k") nm-remote--saved)
    (cl-letf (((symbol-function 'nm-start) #'ignore))
      (unwind-protect
          (progn (nm-remote)
                 (should-not (plist-get nm-remote--saved :hooks)))
        (advice-remove 'nm-stop #'nm-remote--resume)))))

;;; nm-remote-test.el ends here
