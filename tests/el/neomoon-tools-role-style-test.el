;;; neomoon-tools-role-style-test.el --- a role's colour without display colours -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -l tests/el/neomoon-tools-role-style-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'cl-lib)
(require 'neomoon-tools)

(defmacro neomoon-tools-role-style-test--with-roles (&rest body)
  "Run BODY with a role registry holding one role, `mechanic', coloured 255 128 0."
  `(let ((neomoon-tools-roles-file (make-temp-file "roles" nil ".json"))
         (neomoon-tools--roles nil))
     (unwind-protect
         (progn
           (with-temp-file neomoon-tools-roles-file
             (insert "{\"mechanic\":{\"name\":\"Bolt\",\"emoji\":\"B\",\"colour\":[255,128,0]}}"))
           ,@body)
       (delete-file neomoon-tools-roles-file))))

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
