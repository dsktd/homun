;;; claude-transcript-copy-test.el --- ERT for the phone's long-press copy -*- lexical-binding: t; -*-
;; bin/neom-ert tests/el/claude-transcript-copy-test.el

;;; Code:

(require 'ert)
(require 'neomoon-apps)
(neomoon-apps-load)
(require 'claude-transcript)

(ert-deftest claude-transcript-copy-hold-copies-the-node-at-the-press ()
  "A `touchscreen-hold' moves to the pressed position and copies the node there."
  (should (eq (lookup-key claude-transcript-mode-map [touchscreen-hold])
              'neomoon-transcript-copy-hold))
  (with-temp-buffer
    (insert "one two three")
    (set-window-buffer (selected-window) (current-buffer))
    (let (seen)
      (cl-letf (((symbol-function 'claude-transcript-copy)
                 (lambda (&rest _) (interactive) (setq seen (point)))))
        (neomoon-transcript-copy-hold
         (list 'touchscreen-hold (list (selected-window) 5 '(0 . 0) 0 nil)))
        (should (= seen 5))
        (setq seen nil)
        ;; a press outside any text (no buffer position) copies nothing
        (neomoon-transcript-copy-hold
         (list 'touchscreen-hold (list (selected-window) 'mode-line '(0 . 0) 0 nil)))
        (should-not seen)))))

(provide 'claude-transcript-copy-test)
;;; claude-transcript-copy-test.el ends here
