;;; claude-sched-test.el --- ERT: the agenda refresh survives two daemons refreshing at once -*- lexical-binding: t -*-
(require 'ert)
(require 'claude)

(ert-deftest claude-sched-test-overlapping-refreshes-both-land ()
  "Two refreshes whose copies overlap (the GNU and the Neomacs daemon share the
file) both finish without an error and leave the fetched agenda in place."
  (let* ((dir (make-temp-file "claude-sched-test" t))
         (claude-sched-url (expand-file-name "agenda.org" dir))
         (claude-sched-file (expand-file-name "cache/sched.org" dir))
         (claude-sched--fetching nil)
         dones)
    (unwind-protect
        (progn
          (with-temp-file claude-sched-url (insert "* TODO from the scheduler\n"))
          ;; The copy runs now; its completion is held back, as a slow process would be
          (cl-letf (((symbol-function 'claude-sched--run)
                     (lambda (command done)
                       (apply #'copy-file (append (cdr command) '(t)))
                       (push done dones)
                       nil)))
            (claude-sched-refresh)
            (claude-sched-refresh))
          (should (= (length dones) 2))
          ;; Both completions arrive after both copies, the order that raced
          (dolist (done (reverse dones)) (funcall done 0 ""))
          (should (equal (with-temp-buffer (insert-file-contents claude-sched-file) (buffer-string))
                         "* TODO from the scheduler\n"))
          (should-not (directory-files (file-name-directory claude-sched-file) nil "\\.part")))
      (delete-directory dir t))))
