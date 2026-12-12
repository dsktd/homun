;;; claude-transcript-main-cache-test.el --- main-session check is cached  -*- lexical-binding: t; -*-

(require 'ert)
(require 'cl-lib)
(require 'claude-transcript)

(ert-deftest claude-transcript-main-buffer-p-cached ()
  "The pin file is read once a second, not on every clock tick."
  (let ((calls 0) (now 100.0))
    (with-temp-buffer
      (cl-letf (((symbol-function 'claude-compose--main-file-p) (lambda (_) (cl-incf calls) t))
                ((symbol-function 'float-time) (lambda (&rest _) now)))
        (should (claude-transcript--main-buffer-p))
        (should (claude-transcript--main-buffer-p))
        (should (= calls 1))
        (setq now 101.5)
        (should (claude-transcript--main-buffer-p))
        (should (= calls 2))))))

;;; claude-transcript-main-cache-test.el ends here
