;;; neomoon-tools-role-style-test.el --- a role's colour without display colours -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -l tests/el/neomoon-tools-role-style-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'cl-lib)
(require 'neomoon-tools)

(defmacro neomoon-tools-role-style-test--with-roles (&rest body)
  "Run BODY with a role registry holding one role, `mechanic', coloured 255 128 0."
  `(let* ((file (make-temp-file "roles" nil ".json"))
          (neomoon-tools--roles nil))
     (cl-letf (((symbol-function 'claude-identity-roles-file) (lambda () file)))
     (unwind-protect
         (progn
           (with-temp-file file
             (insert "{\"mechanic\":{\"name\":\"Bolt\",\"emoji\":\"B\",\"colour\":[255,128,0]}}"))
           ,@body)
       (delete-file file)))))

(ert-deftest neomoon-tools-role-style-without-display-colours ()
  "On a frame that resolves no colour (batch, a terminal, the daemon's first
frame) a role still gets a colour: its own, unblended."
  (neomoon-tools-role-style-test--with-roles
   (cl-letf (((symbol-function 'color-name-to-rgb) (lambda (&rest _) nil)))
     (let ((style (neomoon-tools-role-style "mechanic")))
       (should (equal (plist-get style :name) "Bolt"))
       (should (equal (downcase (plist-get style :color)) "#ff8000"))))))

(ert-deftest neomoon-tools-role-style-blends-with-theme ()
  "With display colours the role colour moves towards the foreground, keeping #RRGGBB."
  (neomoon-tools-role-style-test--with-roles
   (cl-letf (((symbol-function 'face-foreground) (lambda (&rest _) "#ffffff"))
             ((symbol-function 'face-background) (lambda (&rest _) "#000000"))
             ((symbol-function 'color-name-to-rgb)
              (lambda (name &rest _) (if (equal name "#ffffff") '(1.0 1.0 1.0) '(0.0 0.0 0.0)))))
     (let ((colour (plist-get (neomoon-tools-role-style "mechanic") :color)))
       (should (string-match-p "\\`#[0-9a-fA-F]\\{6\\}\\'" colour))
       (should-not (equal (downcase colour) "#ff8000"))))))

(ert-deftest neomoon-tools-role-style-manager-name-from-registry ()
  "The manager's name is the registry's, not the agent identity's fallback."
  (let* ((file (make-temp-file "roles" nil ".json"))
         (neomoon-tools--roles nil)
         (claude-agent-name "Manager"))
    (cl-letf (((symbol-function 'claude-identity-roles-file) (lambda () file)))
    (unwind-protect
        (progn
          (with-temp-file file
            (insert "{\"manager\":{\"name\":\"Zed\",\"emoji\":\"Z\",\"colour\":[1,2,3]}}"))
          (should (equal (plist-get (neomoon-tools-role-style "manager") :name) "Zed")))
      (delete-file file)))))

(ert-deftest neomoon-tools-role-colour-is-the-style-colour-or-the-agents ()
  "One source: a role's colour is its style's, an unknown role or none gets the agents'."
  (neomoon-tools-role-style-test--with-roles
   (cl-letf (((symbol-function 'color-name-to-rgb) (lambda (&rest _) nil))
             ((symbol-function 'facep) (lambda (_) nil))
             ((symbol-function 'face-foreground)
              (lambda (face &rest _) (and (eq face 'font-lock-type-face) "#123456"))))
     (should (equal (neomoon-tools-role-colour "mechanic")
                    (plist-get (neomoon-tools-role-style "mechanic") :color)))
     (should (equal (neomoon-tools-role-colour "nobody") "#123456"))
     (should (equal (neomoon-tools-role-colour) "#123456")))))

(ert-deftest neomoon-tools-role-subagents-reads-the-registry-entry ()
  (neomoon-tools-role-style-test--with-roles
   (should-not (neomoon-tools-role-subagents "mechanic"))
   (with-temp-file file
     (insert "{\"mechanic\":{\"subagents\":{\"name\":\"bits\",\"thread\":false}}}"))
   (setq neomoon-tools--roles nil)
   (let ((look (neomoon-tools-role-subagents "mechanic")))
     (should (equal (alist-get 'name look) "bits"))
     (should (eq (alist-get 'thread look) :json-false)))))
