;;; neomoon-restart-test.el --- ERT: the restart alarm -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)
(require 'neomoon-restart)

(ert-deftest neomoon-restart-test-graceful-text ()
  (let ((s (neomoon-restart-text '((at . 100.0) (reason . "graceful")) 114.0 "abc1234" 0 t)))
    (should (string-match-p "\\`editor restarted: graceful (down 14 s), rev abc1234, Neomacs .*; facelift ok; 0 errors since start\\'" s))))

(ert-deftest neomoon-restart-test-crash-and-killed ()
  (should (string-match-p "restarted: crash (last seen 5 s ago).*facelift MISSING; 1 error since"
                          (neomoon-restart-text '((at . 100.0) (reason . "running")) 105.0 "r" 1 nil)))
  (should (string-match-p "restarted: killed" (neomoon-restart-text '((reason . "killed")) 105.0 "r" 0 t))))

(ert-deftest neomoon-restart-test-save-then-enable-sends-once ()
  (let* ((neomoon-restart-dir (make-temp-file "restart" t))
         (neomoon-restart-wait 0) sent)
    (neomoon-restart-save)
    (should (equal "graceful" (alist-get 'reason (neomoon-restart--read))))
    (let ((neomoon-restart-send-function (lambda (text) (push text sent))))
      (cl-letf (((symbol-function 'neomoon-slot-active-p) (lambda () t)))
        (neomoon-restart-enable)
        (should (equal "running" (alist-get 'reason (neomoon-restart--read))))))
    (should (= 1 (length sent)))
    (should (string-match-p "graceful" (car sent)))))

(ert-deftest neomoon-restart-test-first-start-silent ()
  (let ((neomoon-restart-dir (make-temp-file "restart" t)) sent)
    (let ((neomoon-restart-send-function (lambda (text) (push text sent)))
          (neomoon-restart-wait 0))
      (neomoon-restart-enable))
    (should-not sent)))

(ert-deftest neomoon-restart-test-save-reports-write-failure ()
  (let (seen)
    (cl-letf (((symbol-function 'neomoon-restart--write) (lambda (_) (error "disk full")))
              ((symbol-function 'claude-errwatch-record) (lambda (_k label _e &rest _) (push label seen))))
      (neomoon-restart-save))
    (should (member "restart-save" seen))))
