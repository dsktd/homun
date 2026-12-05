;;; neomoon-obsolete-test.el --- ERT: the old homun- names still work -*- lexical-binding: t -*-

;; What a host's own init.el uses: an old feature name, an old variable set with `setopt',
;; an old mode command and its hook.

(require 'ert)
(require 'homun-obsolete)

(ert-deftest neomoon-obsolete-feature-stub-loads-the-new-feature ()
  (require 'homun-layout)
  (should (featurep 'neomoon-layout)))

(ert-deftest neomoon-obsolete-old-variable-sets-the-new-one ()
  (require 'homun-layout)
  (let ((neomoon-layout-narrow-width neomoon-layout-narrow-width))
    (setopt homun-layout-narrow-width 77)
    (should (= neomoon-layout-narrow-width 77))))

(ert-deftest neomoon-obsolete-old-function-calls-the-new-one ()
  (require 'homun-layout)
  (should (eq (indirect-function 'homun-layout-apply)
              (indirect-function 'neomoon-layout-apply))))

(ert-deftest neomoon-obsolete-after-load-on-the-old-feature-runs ()
  ;; A host's `with-eval-after-load' on the old name runs when only the new file is loaded.
  (require 'neomoon-work)
  (should (featurep 'homun-work))
  (let (ran)
    (with-eval-after-load 'homun-work (setq ran t))
    (should ran)))

(ert-deftest neomoon-obsolete-loads-over-a-live-buffer-local-old-variable ()
  ;; A daemon that loaded the old module first holds `defvar-local' variables: the file must still load to its end.
  (let* ((dir (file-name-directory (locate-library "homun-obsolete.el")))
         (emacs (expand-file-name invocation-name invocation-directory))
         (out (generate-new-buffer " *obsolete-test*"))
         (code (call-process
                emacs nil out nil "-Q" "--batch" "-L" dir
                ;; the old variable is already there, buffer-local, as in a running daemon
                "--eval" "(defvar-local homun-stage-tab nil)"
                "-l" "homun-obsolete"
                ;; loaded twice: the second time every alias exists already
                "--eval" "(load (locate-library \"homun-obsolete.el\") nil t)"
                "--eval" "(unless (featurep 'homun-obsolete) (error \"obsolete file did not reach its end\"))"
                "--eval" "(unless (fboundp 'homun-layout-apply) (error \"function aliases missing\"))")))
    (unwind-protect (should (zerop code))
      (kill-buffer out))))

(ert-deftest neomoon-obsolete-transient-edit-under-the-old-name-reaches-the-new-prefix ()
  ;; A host's init.el adds suffixes to a menu by its old name.
  (require 'neomoon-menu)
  (let ((before (copy-tree (get 'neomoon-menu-board 'transient--layout))))
    (unwind-protect
        (progn (transient-append-suffix 'homun-menu-board (list 0 -1 -1) (list "Z" "obsolete-probe" #'ignore))
               (should (string-match-p "obsolete-probe" (format "%S" (get 'neomoon-menu-board 'transient--layout)))))
      (put 'neomoon-menu-board 'transient--layout before))))

(ert-deftest neomoon-obsolete-local-leader-prefix-keeps-its-old-name ()
  (require 'neomoon-leader)
  (let ((new (neomoon-leader-local-define 'neomoon-obsolete-test-mode '(("f" . ignore)))))
    (should (eq 'neomoon-leader-local/neomoon-obsolete-test-mode new))
    (should (fboundp 'homun-leader-local/neomoon-obsolete-test-mode))
    (should (get 'homun-leader-local/neomoon-obsolete-test-mode 'transient--prefix))))

(ert-deftest neomoon-obsolete-clients-still-reach-the-rpc-and-capability-functions ()
  ;; Python, Go and Rust clients send (homun-rpc); a host's init.el may call homun-has.
  (require 'neomoon-api)
  (require 'neomoon-host)
  (should (eq (indirect-function 'homun-rpc) (indirect-function 'neomoon-rpc)))
  (should (eq (indirect-function 'homun-has) (indirect-function 'neomoon-has))))

(ert-deftest neomoon-obsolete-claude-cockpit-and-claude-homun-still-work ()
  ;; A host's config calls (claude-cockpit) through emacsclient and may require claude-homun.
  (require 'claude-homun)
  (should (featurep 'neomoon-tools))
  (should (eq (indirect-function 'claude-cockpit) (indirect-function 'neomoon-cockpit)))
  (should (eq (indirect-function 'claude-homun) (indirect-function 'neomoon-tools)))
  (should (eq (indirect-function 'claude-homun-role-style) (indirect-function 'neomoon-tools-role-style))))

;; An old init.el block: the updater is missing, the gateway's neomoon-boot.el brings it.
(require 'neomoon-compat)
(defvar neomoon-dir)
(defvar homun-conf)

(defconst neomoon-obsolete-test--source
  (expand-file-name "container/emacs/homun-init.el"
                    (locate-dominating-file (or load-file-name buffer-file-name default-directory) "container")))

(defun neomoon-obsolete-test--boot (dir)
  "Write neomoon-boot.el into DIR as the gateway serves it; its file name."
  (let ((file (expand-file-name "neomoon-boot.el" dir)))
    (with-temp-file file
      (insert-file-contents neomoon-obsolete-test--source)
      (while (search-forward "(setq homun-conf nil)" nil t) (replace-match ";; neomoon-conf-line" t t))
      (goto-char (point-min))
      (while (search-forward "\n(homun-start)\n" nil t) (replace-match "\n;; neomoon-start-line\n" t t)))
    file))

(ert-deftest neomoon-obsolete-boot-defines-the-updater-and-keeps-conf ()
  (let* ((dir (make-temp-file "boot" t)) (neomoon-dir (file-name-as-directory dir))
         (homun-conf '(:url "https://h/" :key "k" :pin "p" :device "d"))
         (user-init-file (expand-file-name "init.el" dir)))
    (unwind-protect
        (progn (neomoon-obsolete-test--boot dir)
               (fmakunbound 'neomoon--check) ; the old block
               (neomoon-compat-boot)
               (should (fboundp 'neomoon--check))
               (should (fboundp 'neomoon--delta))
               (should (equal homun-conf '(:url "https://h/" :key "k" :pin "p" :device "d")))
               (should (equal neomoon-dir (file-name-as-directory dir))))
      (fmakunbound 'neomoon--check)
      (delete-directory dir t))))

(ert-deftest neomoon-obsolete-boot-rewrites-the-init-block ()
  (let* ((dir (make-temp-file "boot" t)) (init (expand-file-name "init.el" dir))
         (boot (neomoon-obsolete-test--boot dir))
         (conf "(setq homun-conf '(:url \"https://h/x/\" :key \"k\\\"ey\" :pin \"p\" :device \"d\"))"))
    (unwind-protect
        (progn
          (with-temp-file init
            (insert "(setq a 1)\n;; homun begin -*- lexical-binding: t -*-: old\n" conf "\n(defun old ())\n(homun-start)\n;; homun end\n(setq b 2)\n"))
          (should (neomoon-compat-boot-rewrite init boot))
          (let ((text (with-temp-buffer (insert-file-contents init) (buffer-string))))
            (should (string-prefix-p "(setq a 1)\n;; homun begin" text))
            (should (string-suffix-p ";; homun end\n(setq b 2)\n" text))
            (should (string-match-p (regexp-quote (concat conf "\n")) text))
            (should (string-match-p "(defun neomoon--check " text))
            (should-not (string-match-p "(defun old " text))
            (should (string-match-p "^(homun-start)$" text)))
          (should (= 1 (length (directory-files dir nil "\\`init\\.el\\.bak-"))))
          (should-not (neomoon-compat-boot-rewrite init boot))) ; already current
      (delete-directory dir t))))

(ert-deftest neomoon-obsolete-boot-rewrite-aborts-without-markers ()
  (let* ((dir (make-temp-file "boot" t)) (init (expand-file-name "init.el" dir))
         (boot (neomoon-obsolete-test--boot dir))
         (old ";; homun begin\n(setq homun-conf '(:key \"k\"))\n(homun-start)\n"))
    (unwind-protect
        (progn
          (with-temp-file init (insert old))
          (should-not (neomoon-compat-boot-rewrite init boot))
          (should (equal (with-temp-buffer (insert-file-contents init) (buffer-string)) old))
          (should-not (directory-files dir nil "\\.bak-")))
      (delete-directory dir t))))

(provide 'neomoon-obsolete-test)
;;; neomoon-obsolete-test.el ends here
