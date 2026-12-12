;;; claude-preview-test.el --- ERT for live previews of a branch's Elisp -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -L tests/el -l tests/el/claude-preview-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'cl-lib)
(require 'json)
(require 'claude-preview)
(require 'neomoon-test-helper)

(defvar claude-preview-test--events nil)

(defun claude-preview-test--git (dir &rest args)
  (let ((default-directory (file-name-as-directory dir)))
    (apply #'call-process "git" nil nil nil "-c" "user.name=t" "-c" "user.email=t@t" args)))

(defun claude-preview-test--write (file text)
  (make-directory (file-name-directory file) t)
  (with-temp-file file (insert text)))

(defun claude-preview-test--fixture (n)
  "Elisp of the fixture library whose function answers N."
  (format ";;; claude-preview-fixture.el --- f -*- lexical-binding: t -*-\n(defun claude-preview-fixture-f () %d)\n(provide 'claude-preview-fixture)\n" n))

(defun claude-preview-test--tree (root ws branch n)
  "A worktree ROOT/WS/homun on BRANCH whose fixture answers N; returns its path."
  (let ((wt (expand-file-name (concat ws "/homun") root)))
    (claude-preview-test--write (expand-file-name "container/emacs/claude-preview-fixture.el" wt)
                                (claude-preview-test--fixture n))
    (claude-preview-test--write (expand-file-name "tests/el/claude-preview-fixture-test.el" wt)
                                "(require 'ert)\n(require 'claude-preview-fixture)\n(ert-deftest claude-preview-fixture-is-2 () (should (= 2 (claude-preview-fixture-f))))\n")
    (claude-preview-test--git wt "init" "-q" "-b" branch)
    (claude-preview-test--git wt "add" ".")
    (claude-preview-test--git wt "commit" "-q" "-m" "x")
    wt))

(defmacro claude-preview-test--box (&rest body)
  "Run BODY in a scratch root with a main tree whose fixture answers 1."
  (declare (indent 0))
  `(neomoon-test-with-temp-dir (root "preview")
     (let* ((root (file-truename root))
            (neomoon-root root)
            (claude-preview-directory (expand-file-name "state/" root))
            (claude-preview-main-dir (expand-file-name "_tools/homun/container/emacs/" root))
            (claude-preview-queue-dir (expand-file-name "queue/" root))
            (claude-preview--pending nil)
            (claude-preview-test--events nil)
            (claude-preview-emit-function
             (lambda (kind key &optional data) (push (list kind key data) claude-preview-test--events))))
       (claude-preview-test--write (expand-file-name "claude-preview-fixture.el" claude-preview-main-dir)
                                   (claude-preview-test--fixture 1))
       (make-directory claude-preview-queue-dir t)
       (unwind-protect (progn (load (expand-file-name "claude-preview-fixture.el" claude-preview-main-dir) nil t t)
                              ,@body)
         ;; a gate still running belongs to this box: end it before the tree goes
         (dolist (p (process-list))
           (when (string-prefix-p "claude-preview" (process-name p)) (delete-process p)))
         (accept-process-output nil 0.3)
         (ignore-errors (fmakunbound 'claude-preview-fixture-f))
         (claude-preview--stop-timer)))))

(defun claude-preview-test--load (wt files)
  "Start the load of FILES of WT and wait for its gate; a user-error when it failed."
  (claude-preview-test--wait (plist-get (claude-preview-load wt files) :id)))

(defun claude-preview-test--wait (id)
  "Wait until the load ID is no longer checking; its state, a user-error if failed."
  (let (state)
    (while (progn (setq state (cl-find id (claude-preview-states) :key (lambda (e) (plist-get e :id)) :test #'equal))
                  (equal (plist-get state :state) "checking"))
      (accept-process-output nil 0.1))
    (when (equal (plist-get state :state) "failed") (user-error "%s" (plist-get state :why)))
    state))

(defun claude-preview-test--kinds () (mapcar #'car (reverse claude-preview-test--events)))

;;; allowlist

(ert-deftest claude-preview-refuses-the-load-path-files ()
  (dolist (f neomoon-elc-skip) (should (member f claude-preview-refused)))
  (should (member "neomoon-paths.el" claude-preview-refused))
  (should (member "neomoon.el" claude-preview-refused))
  (should (member "cockpit.el" claude-preview-refused))
  (should (member "init.el" claude-preview-refused)))

(ert-deftest claude-preview-worktree-allowlist ()
  (claude-preview-test--box
    (let ((ok (claude-preview-test--tree root "ws" "feature/a" 2)))
      (should (equal ok (claude-preview--worktree ok)))
      (dolist (bad (list (expand-file-name "_tools/homun" root) "/etc" root
                         (expand-file-name "ws" root) (expand-file-name "ws/homun/container" root)))
        (make-directory bad t)
        (should-error (claude-preview--worktree bad) :type 'user-error)))))

(ert-deftest claude-preview-files-allowlist ()
  (claude-preview-test--box
    (let ((wt (claude-preview-test--tree root "ws" "feature/a" 2))
          (emacs-dir "container/emacs/"))
      (dolist (f '("init.el" "neomoon.el" "cockpit.el" "neomoon-paths.el" "neomoon-dir.el" "neomoon-elc.el"))
        (claude-preview-test--write (expand-file-name (concat emacs-dir f) wt) "")
        (should-error (claude-preview--files wt (list f)) :type 'user-error))
      (claude-preview-test--write (expand-file-name "container/emacs/notes.txt" wt) "")
      (should-error (claude-preview--files wt '("notes.txt")) :type 'user-error)
      (should-error (claude-preview--files wt '("../../tests/el/claude-preview-fixture-test.el")) :type 'user-error)
      (should-error (claude-preview--files wt '("/etc/hosts")) :type 'user-error)
      (should-error (claude-preview--files wt '("missing.el")) :type 'user-error)
      (should-error (claude-preview--files wt nil) :type 'user-error)
      (make-symbolic-link "/etc/hostname" (expand-file-name "container/emacs/link.el" wt))
      (should-error (claude-preview--files wt '("link.el")) :type 'user-error)
      (should (equal '("claude-preview-fixture.el")
                     (claude-preview--files wt '("container/emacs/claude-preview-fixture.el")))))))

;;; gate

(ert-deftest claude-preview-gate-refuses-a-warning-and-loads-nothing ()
  (claude-preview-test--box
    (let ((wt (claude-preview-test--tree root "ws" "feature/a" 2)))
      (claude-preview-test--write (expand-file-name "container/emacs/claude-preview-fixture.el" wt)
                                  ";;; x -*- lexical-binding: t -*-\n(defun claude-preview-fixture-f () claude-preview-undefined-zzz)\n(provide 'claude-preview-fixture)\n")
      (should-error (claude-preview-test--load wt '("claude-preview-fixture.el")) :type 'user-error)
      (should (= 1 (claude-preview-fixture-f)))
      (should-not (claude-preview-list))
      (should (member "preview.gate-failed" (claude-preview-test--kinds))))))

(ert-deftest claude-preview-gate-refuses-a-failing-related-test ()
  (claude-preview-test--box
    (let ((wt (claude-preview-test--tree root "ws" "feature/a" 3)))
      (should-error (claude-preview-test--load wt '("claude-preview-fixture.el")) :type 'user-error)
      (should (= 1 (claude-preview-fixture-f)))
      (should-not (claude-preview-list)))))

(ert-deftest claude-preview-gate-passes-and-loads ()
  (claude-preview-test--box
    (let ((wt (claude-preview-test--tree root "ws" "feature/a" 2)))
      (claude-preview-test--load wt '("claude-preview-fixture.el"))
      (should (= 2 (claude-preview-fixture-f))))))

;;; ledger

(ert-deftest claude-preview-ledger-records-branch-sha-files-time ()
  (claude-preview-test--box
    (let* ((wt (claude-preview-test--tree root "ws" "feature/a" 2)))
      (claude-preview-test--load wt '("claude-preview-fixture.el"))
      (let ((e (car (claude-preview-list))))
        (should (equal "feature/a" (plist-get e :branch)))
        (should (string-match-p "\\`[0-9a-f]\\{7,40\\}\\'" (plist-get e :sha)))
        (should (equal '("claude-preview-fixture.el") (plist-get e :files)))
        (should (equal wt (plist-get e :worktree)))
        (should (> (plist-get e :time) 1e9)))
      (should (file-exists-p (expand-file-name "ledger.json" claude-preview-directory)))
      (should (equal '("preview.load") (claude-preview-test--kinds))))))

(ert-deftest claude-preview-a-branch-has-one-entry ()
  (claude-preview-test--box
    (let ((wt (claude-preview-test--tree root "ws" "feature/a" 2)))
      (claude-preview-test--load wt '("claude-preview-fixture.el"))
      (claude-preview-test--load wt '("claude-preview-fixture.el"))
      (should (= 1 (length (claude-preview-list)))))))

(ert-deftest claude-preview-at-most-five-active ()
  (should (= 5 claude-preview-max))
  (claude-preview-test--box
    (let ((claude-preview-max 1)
          (a (claude-preview-test--tree root "ws1" "feature/a" 2))
          (b (claude-preview-test--tree root "ws2" "feature/b" 2)))
      (claude-preview-test--load a '("claude-preview-fixture.el"))
      (should-error (claude-preview-test--load b '("claude-preview-fixture.el")) :type 'user-error)
      (should (= 1 (length (claude-preview-list)))))))

(ert-deftest claude-preview-ledger-of-another-daemon-is-empty ()
  (claude-preview-test--box
    (let ((wt (claude-preview-test--tree root "ws" "feature/a" 2)))
      (claude-preview-test--load wt '("claude-preview-fixture.el"))
      (let ((file (expand-file-name "ledger.json" claude-preview-directory)))
        (with-temp-file file (insert (replace-regexp-in-string
                                      (format "\"pid\":%d" (emacs-pid)) "\"pid\":1"
                                      (with-temp-buffer (insert-file-contents file) (buffer-string)))))
        (should-not (claude-preview-list))))))

;;; revert

(ert-deftest claude-preview-revert-restores-the-main-copy ()
  (claude-preview-test--box
    (let ((wt (claude-preview-test--tree root "ws" "feature/a" 2)))
      (claude-preview-test--load wt '("claude-preview-fixture.el"))
      (should (= 2 (claude-preview-fixture-f)))
      (claude-preview-revert (plist-get (car (claude-preview-list)) :id))
      (should (= 1 (claude-preview-fixture-f)))
      (should-not (claude-preview-list))
      (should (member "preview.revert" (claude-preview-test--kinds))))))

(ert-deftest claude-preview-revert-of-an-unknown-id-is-refused ()
  (claude-preview-test--box
    (should-error (claude-preview-revert "nope") :type 'user-error)))

;;; the end of a preview

(ert-deftest claude-preview-a-main-reload-supersedes-the-preview ()
  (claude-preview-test--box
    (let ((wt (claude-preview-test--tree root "ws" "feature/a" 2)))
      (claude-preview-test--load wt '("claude-preview-fixture.el"))
      (claude-preview-superseded (expand-file-name "claude-preview-fixture.el" claude-preview-main-dir))
      (should-not (claude-preview-list))
      (should (member "preview.superseded" (claude-preview-test--kinds))))))

(ert-deftest claude-preview-a-dropped-branch-is-reverted ()
  (claude-preview-test--box
    (let ((wt (claude-preview-test--tree root "ws" "feature/a" 2)))
      (claude-preview-test--load wt '("claude-preview-fixture.el"))
      (delete-directory wt t)
      (claude-preview-sweep)
      (should (= 1 (claude-preview-fixture-f)))
      (should-not (claude-preview-list))
      (should (member "preview.auto-revert" (claude-preview-test--kinds))))))

(ert-deftest claude-preview-a-failed-land-reverts-and-a-landed-one-clears ()
  (claude-preview-test--box
    (let ((wt (claude-preview-test--tree root "ws" "feature/a" 2)))
      (claude-preview-test--load wt '("claude-preview-fixture.el"))
      (claude-preview-test--write (expand-file-name "1.json" claude-preview-queue-dir)
                                  (format "{\"branch\":\"feature/a\",\"state\":\"gate-failed\",\"submitted\":%d,\"done\":%d}"
                                          (floor (float-time)) (+ 5 (floor (float-time)))))
      (claude-preview-sweep)
      (should (= 1 (claude-preview-fixture-f)))
      (should-not (claude-preview-list))
      (claude-preview-test--load wt '("claude-preview-fixture.el"))
      (claude-preview-test--write (expand-file-name "1.json" claude-preview-queue-dir)
                                  (format "{\"branch\":\"feature/a\",\"state\":\"landed\",\"submitted\":%d,\"done\":%d}"
                                          (floor (float-time)) (+ 5 (floor (float-time)))))
      (claude-preview-sweep)
      (should (= 2 (claude-preview-fixture-f)))
      (should-not (claude-preview-list))
      (should (member "preview.landed" (claude-preview-test--kinds))))))

(ert-deftest claude-preview-a-stale-queue-entry-does-not-revert ()
  (claude-preview-test--box
    (let ((wt (claude-preview-test--tree root "ws" "feature/a" 2)))
      (claude-preview-test--load wt '("claude-preview-fixture.el"))
      (claude-preview-test--write (expand-file-name "1.json" claude-preview-queue-dir)
                                  "{\"branch\":\"feature/a\",\"state\":\"gate-failed\",\"submitted\":1000,\"done\":1001}")
      (claude-preview-sweep)
      (should (= 1 (length (claude-preview-list)))))))

;;; Work page and live reload

(ert-deftest claude-preview-work-page-node-has-a-pill-and-revert ()
  (claude-preview-test--box
    (should-not (claude-preview-node))
    (let ((wt (claude-preview-test--tree root "ws" "feature/a" 2)))
      (claude-preview-test--load wt '("claude-preview-fixture.el"))
      (let ((node (claude-preview-node)))
        (should (eq 'preview (car node)))
        (with-temp-buffer
          (claude-preview-print (cadr (nth 2 node)))
          (should (string-match-p "previewing: feature/a" (buffer-string))))))))

(ert-deftest claude-preview-reload-of-main-clears-the-preview ()
  (claude-preview-test--box
    (let ((wt (claude-preview-test--tree root "ws" "feature/a" 2))
          (claude-reload-log (expand-file-name "log.jsonl" root)))
      (claude-preview-test--load wt '("claude-preview-fixture.el"))
      (claude-reload--finish (expand-file-name "claude-preview-fixture.el" claude-preview-main-dir) nil)
      (should (= 1 (claude-preview-fixture-f)))
      (should-not (claude-preview-list)))))

;;; Not blocking the daemon

(ert-deftest claude-preview-load-returns-while-the-gate-runs ()
  (claude-preview-test--box
    (let* ((wt (claude-preview-test--tree root "ws" "feature/a" 2))
           (t0 (float-time))
           (started (claude-preview-load wt '("claude-preview-fixture.el")))
           (took (- (float-time) t0)))
      (should (< took 0.1))
      (should (equal "checking" (plist-get started :state)))
      (should (= 1 (claude-preview-fixture-f)))
      (should (equal '("checking") (mapcar (lambda (e) (plist-get e :state)) (claude-preview-states))))
      (claude-preview-test--wait (plist-get started :id)))))

(ert-deftest claude-preview-states-say-checking-loaded-failed ()
  (claude-preview-test--box
    (let ((wt (claude-preview-test--tree root "ws" "feature/a" 3)))
      (should-error (claude-preview-test--load wt '("claude-preview-fixture.el")) :type 'user-error)
      (let ((e (car (claude-preview-states))))
        (should (equal "failed" (plist-get e :state)))
        (should (string-match-p "tests failed" (plist-get e :why)))))))

(ert-deftest claude-preview-api-load-answers-json-at-once ()
  (require 'neomoon-api)
  (claude-preview-test--box
    (let* ((wt (claude-preview-test--tree root "ws" "feature/a" 2))
           (out (neomoon-api--preview-json (list (claude-preview-load wt '("claude-preview-fixture.el")))))
           (row (aref (json-parse-string out) 0)))
      (should (equal "checking" (gethash "state" row)))
      (claude-preview-test--wait (gethash "id" row)))))

;;; API

(ert-deftest claude-preview-api-entries-are-registered ()
  (require 'neomoon-api)
  (dolist (n '("preview load" "preview list" "preview revert"))
    (should (assoc n neomoon-api--entries))))

(provide 'claude-preview-test)
;;; claude-preview-test.el ends here
