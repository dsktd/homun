;;; claude-livefix-test.el --- ERT for the live patch registry -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -l tests/el/claude-livefix-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'claude-livefix)
(require 'neomoon-test-helper)

(defvar claude-reload--timers)

(defmacro claude-livefix-test--box (&rest body)
  "Run BODY with an empty registry and a patches directory in DIR."
  (declare (indent 0))
  `(neomoon-test-with-temp-dir (dir "livefix")
     (let ((claude-livefix-directory (file-name-as-directory dir))
           (claude-livefix--applied nil)
           (claude-reload--timers nil))
       (unwind-protect (progn ,@body)
         (ignore-errors (fmakunbound 'neomoon-lf-test--f))))))

(defun claude-livefix-test--apply (id file)
  (claude-livefix-apply id file "neomoon-lf-test--f"))

(defun claude-livefix-test--patch(text &optional name)
  (let ((file (expand-file-name (or name "p.el") (expand-file-name "patches/" claude-livefix-directory))))
    (make-directory (file-name-directory file) t)
    (with-temp-file file (insert text))
    file))

(ert-deftest claude-livefix-defaults-are-off-and-capped ()
  (should (eq (default-value 'claude-livefix) 'off))
  (should (= (default-value 'claude-livefix-burst) 3))
  (should (= (default-value 'claude-livefix-burst-window) 600))
  (should (eq (indirect-variable 'claude-livefix-per-hour) 'claude-livefix-burst)))

(ert-deftest claude-livefix-alert-is-a-desk-alert ()
  (require 'claude-attn)
  (let (seen (claude-attn-dir (make-temp-file "attn" t)))
    (cl-letf (((symbol-function 'claude-attn-notify) (lambda (text) (push text seen))))
      (should (equal (claude-livefix-alert "limit") "alerted"))
      (should (equal seen '("limit"))))))

(ert-deftest claude-livefix-apply-redefines-and-undo-restores ()
  (claude-livefix-test--box
    (defun neomoon-lf-test--f (x) (car x))
    (claude-livefix-test--apply "p1" (claude-livefix-test--patch "(defun neomoon-lf-test--f (x) (and (consp x) (car x)))"))
    (should (null (neomoon-lf-test--f 5)))
    (claude-livefix-undo "p1")
    (should-error (neomoon-lf-test--f 5))
    (should (= 1 (neomoon-lf-test--f '(1))))))

(ert-deftest claude-livefix-accepts-neomoon-and-refuses-foreign-prefixes ()
  (unwind-protect
      (progn
        (defun neomoon-lf-test--f (x) (car x))
        (defun org-lf-test--f (x) (car x))
        (claude-livefix--check '(defun neomoon-lf-test--f (x) x) 'neomoon-lf-test--f)
        (should-error (claude-livefix--check '(defun org-lf-test--f (x) x) 'org-lf-test--f)))
    (fmakunbound 'neomoon-lf-test--f)
    (fmakunbound 'org-lf-test--f)))

(ert-deftest claude-livefix-refuses-a-function-that_does_not_exist ()
  (claude-livefix-test--box
    (should-error (claude-livefix-test--apply "p2" (claude-livefix-test--patch "(defun neomoon-lf-test--f () 7)")))
    (should-not (fboundp 'neomoon-lf-test--f))))

(defun claude-livefix-test--refused (body &optional name)
  "Apply a patch BODY for `neomoon-lf-test--f' and answer whether it was refused and nothing loaded."
  (defun neomoon-lf-test--f (x) (car x))
  (let ((old (symbol-function 'neomoon-lf-test--f)))
    (prog1 (and (condition-case nil
                    (progn (claude-livefix-test--apply (or name "pz") (claude-livefix-test--patch body)) nil)
                  (error t))
                (eq old (symbol-function 'neomoon-lf-test--f))
                (not claude-livefix--applied))
      (fmakunbound 'neomoon-lf-test--f))))

(ert-deftest claude-livefix-refuses-code-run-by-the-reader ()
  (claude-livefix-test--box
    (let ((mark (make-temp-name "/tmp/homun-lf-read-")))
      (should (claude-livefix-test--refused
               (format "(defun neomoon-lf-test--f (x) x)\n#.(write-region \"x\" nil %S)" mark)))
      (should (claude-livefix-test--refused
               (format "(defun neomoon-lf-test--f (x) #.(write-region \"x\" nil %S))" mark)))
      (should-not (file-exists-p mark)))))

(defvar claude-livefix--pwned)

(ert-deftest claude-livefix-the-reader-never-runs-patch-code ()
  "A `#.' form is refused by the real path, whatever this Emacs' `read' does."
  (claude-livefix-test--box
    (makunbound 'claude-livefix--pwned)
    (should (claude-livefix-test--refused
             "(defun neomoon-lf-test--f (x) x)\n#.(setq claude-livefix--pwned t)"))
    (should (claude-livefix-test--refused
             "(defun neomoon-lf-test--f (x) #.(setq claude-livefix--pwned t))"))
    (should-not (boundp 'claude-livefix--pwned))))

(ert-deftest claude-livefix-compiles-without-warnings ()
  "No warning, in particular not an unused lexical `read-eval' (a no-op binding)."
  (let* ((dir (make-temp-file "lfc" t))
         (src (expand-file-name "claude-livefix.el" dir))
         (lib (file-name-directory (locate-library "claude-livefix")))
         (out (generate-new-buffer " *lf-compile*")))
    (unwind-protect
        (progn
          (copy-file (locate-library "claude-livefix") src)
          (call-process (expand-file-name invocation-name invocation-directory) nil out nil
                        "-Q" "--batch" "-L" lib "--eval" "(setq byte-compile-error-on-warn nil)"
                        "-f" "batch-byte-compile" src)
          (with-current-buffer out
            (should-not (string-match-p "[Ww]arning" (buffer-string)))))
      (kill-buffer out)
      (delete-directory dir t))))

(ert-deftest claude-livefix-refuses-process-file-network-eval-and-registry-calls ()
  (claude-livefix-test--box
    (dolist (call '("(call-process \"true\")" "(shell-command \"true\")" "(write-region \"\" nil \"/tmp/x\")"
                    "(delete-file \"/tmp/x\")" "(url-retrieve-synchronously \"http://x\")"
                    "(eval '(car x))" "(funcall (intern \"call-process\") \"true\")"
                    "(fset 'car #'cdr)" "(claude-livefix-undo \"p\")" "(claude-errwatch-list 1)"
                    "(advice-add 'call-process :around #'ignore)" "(setq claude-livefix 'auto)"
                    "(setq load-path nil)" "(with-temp-file \"/tmp/x\" (insert \"a\"))"
                    "(make-process :name \"a\" :command '(\"true\"))" "(load \"/tmp/x\")"
                    "(add-hook 'post-command-hook #'ignore)" "(symbol-function 'car)"))
      (should (claude-livefix-test--refused (format "(defun neomoon-lf-test--f (x) %s x)" call))))))

(defun claude-livefix-test--t (text)
  "TEXT with @F as the test function's name."
  (string-replace "@F" "neomoon-lf-test--f" text))

(ert-deftest claude-livefix-refuses-indirect-calls-outside-the-allowlist ()
  "Every way of reaching a function not on the allowlist, earlier bypasses included."
  (claude-livefix-test--box
    (dolist (body '("(funcall (symbol-at-point))" "(apply (thing-at-point 'symbol) nil)"
                    "(mapatoms (lambda (s) s))" "(funcall (car (list 'kill-emacs)))"
                    "(funcall x)" "(apply x nil)" "(funcall 'kill-emacs)" "(apply #'kill-emacs nil)"
                    "(funcall #'@F-missing)" "(alist-get 'a x nil nil #'kill-emacs)"
                    "(plist-get x :a #'kill-emacs)" "(assoc 'a x #'kill-emacs)"
                    "(let ((f #'kill-emacs)) f)" "(let ((f (lambda () 1))) f)"
                    "(let ((case-fold-search nil)) x)" "(message x)" "(apply #'message x nil)"
                    "(pcase x ((pred kill-emacs) 1))" "(pcase x ((app kill-emacs y) y))"
                    "((lambda () (kill-emacs)))" "(symbol-at-point)" "(cl-loop for y in x collect y)"
                    "`(,(kill-emacs))" "(insert \"a\")" "(setq x (kill-emacs))"
                    "(condition-case nil (kill-emacs) (error nil))" "(when x (claude-errwatch-list 1))"))
      (should (claude-livefix-test--refused (claude-livefix-test--t (format "(defun @F (x) %s x)" body)))))
    (dolist (patch '("(advice-add '@F :around #'kill-emacs)"
                     "(advice-add '@F :around 'kill-emacs)"
                     "(advice-add '@F :around (lambda (f x) (funcall x f)))"
                     "(advice-add '@F :before (lambda (f x) (funcall f x)))"
                     "(advice-add '@F :bogus #'ignore)"
                     "(defun @F (x) (interactive (kill-emacs)) x)"
                     "(defun @F (x) (declare (indent 1)) x)"
                     "(cl-defun @F (&optional (x (kill-emacs))) x)"
                     "(defun @F (x) (list #1=(car x) #1#))"))
      (should (claude-livefix-test--refused (claude-livefix-test--t patch))))))

(ert-deftest claude-livefix-accepts-the-common-guard-patterns ()
  (claude-livefix-test--box
    (dolist (patch '("(defun @F (x) (when (consp x) (car x)))"
                     "(defun @F (x) \"Doc.\" (if (null x) nil (car-safe x)))"
                     "(defun @F (x) (and (bufferp x) (buffer-live-p x) (buffer-name x)))"
                     "(defun @F (x) (condition-case err (car x) (wrong-type-argument (message \"lf: %S\" err) nil)))"
                     "(defun @F (x) (ignore-errors (car x)))"
                     "(defun @F (x) (let* ((y (car-safe x)) (z (and (stringp y) (length y)))) (or z 0)))"
                     "(defun @F (x) (pcase x ('nil nil) ((pred consp) 1) (_ 2)))"
                     "(defun @F (x) (pcase x (:a 1) (\"s\" 2) (y (car-safe y))))"
                     "(defun @F (x) (plist-get x :a) (alist-get 'a x) (funcall #'car-safe x))"
                     "(cl-defun @F (&optional (x nil)) (car-safe x))"
                     "(advice-add '@F :around (lambda (orig x) (and (consp x) (funcall orig x))))"
                     "(advice-add '@F :around (lambda (orig &rest args) (when (consp (car args)) (apply orig args))))"
                     "(advice-add '@F :around #'ignore)"))
      (let ((target (intern (claude-livefix-test--t "@F"))))
        (defalias target (lambda (x) (car x)))
        (condition-case err (claude-livefix--check (car (read-from-string (claude-livefix-test--t patch))) target)
          (error (ert-fail (list patch err))))
        (fmakunbound target)))))

(ert-deftest claude-livefix-refuses-a-global-setq-but-allows-locals ()
  (claude-livefix-test--box
    (should (claude-livefix-test--refused "(defun neomoon-lf-test--f (x) (setq case-fold-search nil) x)"))
    (defun neomoon-lf-test--f (x) (car x))
    (claude-livefix-test--apply "pl" (claude-livefix-test--patch
                                     "(defun neomoon-lf-test--f (x) (let ((y x)) (setq y (and (consp y) (car y))) y))"))
    (should (null (neomoon-lf-test--f 5)))))

(ert-deftest claude-livefix-refuses-another-function-than-the-target ()
  (claude-livefix-test--box
    (defun neomoon-lf-test--g () 'g)
    (should (claude-livefix-test--refused "(defun neomoon-lf-test--g () 'bad)"))
    (should (claude-livefix-test--refused "(advice-add 'neomoon-lf-test--g :around #'ignore)"))
    (should (eq 'g (neomoon-lf-test--g)))
    (fmakunbound 'neomoon-lf-test--g)
    (should-error (claude-livefix-apply "px" (claude-livefix-test--patch "(defun car (x) x)") "car"))
    (should-error (claude-livefix-apply "py" (claude-livefix-test--patch "(defun claude-livefix-apply () 1)")
                                        "claude-livefix-apply"))))

(ert-deftest claude-livefix-advice-must-be-a-lambda-or-an-existing-function ()
  (claude-livefix-test--box
    (should (claude-livefix-test--refused "(advice-add 'neomoon-lf-test--f :around (progn (kill-emacs) #'ignore))"))
    (should (claude-livefix-test--refused "(advice-add 'neomoon-lf-test--f :around #'neomoon-lf-test--missing)"))))

(ert-deftest claude-livefix-refuses-a-denied_call_hidden_in_a_macro ()
  (claude-livefix-test--box
    (should (claude-livefix-test--refused "(defun neomoon-lf-test--f (x) (with-temp-file \"/tmp/x\" (insert \"a\")) x)"))
    (should (claude-livefix-test--refused "(defun neomoon-lf-test--f (x) (eval-when-compile (kill-emacs)) x)"))))

(ert-deftest claude-livefix-advice-is-removed-by-undo ()
  (claude-livefix-test--box
    (defun neomoon-lf-test--f (x) (car x))
    (claude-livefix-test--apply "p3" (claude-livefix-test--patch
                                "(advice-add 'neomoon-lf-test--f :around (lambda (f x) (and (consp x) (funcall f x))))"))
    (should (null (neomoon-lf-test--f 5)))
    (claude-livefix-undo "p3")
    (should-error (neomoon-lf-test--f 5))))

(ert-deftest claude-livefix-refuses-forms-other-than-defun-and-advice ()
  (claude-livefix-test--box
    (should-error (claude-livefix-test--apply "p4" (claude-livefix-test--patch "(setq claude-livefix 'auto)")))
    (should-error (claude-livefix-test--apply "p4" (claude-livefix-test--patch "(defun neomoon-lf-test--f () 1) (kill-emacs)")))
    (should-not (fboundp 'neomoon-lf-test--f))
    (should-not claude-livefix--applied)))

(ert-deftest claude-livefix-refuses-a-file-outside-the-patches-directory ()
  (claude-livefix-test--box
    (let ((other (make-temp-file "outside" nil ".el" "(defun neomoon-lf-test--f () 1)")))
      (unwind-protect (should-error (claude-livefix-test--apply "p5" other))
        (delete-file other)))))

(ert-deftest claude-livefix-refuses-while-a-reload-is-pending ()
  (claude-livefix-test--box
    (let ((claude-reload--timers (list "f.el")))
      (should-error (claude-livefix-test--apply "p6" (claude-livefix-test--patch "(defun neomoon-lf-test--f () 1)")))
      (should-not (fboundp 'neomoon-lf-test--f)))))

(ert-deftest claude-livefix-applying-an-id-twice-keeps-the-first-undo ()
  (claude-livefix-test--box
    (defun neomoon-lf-test--f () 'orig)
    (claude-livefix-test--apply "p7" (claude-livefix-test--patch "(defun neomoon-lf-test--f () 'one)"))
    (claude-livefix-test--apply "p7" (claude-livefix-test--patch "(defun neomoon-lf-test--f () 'two)"))
    (claude-livefix-undo "p7")
    (should (eq 'orig (neomoon-lf-test--f)))))

(ert-deftest claude-livefix-calls-today-reads-the-service-ledger ()
  (claude-livefix-test--box
    (with-temp-file (expand-file-name "state.json" claude-livefix-directory)
      (insert (format "{\"calls\": [%d, %d, 1000]}" (float-time) (float-time))))
    (should (= 2 (claude-livefix-calls-today)))))

(ert-deftest claude-livefix-description-states-the-calls-today ()
  (claude-livefix-test--box
    (let ((text (claude-livefix-description)))
      (should (string-match-p "usage" text))
      (should (string-match-p "0/20 today" text)))))

(ert-deftest claude-livefix-approve-writes-the-click-the-service-waits-for ()
  (claude-livefix-test--box
    (claude-livefix-approve "abc123")
    (should (file-exists-p (expand-file-name "approved/abc123" claude-livefix-directory)))
    (should-error (claude-livefix-approve "../x"))))

(ert-deftest claude-livefix-list-names-applied-patches ()
  (claude-livefix-test--box
    (defun neomoon-lf-test--f () 0)
    (claude-livefix-test--apply "p8"(claude-livefix-test--patch "(defun neomoon-lf-test--f () 1)"))
    (should (equal '("p8") (claude-livefix-ids)))))

(provide 'claude-livefix-test)
;;; claude-livefix-test.el ends here
