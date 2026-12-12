;;; nm-view-test.el --- the render core: keyed nodes, dirty and visible -*- lexical-binding: t -*-

(require 'ert)
(require 'nm-view)

(nm-defview nm-view-test
  :reads (lambda (arg) (list (list (concat "d/" arg))))
  :nodes (lambda (arg) (mapcar (lambda (b) (cons (alist-get 'id b) (alist-get 'text b)))
                               (nm-get (concat "d/" arg) 'blocks)))
  :draw (lambda (text _) (concat text "\n"))
  :args (lambda () '("x")))

(defmacro nm-view-test--with (&rest body)
  "Run BODY with document d/x of blocks a b c, its view open and on screen."
  `(let ((nm-state--docs (make-hash-table :test #'equal)) (nm-state--dirty nil)
         (nm-state--subs nil) (nm-view--live nil) (shown t))
     (nm-state-load "d/x" '((blocks . (((id . "a") (text . "one")) ((id . "b") (text . "two"))
                                       ((id . "c") (text . "three"))))))
     (cl-letf (((symbol-function 'get-buffer-window)
                (lambda (&rest _) shown))
               ((symbol-function 'get-buffer-window-list) (lambda (&rest _) nil)))
       (let ((buf (nm-view-open 'nm-view-test "x")))
         (unwind-protect (progn ,@body) (kill-buffer buf))))))

(defun nm-view-test--text ()
  (with-current-buffer "*nm:nm-view-test x*" (substring-no-properties (buffer-string))))

(ert-deftest nm-view-draws-nodes-and-knows-their-keys ()
  (nm-view-test--with
   (should (equal (nm-view-test--text) "one\ntwo\nthree\n"))
   (with-current-buffer "*nm:nm-view-test x*"
     (goto-char (point-min)) (forward-line 1)
     (should (equal (nm-view-key-at) "b")))
   (should (equal (nm-view-args 'nm-view-test) '("x")))))

(ert-deftest nm-view-a-delta-redraws-one-node ()
  (nm-view-test--with
   (nm-state-apply "d/x" 'append '("blocks" "1" "text") "!")
   (nm-state-flush)
   (should (equal (nm-view-test--text) "one\ntwo!\nthree\n"))
   (should (equal (with-current-buffer "*nm:nm-view-test x*" nm-view-drawn) '("b")))))

(ert-deftest nm-view-inserts-and-removes-nodes-by-key ()
  (nm-view-test--with
   (nm-state-apply "d/x" 'add '("blocks") '((id . "d") (text . "four")))
   (nm-state-apply "d/x" 'remove '("blocks" "0") nil)
   (nm-state-flush)
   (should (equal (nm-view-test--text) "two\nthree\nfour\n"))
   (should (equal (with-current-buffer "*nm:nm-view-test x*" nm-view-drawn) '("d")))))

(ert-deftest nm-view-hidden-view-costs-nothing-until-shown ()
  (nm-view-test--with
   (setq shown nil)
   (nm-state-apply "d/x" 'set '("blocks" "0" "text") "uno")
   (nm-state-flush)
   (should (equal (nm-view-test--text) "one\ntwo\nthree\n"))
   (setq shown t)
   (with-current-buffer "*nm:nm-view-test x*" (nm-view--shown nil))
   (should (equal (nm-view-test--text) "uno\ntwo\nthree\n"))))

(ert-deftest nm-view-draws-once-per-flush-and-makes-no-timer ()
  (nm-view-test--with
   (let ((timers (length timer-list)) (idle (length timer-idle-list)) (n 0))
     (cl-letf (((symbol-function 'nm-view-render) (let ((f (symbol-function 'nm-view-render)))
                                                    (lambda () (cl-incf n) (funcall f)))))
       (nm-state-apply "d/x" 'set '("blocks" "0" "text") "uno")
       (nm-state-apply "d/x" 'set '("blocks" "2" "text") "tres")
       (nm-state-flush))
     (should (= n 1))
     (should (= timers (length timer-list)))
     (should (= idle (length timer-idle-list))))))

(ert-deftest nm-view-node-next-and-prev-step-by-node ()
  (nm-view-test--with
   (with-current-buffer "*nm:nm-view-test x*"
     (goto-char (point-min))
     (nm-view-node-next)
     (should (equal (nm-view-key-at) "b"))
     (nm-view-node-next 1)
     (should (equal (nm-view-key-at) "c"))
     (nm-view-node-prev)
     (should (equal (nm-view-key-at) "b"))
     (should (bolp))
     (nm-view-node-prev 5)
     (should (= (point) (point-min))))))

(provide 'nm-view-test)
;;; nm-view-test.el ends here
