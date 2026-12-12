;;; claude-transcript-focus-compose-test.el --- ERT for the insert keys -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)
(require 'neomoon-apps)
(neomoon-apps-load)
(require 'claude-transcript)
(require 'claude-transcript-focus)
(require 'claude-transcript-model)
(require 'claude-living-draft)

(defun claude-transcript-focus-compose-test--run (living)
  "Run the command in a node transcript with `neomoon-living' LIVING.
Return (STARTED . FOCUSED)."
  (let (started focused)
    (cl-letf (((symbol-function 'claude-living-draft-start) (lambda () (setq started t))))
      (cl-letf (((symbol-function 'neomoon-layout-window)
                 (lambda (_) (setq focused t) (selected-window))))
        (with-temp-buffer
          (claude-transcript-mode)
          (setq-local neomoon-living living)
          (setq-local claude-transcript-view--model (claude-transcript-model--make))
          (claude-transcript-focus-compose))))
    (cons started focused)))

(ert-deftest claude-transcript-focus-compose-living-focuses-compose ()
  "Insert never starts a living draft by accident: it goes to the compose box."
  (should (equal (claude-transcript-focus-compose-test--run t) '(nil . t))))

(ert-deftest claude-transcript-focus-compose-off-focuses-compose ()
  (should (equal (claude-transcript-focus-compose-test--run nil) '(nil . t))))
