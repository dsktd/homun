;;; nm-phone-intent-test.el --- Notification taps open their target -*- lexical-binding: t -*-

(require 'ert)
(require 'nm-phone-intent)

(ert-deftest nm-phone-intent-parse-row-and-region ()
  (should (equal (nm-phone-intent-parse "neomoon://open?role=manager&id=a%201")
                 '((role . "manager") (id . "a 1"))))
  (should (equal (nm-phone-intent-parse "neomoon://open?region=main") '((region . "main"))))
  (should (equal (nm-phone-intent-parse "/data/neomoon:/open?region=main") '((region . "main"))))
  (should-not (nm-phone-intent-parse "neomoon://pair?gw=x"))
  (should-not (nm-phone-intent-parse "/tmp/file")))

(ert-deftest nm-phone-intent-open-row-focuses-and-shows-main ()
  (let (calls (nm-board-roles '("manager")))
    (cl-letf (((symbol-function 'nm-board-focus) (lambda (&rest a) (push (cons 'focus a) calls)))
              ((symbol-function 'nm-region-show) (lambda (r) (push (list 'show r) calls) t)))
      (should (nm-phone-intent-open '((role . "manager") (id . "t1"))))
      (should (equal (nreverse calls) '((focus "manager" "t1") (show main)))))))

(ert-deftest nm-phone-intent-open-refuses-unknown ()
  (let ((nm-board-roles '("manager")))
    (cl-letf (((symbol-function 'nm-board-focus) (lambda (&rest _) (error "focused")))
              ((symbol-function 'nm-region--leaves) (lambda (&rest _) '(main))))
      (should-not (nm-phone-intent-open '((role . "evil"))))
      (should-not (nm-phone-intent-open '((region . "nope")))))))

(ert-deftest nm-phone-intent-visit-takes-links-only ()
  (let (opened passed)
    (cl-letf (((symbol-function 'nm-phone-intent-open) (lambda (tg) (push tg opened) t)))
      (nm-phone-intent--visit (lambda (files &rest _) (setq passed files))
                              '(("neomoon://open?region=board") ("/tmp/a")))
      (should (equal opened '(((region . "board")))))
      (should (equal passed '(("/tmp/a")))))))

(ert-deftest nm-phone-intent-start-opens-startup-link ()
  (let ((command-line-args '("emacs" "neomoon://open?region=main")) opened)
    (cl-letf (((symbol-function 'nm-phone-intent-open) (lambda (tg) (push tg opened))))
      (unwind-protect
          (progn (nm-phone-intent-start)
                 (should (equal opened '(((region . "main")))))
                 (should (advice-member-p #'nm-phone-intent--visit 'server-visit-files)))
        (advice-remove 'server-visit-files #'nm-phone-intent--visit)))))

;;; nm-phone-intent-test.el ends here
