;;; claude-link-scheme-test.el --- ERT for the neomoon: and homun: link schemes -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -l tests/el/claude-link-scheme-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'claude-transcript)
(require 'claude-board-waiting)
(require 'neomoon-stage-point)

(ert-deftest claude-link-scheme-parse-both ()
  (dolist (scheme '("neomoon" "homun"))
    (let ((spec (claude-transcript--link-parse (concat scheme ":click/go?state=done") "Go")))
      (should (eq 'click (plist-get spec :type)))
      (should (equal "go" (plist-get spec :id))))
    (should (eq 'meter (plist-get (claude-transcript--link-parse
                                   (concat scheme ":meter?id=vol&value=0.4") "40%")
                                  :type)))
    (should (equal "a.apk" (plist-get (claude-transcript--link-parse
                                       (concat scheme ":download/a.apk") "x")
                                      :id)))))

(ert-deftest claude-link-scheme-refs-both ()
  (should (equal '(("n" . "neomoon:click/no") ("m" . "homun:click/maybe"))
                 (reverse (claude-transcript--link-refs
                           "[n]: neomoon:click/no\n[m]: homun:click/maybe\n")))))

(ert-deftest claude-link-scheme-waiting-both ()
  (should (equal '(("a" . "A") ("b" . "B"))
                 (sort (claude-waiting--buttons "[A](neomoon:click/a) [B](homun:click/b)")
                       (lambda (x y) (string< (car x) (car y)))))))

(ert-deftest claude-link-scheme-stage-anchor-both ()
  (dolist (scheme '("neomoon" "homun"))
    (should-not (string-search (concat scheme ":stage")
                               (neomoon-stage-anchors-in
                                (format "[step](%s:stage/scene1/node)" scheme))))))

(ert-deftest claude-link-scheme-emits-neomoon ()
  (let ((widget (list :claude-spec '(:type click :id "go"))))
    (cl-letf (((symbol-function 'widget-get) (lambda (w k) (plist-get w k))))
      (should (equal "neomoon:click/go" (claude-transcript--widget-link widget))))))

;;; claude-link-scheme-test.el ends here
