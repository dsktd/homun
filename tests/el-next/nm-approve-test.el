;;; nm-approve-test.el --- permission cards, answered through the stub owner -*- lexical-binding: t -*-

(require 'ert)
(require 'nm-approve)
(require 'nm-test-stub)
(require 'nm-test-util)

(defconst nm-approve-test--doc
  (concat "{\"session\":{\"v\":1},\"blocks\":[],\"permissions\":["
          "{\"id\":\"p1\",\"block\":\"t\",\"tool\":\"Bash\",\"input\":{\"command\":\"rm -rf x\"},\"state\":\"asked\"},"
          "{\"id\":\"p0\",\"tool\":\"Read\",\"input\":{},\"state\":\"allowed\"}]}"))

(defmacro nm-approve-test--with (&rest body)
  "Run BODY with the stub owner, a clean replica and the cards of role r on screen."
  (declare (indent 0))
  `(let ((nm-root (make-temp-file "nmapprove" t)) (nm-view--live nil)
         (nm-op--inflight (make-hash-table :test #'equal)) (nm-op--watched (make-hash-table :test #'equal)))
     (unwind-protect
         (cl-letf (((symbol-function 'get-buffer-window) (lambda (&rest _) t))
                   ((symbol-function 'get-buffer-window-list) (lambda (&rest _) nil)))
           (nm-stub-with
             (setq nm-stub-answer #'nm-stub-owner)
             (nm-op-restore)
             (nm-stub-join sock nm-approve-test--doc)
             (let ((buf (nm-approve-open "r")))
               (unwind-protect (with-current-buffer buf ,@body) (kill-buffer buf)))))
       (delete-directory nm-root t))))

(defun nm-approve-test--text () (nm-test-visible (buffer-string)))

(defun nm-approve-test--press (label)
  "Press the button LABEL of the buffer."
  (goto-char (point-min))
  (search-forward label)
  (backward-char 1)
  (nm-widget-press))

(ert-deftest nm-approve-a-card-for-each-asked-permission-and-allow-is-an-op ()
  (nm-approve-test--with
    (should (equal (nm-approve-test--text) "Permission · Bash\n  rm -rf x\n   Allow   Deny"))
    (should (= (nm-approve-count "r") 1))
    (nm-approve-test--press "Allow")        ; arms: it runs a tool
    (should-not nm-stub-acts)
    (nm-approve-test--press "Allow")
    (nm-stub-wait (lambda () (equal (nm-get "session/r" 'permissions 0 'state) "allowed")))
    (nm-stub-wait (lambda () (null (nm-op-list))))
    (should (equal (alist-get 'permission (car nm-stub-acts)) "p1"))
    (should (equal (alist-get 'op (car nm-stub-acts)) "approve"))
    (should (equal (nm-approve-test--text) "Nothing waits for approval."))))

(ert-deftest nm-approve-deny-is-one-press ()
  (nm-approve-test--with
    (nm-approve-test--press "Deny")
    (nm-stub-wait (lambda () (equal (nm-get "session/r" 'permissions 0 'state) "denied")))
    (should (equal (alist-get 'op (car nm-stub-acts)) "deny"))
    (should (= (length nm-stub-acts) 1))))

(ert-deftest nm-approve-a-refusal-stays-on-the-card-and-a-second-answer-acts-once ()
  (nm-approve-test--with
    (setq nm-stub-mode 'off)
    (nm-approve-deny "r" "p1")
    (nm-stub-wait (lambda () (string-match-p "✗ not answered: input disabled" (nm-approve-test--text))))
    (should (string-match-p "Allow" (nm-approve-test--text)))
    (setq nm-stub-mode 'on)
    (nm-approve-deny "r" "p1")
    (nm-stub-wait (lambda () (equal (nm-get "session/r" 'permissions 0 'state) "denied")))
    (should (= (length nm-stub-acts) 1))
    (should-not (nm-op-list))))

(provide 'nm-approve-test)
;;; nm-approve-test.el ends here
