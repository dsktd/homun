;;; claude-remote-home-dictate-test.el --- ERT for the Dictate button -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -l tests/el/claude-remote-home-dictate-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'claude-remote-home)

(ert-deftest claude-remote-home-dictate-in-header ()
  "The compose header offers Dictate, dropped before Attach when narrow."
  (let ((claude-remote-connected t) (claude-remote-home-role "manager"))
    (should (string-match-p "Attach.*Dictate.*Send *\\'"
                            (claude-remote-home--compose-header 100000)))
    (should-not (string-match-p "Dictate" (claude-remote-home--compose-header 1)))))

(ert-deftest claude-remote-home-dictate-raises-keyboard-sends-nothing ()
  "Dictate opens compose, raises the keyboard and sends nothing."
  (let ((claude-remote-home-compose-buffer " *dictate-compose*")
        (composed nil) (keyboard nil) (sent nil))
    (unwind-protect
        (cl-letf (((symbol-function 'claude-remote-home-compose)
                   (lambda () (setq composed t)))
                  ((symbol-function 'frame-toggle-on-screen-keyboard)
                   (lambda (&rest _) (setq keyboard t)))
                  ((symbol-function 'claude-remote-home-send)
                   (lambda () (setq sent t))))
          (claude-remote-home-dictate)
          (should composed)
          (should keyboard)
          (should-not sent))
      (when (get-buffer claude-remote-home-compose-buffer)
        (kill-buffer claude-remote-home-compose-buffer)))))
