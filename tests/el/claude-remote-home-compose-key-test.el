;;; claude-remote-home-compose-key-test.el --- ERT: C-c C-c in compose -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -l tests/el/claude-remote-home-compose-key-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'claude-compose)
(require 'claude-remote-home)

(ert-deftest claude-remote-home-compose-cc-is-send ()
  "Desktop and phone share one C-c C-c entry; the phone's runs its Send."
  (should (eq 'claude-compose-send (lookup-key claude-compose-mode-map (kbd "C-c C-c"))))
  (let ((claude-remote-home-compose-buffer " *cc-test*"))
    (unwind-protect
        (with-current-buffer (claude-remote-home--compose-buffer)
          (should (eq 'claude-remote-home-send (key-binding (kbd "C-c C-c")))))
      (kill-buffer claude-remote-home-compose-buffer))))
