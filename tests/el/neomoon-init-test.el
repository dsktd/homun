;;; neomoon-init-test.el --- The phone's bootstrap block: delta update and fallback -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)

(defmacro neomoon-test--with-dir (spec &rest body)
  "Run BODY with (VAR) bound to a fresh temporary directory, deleted afterwards."
  (declare (indent 1))
  `(let ((,(car spec) (make-temp-file "neomoon-init" t)))
     (unwind-protect (progn ,@body) (delete-directory ,(car spec) t))))

;; The block ends in its start call: evaluate every form but that one.
(let ((file (expand-file-name "container/emacs/homun-init.el"
                              (locate-dominating-file (or load-file-name buffer-file-name default-directory) "container"))))
  (with-temp-buffer
    (insert-file-contents file)
    (goto-char (point-min))
    (condition-case nil
        (while t
          (let ((form (read (current-buffer))))
            (unless (equal form '(homun-start)) (eval form t))))
      (end-of-file nil))))

(defvar neomoon-test-loaded nil)
(defvar neomoon-test-asked nil)

(defun neomoon-test--sha (s) (secure-hash 'sha256 s))

(defun neomoon-test--put (dir name body)
  (with-temp-file (expand-file-name name dir) (set-buffer-multibyte nil) (insert body)))

(defun neomoon-test--read (dir name)
  (with-temp-buffer (insert-file-contents (expand-file-name name dir)) (buffer-string)))

(defun neomoon-test--manifest (files)
  "The body of GET /client/manifest for FILES, an alist of (NAME . BODY)."
  (mapconcat (lambda (f) (format "%s %s %d\n" (neomoon-test--sha (cdr f)) (car f) (length (cdr f)))) files ""))

(defun neomoon-test--gateway (files)
  "A fake `neomoon--get' over FILES, an alist of (NAME . BODY); the paths asked
are recorded in `neomoon-test-asked'."
  (lambda (path &rest _)
    (push path neomoon-test-asked)
    (cond ((equal path "client/manifest") (neomoon-test--manifest files))
          ((string-prefix-p "client?files=" path)
           (mapconcat (lambda (n) (let ((b (cdr (assoc n files)))) (format "%s %s %d\n%s\n" (neomoon-test--sha b) n (length b) b)))
                      (split-string (substring path (length "client?files=")) ",") ""))
          (t (error "unexpected %s" path)))))

(defun neomoon-test--launch ()
  (load (expand-file-name "claude-remote.el" homun-dir) nil t))

(defun neomoon-test--async (get)
  "An async GET stand-in that answers at once from the sync stand-in GET."
  (lambda (path callback) (funcall callback t (funcall get path))))

(defun neomoon-test--delta ()
  "Run `neomoon--delta' and return its result; an error message fails the test."
  (let (result)
    (neomoon--delta (lambda (n msg) (should-not msg) (setq result n)))
    result))

(ert-deftest neomoon-init-plan-names-changed-and-removed ()
  (neomoon-test--with-dir (dir)
    (let ((homun-dir (file-name-as-directory dir)))
      (neomoon-test--put dir "a.el" "(a)")
      (neomoon-test--put dir "b.el" "(old)")
      (neomoon-test--put dir "c.el" "(c)")
      (let ((plan (neomoon--plan (neomoon--manifest (neomoon-test--manifest '(("a.el" . "(a)") ("b.el" . "(new)") ("d.el" . "(d)")))))))
        (should (equal (car plan) '("b.el" "d.el")))
        (should (equal (cdr plan) '("c.el")))))))

(ert-deftest neomoon-init-delta-fetches-only-what-differs ()
  (neomoon-test--with-dir (dir)
    (let* ((homun-dir (file-name-as-directory dir)) (neomoon-test-asked nil) (neomoon-test-loaded nil)
           (new "(push 'b neomoon-test-loaded)"))
      (neomoon-test--put dir "a.el" "(a)")
      (neomoon-test--put dir "b.el" "(old)")
      (neomoon-test--put dir "gone.el" "(x)")
      (cl-letf (((symbol-function 'neomoon--get-async) (neomoon-test--async (neomoon-test--gateway `(("a.el" . "(a)") ("b.el" . ,new))))))
        (should (= 2 (neomoon-test--delta))))
      (should (equal (reverse neomoon-test-asked) '("client/manifest" "client?files=b.el")))
      (should (equal (neomoon-test--read dir "b.el") new))
      (should-not (file-exists-p (expand-file-name "gone.el" dir)))
      (should (equal neomoon-test-loaded '(b)))
      ;; nothing differs: only the manifest is asked
      (setq neomoon-test-asked nil)
      (cl-letf (((symbol-function 'neomoon--get-async) (neomoon-test--async (neomoon-test--gateway `(("a.el" . "(a)") ("b.el" . ,new))))))
        (should (= 0 (neomoon-test--delta))))
      (should (equal neomoon-test-asked '("client/manifest"))))))

(ert-deftest neomoon-init-delta-refuses-a-changed-start-file ()
  (neomoon-test--with-dir (dir)
    (let ((homun-dir (file-name-as-directory dir)) (neomoon-test-asked nil))
      (neomoon-test--put dir "claude-remote.el" "(old)")
      (cl-letf (((symbol-function 'neomoon--get-async) (neomoon-test--async (neomoon-test--gateway '(("claude-remote.el" . "(new)"))))))
        (should (eq 'incompatible (neomoon-test--delta))))
      (should (equal neomoon-test-asked '("client/manifest")))
      (should (equal (neomoon-test--read dir "claude-remote.el") "(old)")))))

(ert-deftest neomoon-init-good-start-promotes-the-cache ()
  (neomoon-test--with-dir (dir)
    (let ((homun-dir (file-name-as-directory dir)) (neomoon-test-loaded nil))
      (neomoon-test--put dir "claude-remote.el" "(push 'ok neomoon-test-loaded)")
      (cl-letf (((symbol-function 'neomoon--launch) #'neomoon-test--launch) ((symbol-function 'run-at-time) #'ignore))
        (neomoon--boot t))
      (should (equal neomoon-test-loaded '(ok)))
      (should (equal (neomoon-test--read dir "good/claude-remote.el") "(push 'ok neomoon-test-loaded)")))))

(ert-deftest neomoon-init-corrupt-cache-rolls-back-to-good ()
  (neomoon-test--with-dir (dir)
    (let ((homun-dir (file-name-as-directory dir)) (neomoon-test-loaded nil) (msg nil))
      (neomoon-test--put dir "claude-remote.el" "(push 'ok neomoon-test-loaded)")
      (cl-letf (((symbol-function 'neomoon--launch) #'neomoon-test--launch) ((symbol-function 'run-at-time) #'ignore))
        (neomoon--boot nil))            ; a clean start: good/ is the cache
      (setq neomoon-test-loaded nil)
      (neomoon-test--put dir "claude-remote.el" "(this is (broken")
      (cl-letf (((symbol-function 'neomoon--launch) #'neomoon-test--launch) ((symbol-function 'run-at-time) #'ignore)
                ((symbol-function 'homun-sync) (lambda () (error "offline")))
                ((symbol-function 'message) (lambda (f &rest a) (setq msg (apply #'format f a)))))
        (neomoon--boot t))
      (should (equal neomoon-test-loaded '(ok)))
      (should (equal (neomoon-test--read dir "claude-remote.el") "(push 'ok neomoon-test-loaded)"))
      (should (string-match-p "last good copy" msg))
      (should (string-match-p "neomoon-retry" msg)))))

(ert-deftest neomoon-init-corrupt-cache-is-fetched-again-first ()
  (neomoon-test--with-dir (dir)
    (let ((homun-dir (file-name-as-directory dir)) (neomoon-test-loaded nil) (msg nil))
      (neomoon-test--put dir "claude-remote.el" "(this is (broken")
      (cl-letf (((symbol-function 'neomoon--launch) #'neomoon-test--launch) ((symbol-function 'run-at-time) #'ignore)
                ((symbol-function 'homun-sync) (lambda () (neomoon-test--put dir "claude-remote.el" "(push 'fresh neomoon-test-loaded)")))
                ((symbol-function 'message) (lambda (f &rest a) (setq msg (apply #'format f a)))))
        (neomoon--boot t))
      (should (equal neomoon-test-loaded '(fresh)))
      (should (string-match-p "fetched again" msg))
      (should (file-exists-p (expand-file-name "good/claude-remote.el" dir))))))

(defvar neomoon-test-big 0)

(ert-deftest neomoon-load-sliced-yields-between-forms ()
  "A slow file loads in several timer slices, none holding Emacs for the whole file."
  (neomoon-test--with-dir (dir)
    (let ((file (expand-file-name "big.el" dir)) (neomoon-load-slice 0.01) result (calls 0) (longest 0))
      (with-temp-file file
        (insert ";;; big.el -*- lexical-binding: t -*-\n")
        (dotimes (_ 6) (insert "(sleep-for 0.02)\n(setq neomoon-test-big (1+ neomoon-test-big))\n")))
      (setq neomoon-test-big 0)
      (cl-letf* ((orig (symbol-function 'run-at-time))
                 ((symbol-function 'run-at-time)
                  (lambda (&rest a) (cl-incf calls) (apply orig a))))
        (let ((t0 (float-time)))
          (neomoon--load-sliced file (lambda (e) (setq result (list e))))
          (setq longest (- (float-time) t0)))
        (should-not result)
        (with-timeout (5 (error "never finished"))
          (while (not result) (accept-process-output nil 0.02))))
      (should (equal result '(nil)))
      (should (= neomoon-test-big 6))
      (should (>= calls 3))
      (should (< longest 0.06)))))

(ert-deftest neomoon-load-sliced-reports-error ()
  (neomoon-test--with-dir (dir)
    (let ((file (expand-file-name "bad.el" dir)) result)
      (with-temp-file file (insert "(error \"boom\")\n"))
      (neomoon--load-sliced file (lambda (e) (setq result (list e))))
      (should (equal result '("boom"))))))

;; An unchanged check is one request (the manifest) and reports how long it took.
(ert-deftest neomoon-init-check-nothing-new-is-one-request-and-timed ()
  (neomoon-test--with-dir (dir)
    (let ((neomoon-dir (file-name-as-directory dir)) (neomoon-test-asked nil) (neomoon-update-state nil) done)
      (neomoon-test--put dir "a.el" "(a)")
      (cl-letf (((symbol-function 'neomoon--get-async) (neomoon-test--async (neomoon-test--gateway '(("a.el" . "(a)"))))))
        (neomoon--check (lambda (s) (setq done s))))
      (should (equal neomoon-test-asked '("client/manifest")))
      (should (= 0 (plist-get done :changed)))
      (should (numberp (plist-get done :took)))
      (should (>= (plist-get done :took) 0)))))

(ert-deftest neomoon-init-dot-files-are-not-code ()
  (neomoon-test--with-dir (dir)
    (let ((neomoon-dir (file-name-as-directory dir)))
      (neomoon-test--put dir "a.el" "(a)")
      (neomoon-test--put dir ".dir-locals.el" "((nil (indent-tabs-mode)))")
      (neomoon--promote)
      (should-not (file-exists-p (expand-file-name "good/.dir-locals.el" dir)))
      (should-not (neomoon--good-differs-p))
      (should (equal (neomoon--manifest (format "%s .dir-locals.el 3\n" (make-string 64 ?a))) nil)))))

(provide 'neomoon-init-test)
;;; neomoon-init-test.el ends here
