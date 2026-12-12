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

(ert-deftest nm-approve-a-card-for-each-asked-permission-and-no-allow ()
  (nm-approve-test--with
    (should (string-prefix-p "Permission · Bash\n  rm -rf x\n   Deny" (nm-approve-test--text)))
    (should-not (let ((case-fold-search nil)) (string-match-p "Allow" (nm-approve-test--text))))
    (should (= (nm-approve-count "r") 1))
    (should-not (fboundp 'nm-approve-allow))))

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
    (should (string-match-p "Deny" (nm-approve-test--text)))
    (setq nm-stub-mode 'on)
    (nm-approve-deny "r" "p1")
    (nm-stub-wait (lambda () (equal (nm-get "session/r" 'permissions 0 'state) "denied")))
    (should (= (length nm-stub-acts) 1))
    (should-not (nm-op-list))))

(ert-deftest nm-approve-the-card-says-what-is-true-for-the-role ()
  (let ((nm-root (make-temp-file "nmmode" t)))
    (unwind-protect
        (progn
          (should (equal (nm-approve-allow-text "r" nil) "allow in the terminal"))
          (make-directory (nm-service-file "r") t)
          (with-temp-file (nm-service-file "r/session-mode") (insert "headless\n"))
          (let ((text (nm-approve-allow-text "r" nil)))
            (should-not (string-match-p "allow in the terminal" text))
            (should (string-match-p "neom role mode r terminal" text)))
          (should (string-match-p "host popup (neom sign)" (nm-approve-allow-text "r" "a9")))
          (with-temp-file (nm-service-file "r/session-mode") (insert "terminal\n"))
          (should (equal (nm-approve-allow-text "r" nil) "allow in the terminal"))
          (should (string-match-p "host popup" (nm-approve--draw '(perm "p" "Bash" "ls" nil "a9") "r"))))
      (delete-directory nm-root t))))

(provide 'nm-approve-test)
;;; nm-approve-test.el ends here
