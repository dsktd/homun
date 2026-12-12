;;; claude-pair-test.el --- The phone's pairing line and bootstrap block -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)
(require 'claude-pair)
(require 'neomoon-test-helper)

(ert-deftest claude-pair-line-writes-and-runs-the-block ()
  "The line writes the block, with its configuration, into init.el once, and evaluates it."
  (neomoon-test-with-temp-dir (dir "pair")
    (let* ((user-init-file (expand-file-name "init.el" dir))
           (claude-pair--device "phone")
           (line (claude-pair-line "homun-pair:h.example:8443/abc123/s3cret/cafe"))
           (user-emacs-directory (file-name-as-directory dir)))
        (cl-letf (((symbol-function 'url-retrieve-synchronously) (lambda (&rest _) nil))
                  ((symbol-function 'run-at-time) #'ignore))
          (dolist (_ '(1 2))            ; pairing again replaces the block
            (with-temp-buffer (insert line) (goto-char 1) (eval (read (current-buffer)) t)))
          (with-temp-buffer
            (insert-file-contents user-init-file)
            (should (string-prefix-p ";;; -*- lexical-binding: t -*-" (buffer-string)))
            (should (= 1 (how-many "^;; homun begin")))
            (should (search-forward "https://h.example:8443/neomoon-gateway/" nil t))
            (should (search-forward ":code \"abc123.s3cret\"" nil t))
            (should (search-forward "(homun-start)\n;; homun end" nil t)))
          (should (equal (plist-get homun-conf :pin) "cafe"))))))

(provide 'claude-pair-test)

(ert-deftest claude-pair-block-reads-source-dir ()
  "The bootstrap block comes from `neomoon-cockpit-dir', not from where claude-pair was loaded."
  (neomoon-test-with-temp-dir (dir "cockpit")
    (let ((neomoon-cockpit-dir (file-name-as-directory dir)))
      (with-temp-file (expand-file-name "homun-init.el" neomoon-cockpit-dir) (insert "(setq homun-conf nil)\n"))
      (should (string-match-p "homun-conf '(:url \"https://h:1/neomoon-gateway/\""
                              (claude-pair--block "homun-pair:h:1/a/b/c"))))))

(ert-deftest claude-pair-reads-both-prefixes ()
  "A pairing under the new prefix reads as the old one does."
  (should (equal (claude-pair--parts "neomoon-pair:h:1/a/b/c") '("h:1" "a" "b" "c")))
  (should (equal (claude-pair--parts "homun-pair:h:1/a/b/c") '("h:1" "a" "b" "c"))))
