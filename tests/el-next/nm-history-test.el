;;; nm-history-test.el --- ERT for nm-history -*- lexical-binding: t -*-

(require 'ert)
(require 'nm-history)

(ert-deftest nm-history-start-turns-recentf-on-and-queues-a-save ()
  (let ((recentf-mode nil) (savehist-mode nil) queued)
    (cl-letf (((symbol-function 'recentf-mode) (lambda (_) (setq recentf-mode t)))
              ((symbol-function 'savehist-mode) (lambda (_) (setq savehist-mode t)))
              ((symbol-function 'nm-defer)
               (lambda (fn secs name) (push (list fn secs name) queued))))
      (nm-history-start)
      (should recentf-mode)
      (should (equal queued `((nm-history-save ,nm-history-interval history-save)))))))

(ert-deftest nm-history-save-saves-and-queues-the-next ()
  (let ((recentf-mode t) (savehist-mode t) saved queued)
    (cl-letf (((symbol-function 'recentf-save-list) (lambda () (push 'recentf saved)))
              ((symbol-function 'savehist-autosave) (lambda () (push 'savehist saved)))
              ((symbol-function 'nm-defer)
               (lambda (fn secs name) (push (list fn secs name) queued))))
      (nm-history-save)
      (should (equal (sort saved #'string<) '(recentf savehist)))
      (should (= 1 (length queued))))))

(provide 'nm-history-test)
;;; nm-history-test.el ends here
