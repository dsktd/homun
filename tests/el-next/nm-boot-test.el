;;; nm-boot-test.el --- the device's boot: versions, the whole-set load, the roll back -*- lexical-binding: t -*-

;; The gateway is a function here (`nm-boot-get-function'): it serves a
;; bundle made of a few small files, so each test names what the device
;; fetched.  The last test is the plan's: a batch Emacs loads the bundle as
;; it was at each of the last ten commits that changed it, then updates to
;; the bundle of this tree, the whole set in manifest order.

(require 'ert)
(require 'cl-lib)
(require 'nm-reload)
(require 'nm-boot)
(require 'nm-boot-test-util)

(ert-deftest nm-boot-order-file-is-current ()
  "The checked-in load order is the dependency sort of the checked-in files."
  (let* ((tree (expand-file-name "container/emacs-next/" nm-boot-test--root))
         (files (append (directory-files tree t "\\`[^.].*\\.el\\'")
                        (directory-files (concat tree "apps/") t "\\`[^.].*\\.el\\'")
                        (directory-files (concat tree "remote/") t "\\`[^.].*\\.el\\'")
                        (directory-files (concat tree "phone/") t "\\`[^.].*\\.el\\'")))
         (order (mapcar #'file-name-nondirectory
                        (nm-reload-order
                         (seq-remove (lambda (f) (equal (file-name-nondirectory f) "init.el"))
                                     files)))))
    (should (equal (split-string (nm-source-text (concat tree "remote/bundle.order")) "\n" t)
                   order))
    (should (member "nm-boot.el" order))
    ;; a file comes after every file of the bundle it requires
    (should (< (cl-position "nm-remote-link.el" order :test #'equal)
               (cl-position "nm-remote.el" order :test #'equal)))))

(ert-deftest nm-boot-block-is-the-contract ()
  "The init.el block is the text the gateway writes for a tunnel device."
  (should (equal (format nm-boot-block '(:url "http://127.0.0.1:18443/" :device "laptop"))
                 (nm-source-text (expand-file-name "tests/contract/nm-boot-block.txt"
                                                   nm-boot-test--root)))))

(ert-deftest nm-boot-manifest-must-match-its-version ()
  (let ((text (nm-boot-test--manifest (nm-boot-test--bundle 'one))))
    (should (equal (mapcar #'cadr (cdr (nm-boot-manifest text)))
                   '("nm-boot.el" "nm-t-a.el" "nm-t-b.el")))
    (should-error (nm-boot-manifest (replace-regexp-in-string "nm-t-a" "nm-t-x" text)))
    (should-error (nm-boot-manifest (concat text "junk\n")))
    (should-error (nm-boot-manifest "<html>not found</html>"))))

(ert-deftest nm-boot-gives-the-files-ten-minutes-and-the-rest-one ()
  "A slow relay took longer than a short limit for the whole set."
  (should (= 600 (nm-boot-wait "client/bundle")))
  (should (= 600 (nm-boot-wait "client/bundle?files=nm-a.el")))
  (should (= 60 (nm-boot-wait "client/bundle/manifest")))
  (should (= 60 (nm-boot-wait "pair"))))

(ert-deftest nm-boot-first-start-fetches-loads-in-order-and-keeps-it ()
  (nm-boot-test--with
    (let ((v (nm-boot-test--version nm-boot-test--serves)))
      (should (equal (nm-boot) v))
      (should (equal nm-boot-test--value '(one a b)))
      (should (equal (reverse nm-boot-test--asked)
                     '("client/bundle/manifest" "client/bundle" "started")))
      (should (equal (list nm-boot-version (nm-boot-pointer "current") (nm-boot-pointer "good"))
                     (list v v v)))
      (should (equal nm-remote-link-key "tunnel"))
      (should-not nm-remote-link-ca-file)
      (should (file-exists-p (expand-file-name "nm-boot.el" nm-boot-dir)))
      ;; the next start asks the gateway nothing
      (setq nm-boot-test--asked nil nm-boot-test--value nil)
      (should (equal (nm-boot) v))
      (should (equal (reverse nm-boot-test--asked) '("client/bundle/manifest" "started")))
      (should (equal nm-boot-test--value '(one a b))))))

(ert-deftest nm-boot-start-takes-the-served-version-over-the-held-one ()
  (nm-boot-test--with
    (let ((one (nm-boot)))
      (setq nm-boot-test--serves (nm-boot-test--bundle 'two))
      (let ((two (nm-boot-test--version nm-boot-test--serves)))
        (should-not (equal one two))
        (should (equal (nm-boot) two))
        (should (equal nm-boot-test--value '(two a b)))
        (should (equal (nm-boot-pointer "current") two))))))

(ert-deftest nm-boot-start-offline-keeps-the-held-version ()
  (nm-boot-test--with
    (let ((one (nm-boot)))
      (setq nm-boot-test--value nil)
      (let ((nm-boot-get-function (lambda (&rest _) (error "Cannot reach the gateway"))))
        (should (equal (nm-boot) one))
        (should (equal nm-boot-test--value '(one a b)))))))

(ert-deftest nm-boot-failed-held-version-tries-the-served-one ()
  "A held version that fails with no good one is not final."
  (nm-boot-test--with
    (setq nm-boot-test--serves (nm-boot-test--bundle 'one t))
    (let ((bad (nm-boot-fetch)) (calls 0) (fixed (nm-boot-test--bundle 'two)))
      (nm-boot--write (nm-boot--file "current") bad)
      (let ((nm-boot-get-function
             (lambda (path &rest r)
               ;; the quick check cannot reach it, the retry can
               (when (and (equal path "client/bundle/manifest") (= 1 (cl-incf calls)))
                 (error "Cannot reach the gateway"))
               (setq nm-boot-test--serves fixed)
               (apply #'nm-boot-test--gateway path r))))
        (should (equal (nm-boot) (nm-boot-test--version fixed)))
        (should (equal nm-boot-test--value '(two a b)))
        (should nm-boot-started)))))

(ert-deftest nm-boot-update-fetches-only-what-differs ()
  (nm-boot-test--with
    (nm-boot)
    (setq nm-boot-test--serves (nm-boot-test--bundle 'two) nm-boot-test--asked nil)
    (let ((manifest (nm-boot-manifest (nm-boot-test--manifest nm-boot-test--serves))))
      (should (equal (nm-boot-missing manifest) '("nm-t-a.el")))
      (let ((v (nm-boot-fetch)))
        (should (equal (reverse nm-boot-test--asked)
                       '("client/bundle/manifest" "client/bundle?files=nm-t-a.el")))
        (should (equal (nm-boot-switch v) v))
        (should (equal nm-boot-test--value '(two a b)))
        (nm-boot-promote)
        (should (equal (directory-files (expand-file-name "versions" nm-boot-dir) nil "\\`[0-9a-f]")
                       (list v)))))))

(ert-deftest nm-boot-stage-refuses-a-set-that-is-not-the-manifests ()
  (nm-boot-test--with
    (let* ((files (nm-boot-test--bundle 'one)) (text (nm-boot-test--manifest files))
           (v (nm-boot-test--version files)))
      ;; a file is missing from the fetch
      (should-error (nm-boot-stage text (nm-boot-test--frames (cdr files))))
      ;; a body that is not the one its line names
      (should-error (nm-boot-stage text (replace-regexp-in-string
                                         "defun nm-t-a" "defun nm-t-z" (nm-boot-test--frames files))))
      ;; a fetch cut short
      (should-error (nm-boot-stage text (substring (nm-boot-test--frames files) 0 -20)))
      (should-not (file-exists-p (expand-file-name (concat "versions/" v) nm-boot-dir)))
      (should (equal (nm-boot-stage text (nm-boot-test--frames files)) v)))))

(ert-deftest nm-boot-update-that-fails-mid-load-leaves-the-good-version-running ()
  "The step's done-when: the previous version runs, whole, and it is said."
  (nm-boot-test--with
    (let ((one (nm-boot)) (two (nm-boot-test--version (nm-boot-test--bundle 'two t))))
      (setq nm-boot-test--serves (nm-boot-test--bundle 'two t))
      (should (equal (nm-boot-switch (nm-boot-fetch)) one))
      ;; the first file of version two was loaded, then version one whole again
      (should (equal nm-boot-test--value '(one a b)))
      (should (equal (funcall 'nm-t-a) 'one))
      (should (equal (list nm-boot-version (nm-boot-pointer "current") (nm-boot-pointer "good"))
                     (list one one one)))
      (should (equal (car (nm-boot-failed)) two))
      (should (string-match-p (format "version %s failed (boom); version %s runs again" two one)
                              (cdr (nm-boot-failed))))
      (should (equal (caar nm-boot-test--said) "error"))
      (should (string-match-p "boom" (cdar nm-boot-test--said)))
      ;; a start after it runs the good version and keeps the failure for the settings page
      (should (equal (nm-boot) one))
      (should (equal (car (nm-boot-failed)) two))
      ;; a later version that loads forgets it
      (setq nm-boot-test--serves (nm-boot-test--bundle 'three))
      (let ((three (nm-boot-fetch)))
        (should (equal (nm-boot-switch three) three))
        (nm-boot-promote)
        (should-not (nm-boot-failed))))))

(ert-deftest nm-boot-start-that-fails-goes-back-to-the-good-version ()
  (nm-boot-test--with
    (let ((one (nm-boot)))
      (setq nm-boot-test--serves (nm-boot-test--bundle 'two t))
      ;; version two is made current without having been loaded (a crash mid-update)
      (let ((two (nm-boot-fetch)))
        (nm-boot--write (nm-boot--file "current") two)
        (setq nm-boot-test--asked nil nm-boot-started nil)
        (should (equal (nm-boot) one))
        (should nm-boot-started)
        (should (equal (reverse nm-boot-test--asked) '("client/bundle/manifest" "started")))
        (should (equal (nm-boot-pointer "current") one))
        (should (equal (car (nm-boot-failed)) two))))))

(ert-deftest nm-boot-with-nothing-that-starts-says-so-and-leaves-the-old-client ()
  (nm-boot-test--with
    (setq nm-boot-test--serves (nm-boot-test--bundle 'one t))
    (should-not (nm-boot))
    (should-not nm-boot-started)
    (should (string-match-p "no good version" (cdr (nm-boot-failed))))
    (should nm-boot-test--said)
    (should-not (advice-member-p #'nm-boot--old-off 'homun-start))
    ;; a gateway that cannot be reached is a failure said, not an error in init.el
    (delete-directory nm-boot-dir t)
    (let ((nm-boot-get-function (lambda (&rest _) (error "Cannot reach the gateway"))))
      (should-not (nm-boot))
      (should (string-match-p "no start: Cannot reach" (cdr (nm-boot-failed)))))))

(ert-deftest nm-boot-install-writes-the-block-before-the-old-clients ()
  (nm-boot-test--with
    (let ((old ";;; -*- lexical-binding: t -*-\n(setq mine 1)\n;; homun begin\n(homun-start)\n;; homun end\n"))
      (write-region old nil user-init-file nil 'silent)
      (nm-boot-install '(:url "https://h/neomoon-gateway/" :key "k" :pin "p" :device "neomoon-phone"))
      (nm-boot-install '(:url "https://h/neomoon-gateway/" :key "k2" :pin "p" :device "neomoon-phone"))
      (let ((text (nm-source-text user-init-file)))
        (should (= 1 (cl-count-if (lambda (l) (string-prefix-p ";; nm-boot begin" l))
                                  (split-string text "\n"))))
        (should (string-match-p ":key \"k2\"" text))
        (should (< (string-match ";; nm-boot end" text) (string-match ";; homun begin" text)))
        (should (string-prefix-p ";;; -*- lexical-binding: t -*-\n(setq mine 1)\n;; nm-boot begin" text))
        ;; the block is Lisp that reads
        (with-temp-buffer (insert text) (goto-char (point-min))
                          (should (condition-case nil (while t (read (current-buffer)))
                                    (end-of-file t)))))
      (nm-boot-uninstall)
      (should (equal (nm-source-text user-init-file) old)))
    ;; a device with no init.el gets one
    (delete-file user-init-file)
    (nm-boot-install '(:url "http://127.0.0.1:1/" :device "laptop"))
    (should (string-prefix-p ";; -*- lexical-binding: t; -*-\n;; nm-boot begin"
                             (nm-source-text user-init-file)))))

(ert-deftest nm-boot-adopt-takes-the-old-clients-link-and-its-certificate ()
  (nm-boot-test--with
    (let ((ca (expand-file-name "old-ca.pem" dir)))
      (write-region "-----BEGIN CERTIFICATE-----\nAAEC\n-----END CERTIFICATE-----\n" nil ca
                    nil 'silent)
      (nm-boot-adopt "https://h/neomoon-gateway/" "k" "neomoon-phone" ca)
      ;; the pin is the SHA-256 of the certificate's DER, here the bytes 0, 1, 2
      (should (equal nm-boot-conf
                     '(:url "https://h/neomoon-gateway/" :key "k"
                            :pin "ae4b3280e56e2faf83f414a6e3dabe9d5fbe18976544c05fed121accb85b53fc"
                            :device "neomoon-phone")))
      (should (file-exists-p (expand-file-name "ca.pem" nm-boot-dir)))
      (should (string-match-p ":key \"k\"" (nm-source-text user-init-file)))
      ;; so the first fetch asks for no certificate
      (should (nm-boot))
      (should-not (member "ca.crt" nm-boot-test--asked))
      (should (equal nm-remote-link-ca-file (expand-file-name "ca.pem" nm-boot-dir))))))

(defvar homun-conf)
(defvar neomoon-dir)

(ert-deftest nm-boot-adopts-a-paired-old-client-without-a-code ()
  "A device with the old client's key starts with no pairing."
  (nm-boot-test--with
    (let* ((neomoon-dir (file-name-as-directory dir))
           (homun-conf '(:url "https://h/g/" :key "oldkey" :device "neomoon-phone")))
      (write-region "-----BEGIN CERTIFICATE-----\nAAEC\n-----END CERTIFICATE-----\n"
                    nil (expand-file-name "ca.pem" dir) nil 'silent)
      (should (nm-boot-adopt-paired))
      (should (equal (plist-get nm-boot-conf :key) "oldkey"))
      (should (equal (plist-get nm-boot-conf :device) "neomoon-phone"))
      (should (nm-boot))
      (should-not (member "pair" nm-boot-test--asked))
      (should (equal nm-remote-link-key "oldkey")))))

(ert-deftest nm-boot-does-not-adopt-an-unpaired-old-client ()
  (nm-boot-test--with
    (let ((neomoon-dir (file-name-as-directory dir)))
      (dolist (old '(nil
                     (:url "https://h/g/" :code "abcdefgh12345678.s" :pin "p")
                     (:url "https://h/g/" :key "")
                     (:key "k")
                     ;; a key but no certificate to trust
                     (:url "https://h/g/" :key "k")))
        (let ((homun-conf old) (before nm-boot-conf))
          (should-not (nm-boot-adopt-paired))
          (should (equal nm-boot-conf before))))
      (should-not (file-exists-p user-init-file)))))

(ert-deftest nm-boot-running-silences-the-old-start-and-leave-gives-it-back ()
  (nm-boot-test--with
    (let (old)
      (nm-boot-install nm-boot-conf)
      (nm-boot)
      ;; the old client's block comes later in init.el and defines its start then
      (eval '(defun homun-start (&optional _w) (push 'old nm-boot-test--said)) t)
      (funcall 'homun-start)
      (should-not nm-boot-test--said)
      (cl-letf (((symbol-function 'nm-stop) (lambda () (setq old 'stopped))))
        (nm-boot-leave))
      (should (eq old 'stopped))
      (should (equal nm-boot-test--said '(old)))
      (should-not nm-boot-started)
      (should-not (string-match-p "nm-boot" (nm-source-text user-init-file))))))

(ert-deftest nm-boot-trades-a-pairing-code-for-the-key-once ()
  (nm-boot-test--with
    (nm-boot-install '(:url "http://127.0.0.1:1/" :code "abcdefgh12345678.s3cret"
                            :pin "p" :device "neomoon-phone"))
    (should (nm-boot))
    (should (equal (plist-get nm-boot-conf :key) "k9"))
    (should-not (plist-get nm-boot-conf :code))
    (should (equal nm-remote-link-key "k9"))
    (let ((text (nm-source-text user-init-file)))
      (should (string-match-p ":key \"k9\"" text))
      (should-not (string-match-p "s3cret" text)))
    (should (equal (car (last nm-boot-test--asked)) "pair"))))

;;; Updating from the bundles of the last commits

(defun nm-boot-test--git (&rest args)
  "The output of git ARGS in the repository, or nil when it fails."
  (with-temp-buffer
    (let ((default-directory nm-boot-test--root))
      (and (eql 0 (ignore-errors (apply #'call-process "git" nil '(t nil) nil args)))
           (buffer-string)))))

(defun nm-boot-test--tree-bundle (tree)
  "The bundle of the checkout TREE (a container/emacs-next/), in load order."
  (let* ((files (seq-remove
                 (lambda (f) (equal (file-name-nondirectory f) "init.el"))
                 (apply #'append (directory-files tree t "\\`[^.].*\\.el\\'")
                        (mapcar (lambda (sub)
                                  (let ((dir (expand-file-name sub tree)))
                                    (and (file-directory-p dir)
                                         (directory-files dir t "\\`[^.].*\\.el\\'"))))
                                '("remote/" "phone/"))))))
    (mapcar (lambda (f) (cons (file-name-nondirectory f)
                              (encode-coding-string (nm-source-text f) 'utf-8 t)))
            (nm-reload-order files))))

(defun nm-boot-test--old-tree (commit dir)
  "Check container/emacs-next/ of COMMIT out under DIR; the tree, or nil."
  (let ((default-directory nm-boot-test--root))
    (and (eql 0 (call-process-shell-command
                 (format "git archive %s container/emacs-next | tar -x -C %s"
                         commit (shell-quote-argument dir))))
         (expand-file-name "container/emacs-next/" dir))))

(ert-deftest nm-boot-updates-from-the-last-ten-bundles ()
  "A device on any of the last ten bundles loads this tree's whole, in order."
  (let* ((commits (split-string
                   (or (nm-boot-test--git "log" "-n" "10" "--format=%H" "--"
                                          ":(glob)container/emacs-next/*.el"
                                          ":(glob)container/emacs-next/phone/*.el"
                                          ":(glob)container/emacs-next/remote/*.el")
                       "")
                   "\n" t))
         (work (file-name-as-directory (make-temp-file "nmboot-old" t)))
         (new (nm-boot-test--tree-bundle
               (expand-file-name "container/emacs-next/" nm-boot-test--root)))
         (emacs (expand-file-name invocation-name invocation-directory))
         (boot (expand-file-name "container/emacs-next/remote/nm-boot.el" nm-boot-test--root))
         (coding-system-for-write 'binary)
         (done 0))
    (skip-unless (and commits (executable-find "tar")))
    (unwind-protect
        (progn
          (write-region (nm-boot-test--manifest new) nil (concat work "new.manifest") nil 'silent)
          (write-region (nm-boot-test--frames new) nil (concat work "new.frames") nil 'silent)
          (dolist (commit commits)
            (let* ((dir (file-name-as-directory (expand-file-name commit work)))
                   (tree (progn (make-directory dir) (nm-boot-test--old-tree commit dir)))
                   (old (and tree (nm-boot-test--tree-bundle tree))))
              (should old)
              (write-region (nm-boot-test--manifest old) nil (concat dir "manifest") nil 'silent)
              (write-region (nm-boot-test--frames old) nil (concat dir "frames") nil 'silent)
              (with-temp-buffer
                (let ((code (call-process
                             emacs nil t nil "-Q" "--batch" "-l" boot "--eval"
                             (prin1-to-string
                              `(let* ((nm-boot-dir ,(concat dir "device/"))
                                      (nm-boot-report-function #'ignore)
                                      (read (lambda (f) (nm-boot--read (expand-file-name f ,dir))))
                                      (old (nm-boot-stage (funcall read "manifest")
                                                          (funcall read "frames")))
                                      (new nil))
                                 (unless (equal (nm-boot-switch old) old)
                                   (message "the old bundle does not load") (kill-emacs 3))
                                 (setq new (nm-boot-stage (funcall read "../new.manifest")
                                                          (funcall read "../new.frames")))
                                 (unless (and (equal (nm-boot-switch new) new)
                                              (equal nm-boot-version new) (fboundp 'nm-remote)
                                              (not (nm-boot-failed)))
                                   (kill-emacs 4)))))))
                  ;; a commit whose own bundle does not load is not a version a device ran
                  (unless (eql code 3)
                    (setq done (1+ done))
                    (unless (eql code 0)
                      (ert-fail (format "update from %s: exit %s: %s" (substring commit 0 8) code
                                        (buffer-string)))))))))
          (message "updated from %d of the last %d bundles" done (length commits))
          (should (> done 0)))
      (delete-directory work t))))

;;; nm-boot-test.el ends here
