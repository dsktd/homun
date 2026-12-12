;;; nm-api-test.el --- tests of nm-api, nm-keys, nm-apps and nm-settings -*- lexical-binding: t -*-

(require 'ert)
(require 'nm)

(defun nm-api-test-ok (&rest words)
  "The body of the successful call WORDS, or fail."
  (let ((r (nm-api-call words)))
    (should (string-prefix-p "ok\n" r))
    (substring r 3)))

(ert-deftest nm-api-registry-answers-the-used-entries ()
  (dolist (name '("api list" "api schema" "variable get" "variable set" "buffer get" "buffer props"
                  "window get" "face get" "library check" "daemon get" "load file" "mode set"
                  "live reload" "live result" "errors list" "errors triage" "patch apply"
                  "patch undo" "patch list" "patch approve" "patch alert" "settings get"
                  "settings set" "view refresh" "transcript refresh" "board get" "compose get"
                  "ui click" "compile start" "compile result" "compile check" "ert run"))
    (should (assoc name nm-api--entries))))

(ert-deftest nm-api-errors-are-codes ()
  (should (string-prefix-p "err unknown" (nm-api-call '("no such"))))
  (should (string-prefix-p "err invalid" (nm-api-call '("buffer get" "chars" "x"))))
  (should (string-prefix-p "err invalid" (nm-api-call '("buffer get" "bogus" "1"))))
  (should (string-prefix-p "err invalid" (nm-api-call '("buffer props"))))
  (should (string-prefix-p "err refused" (nm-api-call '("variable get" "name" "auth-source")))))

(ert-deftest nm-api-schema-is-json ()
  (let ((rows (json-parse-string (nm-api-test-ok "api" "schema") :array-type 'list)))
    (should (> (length rows) 25))
    (should (equal (gethash "name" (car rows)) "api list"))))

(ert-deftest nm-api-reads-and-caps ()
  (let ((nm-api-result-max 10))
    (should (string-match-p "cut" (nm-api-call '("daemon get" "view" "probe")))))
  (should (string-match-p "tree" (nm-api-test-ok "daemon" "get" "view" "ping")))
  (with-temp-buffer
    (rename-buffer "nm-api-test-buf" t)
    (insert "hello world")
    (should (string-match-p "hello" (nm-api-test-ok "buffer" "get" "name" (buffer-name))))))

(ert-deftest nm-api-variable-set-only-nm ()
  (let ((nm-api-timeout 5))
    (should (string-prefix-p "err refused" (nm-api-call '("variable set" "name" "fill-column" "value" "5"))))))

(ert-deftest nm-api-bus-request-is-answered ()
  (let* ((dir (make-temp-file "nmbus" t)) (nm-root dir)
         (m (json-serialize `((id . "r1") (to . ,(nm-api--daemon)) (topic . "rpc") (kind . "request")
                              (ts . ,(floor (float-time))) (from . "t")
                              (body . ((words . ["api" "list"])))))))
    (unwind-protect
        (progn (nm-api--answer m)
               (let ((reply (nm-api--bus "replies" "r1.json")))
                 (should (file-exists-p reply))
                 (should (string-match-p "api list" (with-temp-buffer (insert-file-contents reply) (buffer-string))))))
      (delete-directory dir t))))

(ert-deftest nm-keys-table-builds-the-map-and-menu ()
  (let ((nm-keys--rows nil) (nm-keys-leader "C-c n") (nm-keys-map nil))
    (nm-keys-init)
    (should (>= (length nm-keys--rows) 6))
    (should (eq (lookup-key nm-keys-map "t") 'nm-talk))
    (nm-keys-add 'nm-board-pin "p" "view")
    (should (eq (lookup-key nm-keys-map "p") 'nm-board-pin))
    (should (equal (mapcar #'car (nm-keys-rows "tools")) '(nm-keys-tools)))
    (should (assoc "view" (mapcar (lambda (c) (cons (nth 2 (assoc (cdr c) nm-keys--rows)) 1))
                                  (nm-keys--candidates nm-keys--rows))))))

(ert-deftest nm-apps-register-wires-commands-sources-points ()
  (let ((nm-keys--rows nil) (nm-apps--table nil) (nm-source--defs nil) (nm-start-hook nil))
    (nm-apps-register 'demo '(:commands ((nm-talk "d" "demo")) :sources (("demo" ignore ignore))
                                        :points ((nm-start-hook . ignore))))
    (should (assq 'nm-talk nm-keys--rows))
    (should (assoc "demo" nm-source--defs))
    (should (memq 'ignore nm-start-hook))
    (should-error (nm-apps-register 'bad '(:points ((kill-emacs-hook . ignore)))) :type 'user-error)))

(ert-deftest nm-apps-index-lists-the-shipped-apps ()
  (let ((nm-apps-index nil))
    (load (expand-file-name "apps/apps" nm-dir) nil t)
    (should (memq 'nm-wisp nm-apps-index))))

(ert-deftest nm-settings-set-keeps-and-restores ()
  (let* ((nm-state--docs (make-hash-table :test #'equal)) (nm-state--dirty nil) (nm-state--subs nil)
         (dir (make-temp-file "nmset" t)) (nm-root dir) (old nm-op-ack-wait))
    (unwind-protect
        (progn (should (assq 'nm-op-ack-wait (mapcar (lambda (v) (cons v 1)) (nm-settings-vars))))
               (should (string-match-p "nm-op-ack-wait" (nm-api-test-ok "settings" "get")))
               (should (string-prefix-p "err refused" (nm-api-call '("settings set" "var" "fill-column" "value" "3"))))
               (nm-settings-restore)
               (nm-api-test-ok "settings" "set" "var" "nm-op-ack-wait" "value" "9")
               (should (= nm-op-ack-wait 9))
               (should (file-exists-p (nm-ui-file "settings")))
               (nm-api-test-ok "settings" "set" "var" "nm-op-ack-wait" "reset" "yes")
               (should (= nm-op-ack-wait old)))
      (set-default 'nm-op-ack-wait old)
      (delete-directory dir t))))

(provide 'nm-api-test)
;;; nm-api-test.el ends here
