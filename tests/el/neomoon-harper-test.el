;;; neomoon-harper-test.el --- ERT for the Harper hints -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -l tests/el/neomoon-harper-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'cl-lib)
(require 'neomoon-apps)
(neomoon-apps-load)
(require 'neomoon-harper)
(require 'eglot)

(defmacro neomoon-harper-test--run (modes found &rest body)
  "Run BODY in a temp buffer with MODES on and the server FOUND or not; bind `calls'.
The idle scheduler runs its job at once."
  (declare (indent 2))
  `(let ((neomoon-harper-modes ,modes) (calls nil))
     (cl-letf (((symbol-function 'executable-find) (lambda (&rest _) ,found))
               ((symbol-function 'neomoon-sched-after-idle) (lambda (_s fn &rest _) (funcall fn)))
               ((symbol-function 'eglot) (lambda (&rest args) (push args calls))))
       (with-temp-buffer ,@body))))

(ert-deftest neomoon-harper-missing-server-is-quiet ()
  (neomoon-harper-test--run '(compose) nil
    (neomoon-harper-compose-setup)
    (should-not calls)
    (should-not (local-variable-p 'project-find-functions))))

(ert-deftest neomoon-harper-off-does-nothing ()
  (neomoon-harper-test--run nil "/bin/harper-ls"
    (neomoon-harper-compose-setup)
    (setq buffer-file-name "/tmp/x.org")
    (neomoon-harper-file-setup)
    (should-not calls)))

(ert-deftest neomoon-harper-compose-starts-the-shared-server ()
  (neomoon-harper-test--run '(compose) "/bin/harper-ls"
    (neomoon-harper-compose-setup)
    (should (= 1 (length calls)))
    (should (equal (nth 3 (car calls)) neomoon-harper-program))
    (should (eq (car (project-current)) 'transient))
    (should (equal flymake-no-changes-timeout neomoon-harper-delay))))

(ert-deftest neomoon-harper-org-file-only-when-writable-and-small ()
  (neomoon-harper-test--run '(org) "/bin/harper-ls"
    (delay-mode-hooks (org-mode))
    (neomoon-harper-file-setup)
    (should-not calls)                  ; no file
    (setq buffer-file-name "/tmp/x.org" buffer-read-only t)
    (neomoon-harper-file-setup)
    (should-not calls)                  ; read-only
    (setq buffer-read-only nil)
    (let ((neomoon-harper-max-size 0)) (insert "abc") (neomoon-harper-file-setup))
    (should-not calls)                  ; huge
    (neomoon-harper-file-setup)
    (should (= 1 (length calls)))))

(ert-deftest neomoon-harper-text-kind-is-separate ()
  (neomoon-harper-test--run '(org) "/bin/harper-ls"
    (text-mode)
    (setq buffer-file-name "/tmp/x.txt")
    (neomoon-harper-file-setup)
    (should-not calls)))
