;;; claude-identity-test.el --- the agent's default name -*- lexical-binding: t -*-
;; bin/neom-ert tests/el/claude-identity-test.el

(require 'ert)
(require 'claude-identity)

(defmacro claude-identity-test--with-env (json role &rest body)
  "Run BODY with ROLES_FILE holding JSON and CLAUDE_ROLE ROLE; no local agent.json."
  `(let ((file (make-temp-file "roles" nil ".json"))
         (process-environment (append (list (format "CLAUDE_ROLE=%s" ,role)
                                            "X=1")
                                      process-environment)))
     (unwind-protect
         (progn (with-temp-file file (insert ,json))
                (setenv "ROLES_FILE" file)
                ,@body)
       (delete-file file))))

(ert-deftest claude-identity-default-name-from-registry ()
  (claude-identity-test--with-env "{\"manager\":{\"name\":\"Zed\"},\"mechanic\":{\"name\":\"Bo\"}}" "mechanic"
    (should (equal (claude-identity-default-name) "Bo")))
  (claude-identity-test--with-env "{\"manager\":{\"name\":\"Zed\"}}" ""
    (should (equal (claude-identity-default-name) "Zed"))))

(ert-deftest claude-identity-default-name-falls-back-to-role-key ()
  (claude-identity-test--with-env "{\"mechanic\":{}}" "mechanic"
    (should (equal (claude-identity-default-name) "Mechanic"))))

(provide 'claude-identity-test)
