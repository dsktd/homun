;;; neomoon-compile-test.el --- ERT for neomoon-compile.el -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -l tests/el/neomoon-compile-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'neomoon-compile)

(defun neomoon-compile-test--run (command)
  "Run COMMAND in /tmp; return (NAME OUTPUT STATUS) once its status file exists."
  (let* ((neomoon-compile-dir (file-name-as-directory (make-temp-file "hc" t)))
         (id (format "t%d" (random 100000)))
         (name (neomoon-compile-start "/tmp" command id))
         (status (expand-file-name (concat id ".status") neomoon-compile-dir))
         (n 0))
    (while (and (not (file-exists-p status)) (< (cl-incf n) 100))
      (accept-process-output nil 0.1))
    (list name
          (with-temp-buffer (insert-file-contents (expand-file-name (concat id ".out") neomoon-compile-dir))
                            (buffer-string))
          (string-to-number (with-temp-buffer (insert-file-contents status) (buffer-string))))))

(ert-deftest neomoon-compile-status-and-output ()
  (let ((r (neomoon-compile-test--run "echo hello; exit 3")))
    (should (string-prefix-p "*compile: tmp: echo hello; exit 3" (nth 0 r)))
    (should (string-match-p "hello" (nth 1 r)))
    (should (= 3 (nth 2 r)))
    (should (= 0 (nth 2 (neomoon-compile-test--run "true"))))
    (should (null (get-buffer-window (nth 0 r) t)))))

(ert-deftest neomoon-compile-keeps-newest-twenty ()
  (let ((neomoon-compile-keep 2))
    (dotimes (_ 4) (neomoon-compile-test--run "true"))
    (accept-process-output nil 0.2)
    (should (= 2 (length (seq-filter (lambda (b) (buffer-local-value 'neomoon-compile--id b))
                                     (buffer-list)))))))

(ert-deftest neomoon-compile-refuses-bad-input ()
  (should-error (neomoon-compile-start "/nonexistent-dir" "true" "x"))
  (should-error (neomoon-compile-start "/tmp" "true" "../x")))

(defun neomoon-compile-test--wait (id)
  "The result of run ID once it is done."
  (let ((n 0) r)
    (while (and (not (eq t (plist-get (setq r (neomoon-compile-result id)) :done))) (< (cl-incf n) 300))
      (accept-process-output nil 0.1))
    r))

(defun neomoon-compile-test--checkout (name text)
  "A fake git checkout under ~/claude holding NAME with TEXT; return the file."
  (make-directory (expand-file-name "~/claude") t) ; the temp HOME has none
  (let* ((dir (make-temp-file (expand-file-name "~/claude/.neomoon-compile-test-") t))
         (file (expand-file-name name dir)))
    (make-directory (expand-file-name ".git" dir))
    (with-temp-file file (insert text))
    file))

(ert-deftest neomoon-compile-ert-run-and-check ()
  (let* ((neomoon-compile-dir (file-name-as-directory (make-temp-file "hc" t)))
         (file (neomoon-compile-test--checkout
                "probe-test.el"
                ";;; probe-test.el -*- lexical-binding: t -*-\n(require 'ert)\n(ert-deftest probe-a () (should t))\n(ert-deftest probe-b () (should nil))\n(defun probe-c () (probe-undefined-fn))\n")))
    (unwind-protect
        (let ((r (neomoon-compile-test--wait (neomoon-compile-ert file "probe-a"))))
          (should (= 0 (plist-get r :status)))
          (should (seq-some (lambda (l) (string-match-p "Ran 1 test" l)) (plist-get r :summary)))
          (setq r (neomoon-compile-test--wait (neomoon-compile-ert file ".")))
          (should (/= 0 (plist-get r :status)))
          (should (seq-some (lambda (l) (string-match-p "unexpected" l)) (plist-get r :summary)))
          (setq r (neomoon-compile-test--wait (neomoon-compile-check file)))
          (should (seq-some (lambda (l) (string-match-p "Warning.*probe-undefined-fn" l)) (plist-get r :summary)))
          (should-not (file-exists-p (concat file "c"))))
      (delete-directory (file-name-directory file) t))))

(ert-deftest neomoon-compile-ert-runs-under-a-scratch-home ()
  "No test started by ert_run can reach the live ~/claude/.services: its HOME is a
scratch directory, as under tests/el/run.sh, removed when the run ends."
  (let* ((neomoon-compile-dir (file-name-as-directory (make-temp-file "hc" t)))
         (file (neomoon-compile-test--checkout
                "home-test.el"
                ";;; home-test.el -*- lexical-binding: t -*-\n(require 'ert)\n(defconst home-out (concat load-file-name \".home\"))\n(ert-deftest home-a () (write-region (format \"%S\" (list (expand-file-name \"~/claude/.services/\") (getenv \"HOMUN_REAL_HOME\"))) nil home-out))\n")))
    (unwind-protect
        (let ((r (neomoon-compile-test--wait (neomoon-compile-ert file "."))))
          (should (= 0 (plist-get r :status)))
          (pcase-let ((`(,services ,real)
                       (with-temp-buffer (insert-file-contents (concat file ".home"))
                                         (read (current-buffer)))))
            (should (string-prefix-p "/var/tmp/homun-test-home-" services))
            (should-not (equal services (expand-file-name "~/claude/.services/")))
            ;; the bus guard (00-bus-guard-test.el) still finds the live spool to watch
            (should (equal real (or (getenv "HOMUN_REAL_HOME") (getenv "HOME"))))
            (should-not (file-exists-p (expand-file-name "../.." services)))))
      (delete-directory (file-name-directory file) t))))

(ert-deftest neomoon-compile-batch-refuses ()
  (should-error (neomoon-compile-ert "/etc/hosts" "."))
  (should-error (neomoon-compile-ert (expand-file-name "~/claude/CLAUDE.md") "."))
  (let ((file (neomoon-compile-test--checkout "x.el" "")))
    (unwind-protect (should-error (neomoon-compile-ert file "(eval-bad)"))
      (delete-directory (file-name-directory file) t)))
  (should-error (neomoon-compile-result "../x"))
  (should (eq :json-false (plist-get (neomoon-compile-result "never-ran") :done))))
