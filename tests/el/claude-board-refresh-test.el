;;; claude-board-refresh-test.el --- ERT: requested board redraws coalesce -*- lexical-binding: t -*-
;; bin/neom-ert tests/el/claude-board-refresh-test.el

(require 'ert)
(require 'cl-lib)
(require 'claude-board)
(require 'claude-links)

(defun claude-board-refresh-test--sentinel ()
  "The sentinel `claude-links-sync' gives its writer, captured with a fake process."
  (let (sentinel (claude-links--process nil) (claude-links--synced nil))
    (cl-letf (((symbol-function 'claude-links--inputs) #'float-time)
              ((symbol-function 'claude-links--agents) #'ignore)
              ((symbol-function 'claude-links-events) (lambda (_) '(((event . "x")))))
              ((symbol-function 'claude-links--command) (lambda () '("true")))
              ((symbol-function 'make-process)
               (lambda (&rest args) (setq sentinel (plist-get args :sentinel)) 'fake))
              ((symbol-function 'process-send-string) #'ignore)
              ((symbol-function 'process-send-eof) #'ignore))
      (claude-links-sync))
    sentinel))

(ert-deftest claude-board-refresh-test-burst-one-refresh ()
  "Ten writer finishes with a changed store each draw the board once."
  (let ((sentinel (claude-board-refresh-test--sentinel))
        (jobs (make-hash-table :test #'eq)) (draws 0) (i 0) (claude-links--drawn nil))
    (cl-letf (((symbol-function 'process-live-p) #'ignore)
              ((symbol-function 'claude-links--stamp) (lambda (_) (cl-incf i)))
              ;; the scheduler keeps one pending job per name
              ((symbol-function 'neomoon-sched-after-idle)
               (lambda (_ fn name &rest _) (unless (gethash name jobs) (puthash name fn jobs))))
              ((symbol-function 'get-buffer) (lambda (_) t))
              ((symbol-function 'claude-board--refresh) (lambda (_) (cl-incf draws))))
      (dotimes (_ 10) (funcall sentinel 'fake "finished"))
      (maphash (lambda (_ fn) (funcall fn)) jobs)
      (should (= 1 (hash-table-count jobs)))
      (should (= 1 draws)))))

(ert-deftest claude-board-refresh-test-unchanged-store-no-request ()
  "A store that did not change since the last redraw asks for none."
  (let ((sentinel (claude-board-refresh-test--sentinel)) (asked 0) (claude-links--drawn nil))
    (cl-letf (((symbol-function 'process-live-p) #'ignore)
              ((symbol-function 'claude-links--stamp) (lambda (_) '(1 . 2)))
              ((symbol-function 'claude-board-request-refresh) (lambda () (cl-incf asked))))
      (dotimes (_ 5) (funcall sentinel 'fake "finished"))
      (should (= 1 asked)))))

(provide 'claude-board-refresh-test)
