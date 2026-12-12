;;; neomoon-init-ispell-test.el --- init.el keeps ispell out of text-mode completion  -*- lexical-binding: t; -*-
(require 'ert)
(defconst neomoon-init-ispell-test--root
  (expand-file-name "../.." (file-name-directory load-file-name)))
(ert-deftest neomoon-init-no-ispell-capf ()
  (with-temp-buffer
    (insert-file-contents (expand-file-name "container/emacs/init.el" neomoon-init-ispell-test--root))
    (should (re-search-forward "^(setq text-mode-ispell-word-completion nil)" nil t)))
  (when (boundp 'text-mode-ispell-word-completion)
    (let ((text-mode-ispell-word-completion nil))
      (with-temp-buffer
        (text-mode)
        (should-not (memq 'ispell-completion-at-point completion-at-point-functions))))))
