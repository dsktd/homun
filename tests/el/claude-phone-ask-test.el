;;; claude-phone-ask-test.el --- ERT: the phone's confirm question is drawn -*- lexical-binding: t -*-

(require 'ert)
(require 'claude)
(require 'claude-phone)
(require 'claude-remote)

(ert-deftest claude-phone-ask-confirm-draws-its-body ()
  "A confirm shows its question and Yes/No in the window body, not the header.
`claude-remote--asking-open-p' agrees with what is drawn."
  (save-window-excursion
    (unwind-protect
        (progn
          (claude-phone-confirm "Send the compose from 10:00 anyway?" #'ignore)
          (let ((window (get-buffer-window claude-phone-ask-buffer)))
            (should window)
            (should (> (window-body-height window) 0))
            (with-current-buffer claude-phone-ask-buffer
              (should (string-match-p "Send the compose" (buffer-string)))
              (should (string-match-p "Yes.*No" (buffer-string)))
              (should-not header-line-format)))
          (should (claude-remote--asking-open-p))
          (claude-phone-confirm "Other question?" #'ignore)
          (should-not (claude-remote--asking-open-p)))
      (claude-phone--ask-close))))

(provide 'claude-phone-ask-test)
