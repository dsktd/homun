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
         (nm-remote-link-url "u") (nm-remote-link-key "k")
         nm-remote--saved nm-remote-test--calls)
     (cl-letf (((symbol-function 'nm-remote--evil) #'ignore)
               ((symbol-function 'claude-transcript--resized) #'ignore)
               ((symbol-function 'claude-remote--close-pills) #'ignore)
               ((symbol-function 'claude-remote-home-draw) #'ignore)
               ((symbol-function 'claude-remote-home)
                (lambda () (push 'home nm-remote-test--calls)))
               ((symbol-function 'nm-start)
                (lambda (&rest _) (push 'start nm-remote-test--calls)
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
       (let ((nm-roles nil) (nm-transport 'remote)) (nm-stop)))
     (should (memq #'claude-transcript--resized window-size-change-functions))
     (should (memq #'claude-remote--close-pills window-configuration-change-hook))
     (should (equal claude-remote-connected-hook '(claude-remote-home-draw)))
     (should (memq 'home nm-remote-test--calls))
     (should-not nm-remote--saved)
     (should (= 2 (length (window-list)))))))

(ert-deftest nm-remote-without-an-old-client-changes-nothing ()
  (let ((nm-remote-link-url "u") (nm-remote-link-key "k") nm-remote--saved)
    (cl-letf (((symbol-function 'nm-start) #'ignore))
      (unwind-protect
          (progn (nm-remote)
                 (should-not (plist-get nm-remote--saved :hooks)))
        (advice-remove 'nm-stop #'nm-remote--resume)))))

(ert-deftest nm-remote-evil-absent-is-quiet ()
  "Without evil on the load path the client starts as before."
  (cl-letf (((symbol-function 'locate-library) (lambda (&rest _) nil)))
    (should-not (nm-remote--evil))))

(ert-deftest nm-remote-evil-rebinds-leader ()
  "With evil found, it is turned on and the leader rebound."
  (let (calls)
    (cl-letf (((symbol-function 'locate-library) (lambda (&rest _) "evil.el"))
              ((symbol-function 'require) (lambda (&rest _) t))
              ((symbol-function 'evil-mode) (lambda (&rest _) (push 'mode calls)))
              ((symbol-function 'nm-keys-bind) (lambda () (push 'bind calls))))
      (should (nm-remote--evil))
      (should (equal calls '(bind mode)))
      (should (eq evil-undo-system 'undo-redo)))))

(ert-deftest nm-remote-roles-follow-the-ones-that-run ()
  "The gateway's list is followed, the manager always; a role gone is dropped."
  (let ((nm-roles '("manager")) nm-board-roles connected dropped)
    (cl-letf (((symbol-function 'nm-shim-connect) (lambda (r &rest _) (push r connected)))
              ((symbol-function 'nm-shim-disconnect) (lambda (r) (push r dropped))))
      (nm-remote--roles-sync '("scout" "manager"))
      (should (equal nm-roles '("manager" "scout")))
      (should (equal connected '("scout")))
      (should (equal nm-board-roles nm-roles))
      (nm-remote--roles-sync nil)
      (should (equal nm-roles '("manager")))
      (should (equal dropped '("scout"))))))

(ert-deftest nm-remote-roles-ask-reads-the-reply-and-asks-again ()
  (let* ((nm-roles '("manager")) nm-board-roles asked deferred
         (nm-remote-link-request-function
         (lambda (_m path _b _s cb)
           (push path asked) (funcall cb '(200 . ("{\"roles\":[\"scout\"]}" . ""))))))
    (cl-letf (((symbol-function 'nm-shim-connect) #'ignore)
              ((symbol-function 'nm-shim-disconnect) #'ignore)
              ((symbol-function 'nm-defer)
               (lambda (_f secs name) (push (cons secs name) deferred))))
      (nm-remote--roles-ask)
      (should (equal asked '("roles")))
      (should (equal nm-roles '("manager" "scout")))
      (should (equal deferred (list (cons nm-remote-roles-every 'nm-remote-roles)))))))


(ert-deftest nm-remote-host-buttons-send-the-gateway-actions ()
  ;; The old phone's Recreate and Live, as a head of the settings page.
  (let (sent)
    (cl-letf (((symbol-function 'nm-remote-link-act) (lambda (a) (push a sent))))
      (let ((head (nm-remote--host-head)))
        (dolist (label '("Recreate" "Live on" "Live off"))
          (should (string-match-p (regexp-quote label) head))))
      (nm-remote-host-act "live" '((action . "off")))
      (nm-remote-host-act "recreate"))
    (should (equal (mapcar (lambda (a) (alist-get 'kind a)) sent) '("recreate" "live")))
    (should (equal (alist-get 'args (cadr sent)) '((action . "off"))))
    (should (string-match-p "\"args\":{}" (json-serialize (car sent))))))

;;; nm-remote-test.el ends here

(ert-deftest nm-remote-enables-the-desk-theme-over-a-theme-already-on ()
  (nm-remote-test--with-old-client
   (let ((custom-enabled-themes '(wombat)) (enabled nil) (default-frame-alist nil))
     (cl-letf (((symbol-function 'enable-theme) (lambda (theme) (push theme enabled)))
               ((symbol-function 'nm-remote--roles-ask) #'ignore)
               ((symbol-function 'nm-remote--cache) #'ignore))
       (ignore-errors (nm-remote))
       (should (memq 'nm-desk enabled))))))

(ert-deftest nm-remote-chrome-sets-the-font-only-when-installed ()
  (let ((default-frame-alist nil) (set nil))
    (cl-letf (((symbol-function 'display-graphic-p) (lambda (&rest _) t))
              ((symbol-function 'set-frame-font) (lambda (f &rest _) (push f set)))
              ((symbol-function 'menu-bar-mode) #'ignore)
              ((symbol-function 'font-family-list) (lambda (&rest _) '("Other"))))
      (nm-remote--chrome)
      (should-not (assq 'font default-frame-alist)))
    (cl-letf (((symbol-function 'display-graphic-p) (lambda (&rest _) t))
              ((symbol-function 'set-frame-font) (lambda (f &rest _) (push f set)))
              ((symbol-function 'menu-bar-mode) #'ignore)
              ((symbol-function 'font-family-list) (lambda (&rest _) '("JetBrains Mono"))))
      (nm-remote--chrome)
      (should (equal (alist-get 'font default-frame-alist) "JetBrains Mono-11")))))
