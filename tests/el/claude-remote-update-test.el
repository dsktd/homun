;;; claude-remote-update-test.el --- ERT for the phone's update dialog state -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -L container/emacs/widgetry -l tests/el/claude-remote-update-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'claude-remote-update)
(defvar neomoon-update-state)
(defvar neomoon-version)

(ert-deftest claude-remote-update-up-to-date ()
  (let ((m (claude-remote-update-model '(:changed 0 :gateway "bbbb") "aaaa" nil)))
    (should (equal "Up to date" (plist-get m :summary)))
    (should (equal "bbbb" (plist-get m :gateway)))
    (should (equal '(update full close) (plist-get m :actions)))))

(ert-deftest claude-remote-update-changed ()
  (should (equal "1 file changed" (plist-get (claude-remote-update-model '(:changed 1) "a" nil) :summary)))
  (should (equal "3 files changed" (plist-get (claude-remote-update-model '(:changed 3) "a" nil) :summary))))

(ert-deftest claude-remote-update-rollback-shown-only-when-good-differs ()
  (should-not (memq 'rollback (plist-get (claude-remote-update-model '(:changed 0) "a" nil) :actions)))
  (should (equal '(update full rollback close)
                 (plist-get (claude-remote-update-model '(:changed 2) "a" t) :actions))))

(ert-deftest claude-remote-update-error-offers-retry ()
  (let ((m (claude-remote-update-model '(:error "no network") "a" nil)))
    (should (string-match-p "no network" (plist-get m :summary)))
    (should (memq 'retry (plist-get m :actions)))
    (should-not (memq 'update (plist-get m :actions)))))

(ert-deftest claude-remote-update-dot ()
  (should-not (claude-remote-update-dot-p '(:changed 0)))
  (should (claude-remote-update-dot-p '(:changed 2)))
  (should (claude-remote-update-dot-p '(:error "x")))
  (should-not (claude-remote-update-dot-p nil)))

(ert-deftest claude-remote-update-buffer-with-stubs ()
  "The dialog buffer names both versions and the rollback button only when it applies."
  (let ((neomoon-update-state '(:changed 2 :gateway "bbbb")) (neomoon-version "aaaa")
        claude-remote-update--line claude-remote-update--restart)
    (cl-letf (((symbol-function 'neomoon--good-differs-p) (lambda () t))
              ((symbol-function 'neomoon--check) #'ignore))
      (with-current-buffer (claude-remote-update--buffer)
        (should (string-match-p "aaaa" (buffer-string)))
        (should (string-match-p "bbbb" (buffer-string)))
        (should (string-match-p "2 files changed" (buffer-string)))
        (should (string-match-p "Roll back" (buffer-string)))
        ;; quitting its frame must delete it: Android cannot iconify
        (should (eq #'delete-frame frame-auto-hide-function))))
    (cl-letf (((symbol-function 'neomoon--good-differs-p) (lambda () nil))
              ((symbol-function 'neomoon--check) #'ignore))
      (with-current-buffer (claude-remote-update--buffer)
        (should-not (string-match-p "Roll back" (buffer-string)))))))

(ert-deftest claude-remote-update-info-times-and-up-to-date ()
  (should (equal '("checked 3m ago, updated 2h ago")
                 (claude-remote-update-info '(:changed 0 :checked 820.0 :updated -6200.0) "a" 1000.0)))
  (should (equal '("not checked yet") (claude-remote-update-info nil "a" 1000.0))))

(ert-deftest claude-remote-update-info-subjects-capped ()
  (let* ((subjects (mapcar (lambda (i) (format "s%d" i)) (number-sequence 1 10)))
         (l (claude-remote-update-info (list :changed 3 :gateway "bbbb" :checked 1000.0
                                             :files '("x.el") :subjects subjects) "aaaa" 1000.0)))
    (should (equal "update available: aaaa -> bbbb" (nth 1 l)))
    (should (equal "- s1" (nth 2 l)))
    (should (equal "- s8" (nth 9 l)))
    (should (equal "+2 more" (nth 10 l)))
    (should (= 11 (length l)))))

(ert-deftest claude-remote-update-info-falls-back-to-file-names ()
  (let ((l (claude-remote-update-info '(:changed 2 :gateway "b" :checked 0.0 :files ("a.el" "b.el")) "a" 0.0)))
    (should (equal '("- a.el" "- b.el") (nthcdr 2 l)))))

(ert-deftest claude-remote-update-result-lists-what-was-brought ()
  (let ((claude-remote-update--brought '("12-01 one" "12-02 two"))
        (claude-remote-update--busy nil) (claude-remote-update--line "Updated 2 files")
        (claude-remote-update--restart nil))
    (cl-letf (((symbol-function 'neomoon--good-differs-p) #'ignore))
      (with-current-buffer (claude-remote-update--buffer)
        (should (string-match-p "Updated 2 files\n - 12-01 one\n - 12-02 two" (buffer-string)))))))

(ert-deftest claude-remote-update-restart-restarts-where-supported ()
  (let (args)
    (cl-letf (((symbol-function 'kill-emacs) (lambda (&rest a) (setq args a))))
      (cl-letf (((symbol-function 'claude-remote-update-restart-p) (lambda () t)))
        (claude-remote-update-restart)
        (should (equal '(nil t) args))
        (should (equal "Restart Emacs" (claude-remote-update-restart-label))))
      (cl-letf (((symbol-function 'claude-remote-update-restart-p) (lambda () nil)))
        (claude-remote-update-restart)
        (should (null args))
        (should (string-match-p "Quit Emacs" (claude-remote-update-restart-label)))))))

(provide 'claude-remote-update-test)
;;; claude-remote-update-test.el ends here
