;;; neomoon-cmdlog-test.el --- the command log -*- lexical-binding: t -*-

(require 'ert)
(require 'json)
(require 'neomoon-cmdlog)

(defmacro neomoon-cmdlog-test--with (&rest body)
  "Run BODY with the log in a temp directory and an empty queue."
  `(let* ((dir (make-temp-file "cmdlog" t))
          (neomoon-cmdlog-file (expand-file-name "emacs/commands.jsonl" dir))
          (neomoon-cmdlog--queue nil) (neomoon-cmdlog--dropped 0))
     (unwind-protect (cl-letf (((symbol-function 'neomoon-sched-after-idle) #'ignore))
                       ,@body)
       (delete-directory dir t))))

(defun neomoon-cmdlog-test--run (command)
  "Pretend COMMAND just ran in a text-mode buffer."
  (with-temp-buffer
    (text-mode)
    (let ((this-command command)) (neomoon-cmdlog--note))))

(defun neomoon-cmdlog-test--read ()
  (with-temp-buffer
    (insert-file-contents neomoon-cmdlog-file)
    (mapcar (lambda (l) (json-parse-string l :object-type 'alist))
            (split-string (buffer-string) "\n" t))))

(ert-deftest neomoon-cmdlog-writes-one-line-per-command-at-idle ()
  (neomoon-cmdlog-test--with
   (neomoon-cmdlog-test--run 'forward-char)
   (neomoon-cmdlog-test--run 'other-window)
   (should-not (file-exists-p neomoon-cmdlog-file)) ; nothing written by the hook itself
   (neomoon-cmdlog--flush)
   (let ((rows (neomoon-cmdlog-test--read)))
     (should (equal (mapcar (lambda (r) (alist-get 'command r)) rows)
                    '("forward-char" "other-window")))
     (should (equal (alist-get 'view (car rows)) "text-mode"))
     (should (numberp (alist-get 't (car rows)))))
   (should-not neomoon-cmdlog--queue)))

(ert-deftest neomoon-cmdlog-leaves-out-typing-and-non-commands ()
  (neomoon-cmdlog-test--with
   (neomoon-cmdlog-test--run 'self-insert-command)
   (neomoon-cmdlog-test--run 'not-a-command-at-all)
   (neomoon-cmdlog-test--run nil)
   (should-not neomoon-cmdlog--queue)))

(ert-deftest neomoon-cmdlog-appends-and-says-what-it-dropped ()
  (neomoon-cmdlog-test--with
   (neomoon-cmdlog-test--run 'forward-char)
   (neomoon-cmdlog--flush)
   (setq neomoon-cmdlog--queue (make-list 1000 "{}"))
   (neomoon-cmdlog-test--run 'forward-char)
   (should (= neomoon-cmdlog--dropped 1))
   (neomoon-cmdlog--flush)
   (let ((rows (neomoon-cmdlog-test--read)))
     (should (= (length rows) 1002))
     (should (equal (alist-get 'command (car rows)) "forward-char"))
     (should (= (alist-get 'dropped (nth 1 rows)) 1)))))

(ert-deftest neomoon-cmdlog-rotates-a-large-file ()
  (neomoon-cmdlog-test--with
   (let ((neomoon-cmdlog-max-bytes 10))
     (neomoon-cmdlog-test--run 'forward-char)
     (neomoon-cmdlog--flush)
     (neomoon-cmdlog-test--run 'other-window)
     (neomoon-cmdlog--flush)
     (should (file-exists-p (concat neomoon-cmdlog-file ".1")))
     (should (equal (mapcar (lambda (r) (alist-get 'command r)) (neomoon-cmdlog-test--read))
                    '("other-window"))))))

(ert-deftest neomoon-cmdlog-queues-the-idle-write-through-the-scheduler ()
  (let (job (neomoon-cmdlog--queue nil))
    (cl-letf (((symbol-function 'neomoon-sched-after-idle)
               (lambda (&rest a) (setq job a))))
      (neomoon-cmdlog-test--run 'forward-char))
    (should (eq (nth 1 job) #'neomoon-cmdlog--flush))
    (should (eq (nth 2 job) 'cmdlog))
    (should (memq #'neomoon-cmdlog--note post-command-hook))))

(require 'transient)
(defun neomoon-cmdlog-test--suffix () (interactive))
(transient-define-prefix neomoon-cmdlog-test--prefix ()
  ["Test" ("d" "Suffix" neomoon-cmdlog-test--suffix)])

(ert-deftest neomoon-cmdlog-logs-a-transient-suffix-under-its-own-symbol ()
  ;; Prefix and suffix are two commands the user ran: one line each, no repeats.
  (neomoon-cmdlog-test--with
   (execute-kbd-macro (kbd "M-x neomoon-cmdlog-test--prefix RET d"))
   (should (equal (seq-filter (lambda (c) (string-prefix-p "neomoon-cmdlog-test--" c))
                              (mapcar (lambda (l) (alist-get 'command (json-parse-string l :object-type 'alist)))
                                      (reverse neomoon-cmdlog--queue)))
                  '("neomoon-cmdlog-test--prefix" "neomoon-cmdlog-test--suffix")))))

(provide 'neomoon-cmdlog-test)
;;; neomoon-cmdlog-test.el ends here
