;;; nm-look-test.el --- the desktop's look, captured and applied -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)
(require 'nm-look)
(require 'nm-shim)
(require 'nm-doctor)

(defmacro nm-look-test--with (&rest body)
  "Run BODY on a fresh replica, themes and root; nothing leaks out."
  (declare (indent 0))
  `(let* ((nm-root (make-temp-file "nm-look" t)) (nm-state--docs (make-hash-table :test #'equal))
          (nm-state--dirty nil) (nm-state--subs nil) (nm-look--missing-fonts nil)
          (custom-enabled-themes nil) (custom-known-themes (copy-sequence custom-known-themes))
          (custom-theme-load-path (list t)) (nm-look--sub nil) (nm-look--local-sub nil))
     (unwind-protect (progn ,@body) (delete-directory nm-root t))))

(defun nm-look-test--doc (json) (nm-state-load "look" (nm-shim--decode json)))

(ert-deftest nm-look-private-settings-are-not-written ()
  (should (nm-look--private-p 'nm-remote-dir "x"))
  (should (nm-look--private-p 'nm-remote-link-key "x"))
  (should (nm-look--private-p 'nm-foo "/home/x/file"))
  (should (nm-look--private-p 'nm-apps '(a)))
  (should-not (nm-look--private-p 'nm-board-width 40)))

(ert-deftest nm-look-capture-has-faces-and-settings-without-host-things ()
  (nm-look-test--with
    (nm-state-load "ui/settings" '((nm-board-width . 40) (nm-remote-dir . "/home/x/") (nm-remote-link-key . "k")))
    (let ((doc (nm-look-capture)))
      (should (assoc "nm-title" (alist-get "faces" doc nil nil #'equal)))
      (should (equal (alist-get "settings" doc nil nil #'equal) '(("nm-board-width" . "40"))))
      (should-not (string-match-p "/home" (json-encode doc))))))

(ert-deftest nm-look-publish-writes_once ()
  (nm-look-test--with
    (nm-look-publish)
    (let ((time (file-attribute-modification-time (file-attributes (nm-look-file)))))
      (should (alist-get 'faces (nm-test-look-json)))
      (nm-look-publish)
      (should (equal time (file-attribute-modification-time (file-attributes (nm-look-file))))))))

(defun nm-test-look-json ()
  (with-temp-buffer (insert-file-contents (nm-look-file)) (nm-shim--decode (buffer-string))))

(ert-deftest nm-look-no-document-changes-nothing ()
  (nm-look-test--with
    (let (called)
      (cl-letf (((symbol-function 'load-theme) (lambda (&rest _) (setq called t))))
        (nm-look-apply))
      (should-not called))))

(ert-deftest nm-look-loads-an-available-theme ()
  (nm-look-test--with
    (let (loaded)
      (nm-look-test--doc "{\"theme\":{\"modus-vivendi\":{\"order\":0,\"source\":null}},\"faces\":{}}")
      (cl-letf (((symbol-function 'custom-available-themes) (lambda () '(modus-vivendi)))
                ((symbol-function 'load-theme) (lambda (n &rest _) (push n loaded) (push n custom-enabled-themes))))
        (nm-look-apply))
      (should (equal loaded '(modus-vivendi))))))

(defconst nm-look-test--source
  "(deftheme nm-test-look \"t\")\n(custom-theme-set-faces 'nm-test-look '(nm-title ((t :foreground \"#112233\"))))\n(provide-theme 'nm-test-look)\n")

(ert-deftest nm-look-source-theme-is-written-and-loaded ()
  (nm-look-test--with
    (nm-look-test--doc (json-encode `((theme . ((nm-test-look . ((order . 0) (source . ,nm-look-test--source)))))
                                      (faces . ((nm-title . "(:foreground \"#112233\")"))))))
    (unwind-protect
        (progn (nm-look-apply)
               (should (memq 'nm-test-look custom-enabled-themes))
               (should (equal (face-attribute 'nm-title :foreground nil nil) "#112233")))
      (disable-theme 'nm-test-look) (disable-theme 'nm-look))))

(ert-deftest nm-look-unsafe-source-is-refused-and-faces-apply-directly ()
  (nm-look-test--with
    (let ((evil "(deftheme nm-bad \"t\")\n(shell-command \"touch /tmp/nm-look-bad\")\n"))
      (should-not (nm-look--safe-source-p evil 'nm-bad))
      (should (nm-look--safe-source-p nm-look-test--source 'nm-test-look))
      (nm-look-test--doc (json-encode `((theme . ((nm-bad . ((order . 0) (source . ,evil)))))
                                        (faces . ((nm-warn-test . "(:foreground \"red\")")
                                                  (nm-note . "(:slant italic :bogus 1)"))))))
      (nm-look-apply)
      (should-not (memq 'nm-bad custom-enabled-themes))
      (should-not (file-exists-p "/tmp/nm-look-bad"))
      (disable-theme 'nm-look))))

(ert-deftest nm-look-settings-are-checked-and-private-ones-skipped ()
  (nm-look-test--with
    (let ((old (default-value 'nm-doctor-timeout)))
      (unwind-protect
          (progn
            (nm-look-test--doc (json-encode '((settings . ((nm-doctor-timeout . "12") (nm-doctor-command . "(\"rm\")")
                                                           (nm-not-a-setting . "1"))))))
            (nm-look-apply)
            (should (= 12 (default-value 'nm-doctor-timeout)))
            (should (equal (default-value 'nm-doctor-command) '("neomoon-doctor" "json")))
            (nm-look-test--doc (json-encode '((settings . ((nm-doctor-timeout . "\"slow\""))))))
            (nm-look-apply)
            (should (= 12 (default-value 'nm-doctor-timeout))))
        (set-default 'nm-doctor-timeout old)))))

(ert-deftest nm-look-missing-font-is-logged-once ()
  (nm-look-test--with
    (let (messages)
      (nm-look-test--doc "{\"font\":{\"default\":{\"family\":\"Nope Mono\",\"height\":120}}}")
      (cl-letf (((symbol-function 'nm-look--installed-p) #'ignore)
                ((symbol-function 'message) (lambda (f &rest a) (push (apply #'format f a) messages))))
        (nm-look-apply) (nm-look-apply))
      (should (= 1 (length messages))))))

(ert-deftest nm-look-installed-font-is-used ()
  (nm-look-test--with
    (let (set)
      (nm-look-test--doc "{\"font\":{\"default\":{\"family\":\"Real Mono\",\"height\":130}}}")
      (cl-letf (((symbol-function 'nm-look--installed-p) (lambda (_) t))
                ((symbol-function 'set-face-attribute) (lambda (face _f &rest a) (push (cons face a) set))))
        (nm-look-apply))
      (should (member '(default :height 130) set))
      (should (member '(default :family "Real Mono") set)))))

(ert-deftest nm-look-remote-starts-following ()
  (nm-look-test--with
    (let ((nm-transport 'remote) applied)
      (cl-letf (((symbol-function 'nm-look-apply) (lambda () (push t applied))))
        (nm-look--start)
        (nm-state-load "look" '((faces)))
        (nm-state-flush))
      (should (>= (length applied) 2)))))

;;; nm-look-test.el ends here
