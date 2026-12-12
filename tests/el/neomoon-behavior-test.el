;;; neomoon-behavior-test.el --- ERT for the behaviour transient and the agent's status -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)
(require 'neomoon-behavior)

(defvar neomoon-wisp-whimsy)
(defvar neomoon-wisp-pointer-reaction)

(defmacro neomoon-behavior-test--with (&rest body)
  `(let ((neomoon-wisp-persona--history nil) (neomoon-wisp-persona--calls nil)
         (neomoon-wisp-persona-log-file (make-temp-file "behavior" nil ".jsonl"))
         (neomoon-wisp-persona-per-hour 3) (neomoon-wisp-persona-enabled t))
     (cl-letf (((symbol-function 'neomoon-behavior--redraw) #'ignore))
       (unwind-protect (progn ,@body)
         (delete-file neomoon-wisp-persona-log-file)))))

(ert-deftest neomoon-behavior-records-picks-logs-them-and-keeps-ten ()
  (neomoon-behavior-test--with
   (dotimes (i 12)
     (neomoon-wisp-persona--record "manager" (list :name (format "p%d" i)) 'preset "calm"))
   (let ((s (neomoon-wisp-persona-status)))
     (should (= (length (plist-get s :history)) 10))
     (should (equal (plist-get (plist-get s :last) :what) "p11")))
   (let ((lines (with-temp-buffer (insert-file-contents neomoon-wisp-persona-log-file)
                                  (split-string (buffer-string) "\n" t))))
     (should (= (length lines) 12))
     (should (equal (gethash "what" (json-parse-string (car lines))) "p0")))))

(ert-deftest neomoon-behavior-status-counts-calls-and-the-limit ()
  (neomoon-behavior-test--with
   (setq neomoon-wisp-persona--calls (list (- (float-time) 10) (- (float-time) 7200)))
   (let ((s (neomoon-wisp-persona-status)))
     (should (= (plist-get s :calls) 1))
     (should (= (plist-get s :limit) 3))
     (should (plist-get s :on)))
   (should (string-match-p "1 of 3" (neomoon-behavior-status-text)))))

(ert-deftest neomoon-behavior-reason-is-allowed-and-checked ()
  (should (neomoon-wisp-persona-validate "{\"preset\":\"shy\",\"reason\":\"errors\"}"))
  (should-not (neomoon-wisp-persona-validate "{\"preset\":\"shy\",\"reason\":5}"))
  (should (equal (cdr (neomoon-wisp-persona--reply-parts "{\"preset\":\"shy\",\"reason\":\"errors\"}")) "errors")))

(ert-deftest neomoon-behavior-board-row-nests-under-the-manager ()
  (neomoon-behavior-test--with
   (let ((row (car (neomoon-behavior-board-rows))))
     (should (eq (plist-get row :kind) 'cmd))
     (should (plist-get row :heavy))
     ;; No start time it does not have: an epoch 0 showed as an age of 499058h
     (should-not (plist-get row :started))
     (should (equal (plist-get (plist-get row :cmd) :state) "running")))
   (let ((neomoon-wisp-persona-enabled nil))
     (should (equal (plist-get (plist-get (car (neomoon-behavior-board-rows)) :cmd) :state) "cancelled")))))

(ert-deftest neomoon-behavior-switches-flip-options ()
  (neomoon-behavior-test--with
   (let ((neomoon-wisp-whimsy t) (neomoon-wisp-pointer-reaction t))
     (neomoon-behavior--set 'neomoon-wisp-whimsy nil)
     (should-not neomoon-wisp-whimsy)
     (neomoon-behavior-pointer)
     (should-not neomoon-wisp-pointer-reaction))))

(provide 'neomoon-behavior-test)
;;; neomoon-behavior-test.el ends here
