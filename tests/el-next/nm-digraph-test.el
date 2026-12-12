;;; nm-digraph-test.el --- C-k and mouse events in the compose box -*- lexical-binding: t -*-

(require 'ert)
(require 'evil)
(require 'nm-keys)
(require 'nm-compose)

(ert-deftest nm-digraph-mouse-event-quits-quietly ()
  "A mouse event read by the digraph prompt is a quit, not a type error."
  (let ((event '(down-mouse-1 (nil nil nil))))
    (cl-letf (((symbol-function 'read-key) (lambda (&rest _) event)))
      (should (eq 'quit
                  (condition-case err
                      (evil-read-digraph-char-with-overlay (make-overlay 1 1))
                    (quit (car err))))))))

(ert-deftest nm-digraph-compose-ck-is-kill-line ()
  "In insert state of a compose box C-k kills the line, not digraphs."
  (with-temp-buffer
    (nm-compose-mode)
    (evil-local-mode 1)
    (evil-insert-state)
    (should (eq 'kill-line (key-binding (kbd "C-k"))))))

;;; nm-digraph-test.el ends here
