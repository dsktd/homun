;;; claude-remote-home-role-test.el --- ERT for switching roles on the phone -*- lexical-binding: t -*-
;; bin/neom-ert tests/el/claude-remote-home-role-test.el

(require 'ert)
(require 'cl-lib)
(require 'claude-remote-home)
(require 'neomoon-role)
(require 'claude-remote)
(require 'neomoon-tools)

(defmacro claude-remote-home-role-test--phone (&rest body)
  "BODY on a phone: no local transcripts, the gateway's glance names the roles,
the recipient starts at the manager."
  `(let ((claude-transcript-phone t) (claude-remote-home-role "manager")
         (claude-phone-glance '(:roles ["manager" "mechanic" "coach"]))
         (claude-role-names nil) (neomoon-tools--roles nil))
     (cl-letf (((symbol-function 'claude-board--mains) #'ignore)
               ((symbol-function 'claude-bus-roles) (lambda () '("manager" "events" "stage" "user")))
               ((symbol-function 'claude-role-name) #'identity)
               ((symbol-function 'frame-toggle-on-screen-keyboard) #'ignore)
               ((symbol-function 'claude-remote-home--compose-draw) #'ignore))
       ,@body)))

(ert-deftest claude-remote-home-role-switch-steps-through-the-gateway-roles ()
  "Next role (the phone menu's N, gt) moves the recipient through the glance's
roles and back; the phone has no local transcript to find them by."
  (claude-remote-home-role-test--phone
   (neomoon-switch-role)
   (should (equal claude-remote-home-role "mechanic"))
   (should (equal (neomoon-role-current) "mechanic"))
   (neomoon-switch-role)
   (should (equal claude-remote-home-role "coach"))
   (neomoon-switch-role)
   (should (equal claude-remote-home-role "manager"))
   (neomoon-switch-role-previous)
   (should (equal claude-remote-home-role "coach"))))

(ert-deftest claude-remote-home-role-list-is-the-glance-roles ()
  "The roles to write to are the registry's from the glance, the manager first,
in a fixed order; bus directories that are no role are not offered."
  (claude-remote-home-role-test--phone
   (should (equal (claude-remote-home--roles) '("manager" "mechanic" "coach")))
   (setq claude-remote-home-role "coach")
   (should (equal (claude-remote-home--roles) '("manager" "mechanic" "coach")))))

;; The gateway streams every role's session: the primary's as SESSION, another's as ROLE/SESSION.

(defmacro claude-remote-home-role-test--streamed (&rest body)
  "BODY with a phone directory holding a streamed manager session s1 and a
mechanic session s2."
  `(let* ((claude-remote-dir (file-name-as-directory (make-temp-file "remote" t)))
          (claude-remote--seen nil))
     (unwind-protect
         (progn
           (claude-remote--handle (list :kind "transcript" :source "s1" :data '(:type "user" :uuid "u1")) t)
           (claude-remote--handle (list :kind "transcript" :source "mechanic/s2" :data '(:type "user" :uuid "u2")) t)
           (neomoon-remote-transcript-flush)
           ,@body)
       (delete-directory claude-remote-dir t))))

(ert-deftest claude-remote-home-role-each-role-has-its-transcript ()
  "The transcript shown is the recipient's: the manager's at the top of the
directory, another role's under its key; the role of a streamed file is read back
from where it lies."
  (claude-remote-home-role-test--phone
   (claude-remote-home-role-test--streamed
    (let ((manager (expand-file-name "s1.jsonl" (claude-remote--path "transcript")))
          (mechanic (expand-file-name "mechanic/s2.jsonl" (claude-remote--path "transcript"))))
      (should (equal (claude-remote-transcript-file) manager))
      (setq claude-remote-home-role "mechanic")
      (should (equal (claude-remote-transcript-file) mechanic))
      (should (equal (claude-remote-transcript-file "manager") manager))
      (should-not (claude-remote-transcript-file "coach"))
      (should (equal (neomoon-remote-transcript-role manager) "manager"))
      (should (equal (neomoon-remote-transcript-role mechanic) "mechanic"))
      (should-not (neomoon-remote-transcript-role "/elsewhere/s3.jsonl"))))))

(ert-deftest claude-remote-home-role-transcript-speaks-as-its-role ()
  "A streamed session is labelled with its role's name and keeps its role, so
each role has its own buffer; the manager's is the agent's name."
  (let ((claude-remote-home-role "manager"))
   (claude-remote-home-role-test--streamed
    (let ((claude-role-names '(("mechanic" . "Placeholder")))
          (claude-agent-name "Agent"))
      (should (equal (claude-transcript-resolve-speaker (claude-remote-transcript-file "mechanic"))
                     '(:name "Placeholder" :role "mechanic")))
      (should (equal (claude-transcript-resolve-speaker (claude-remote-transcript-file "manager"))
                     '(:name "Agent" :role "manager")))))))

(ert-deftest claude-remote-home-role-pick-shows-its-transcript ()
  "Picking a role while Talk shows opens that role's transcript; a role with
none streamed yet leaves the view as it is."
  (claude-remote-home-role-test--phone
   (claude-remote-home-role-test--streamed
    (let ((claude-phone-view 'talk) opened)
      (cl-letf (((symbol-function 'claude-transcript-open) (lambda (file) (push file opened))))
        (claude-remote-home--choose-role "mechanic")
        (should (equal opened (list (claude-remote-transcript-file "mechanic"))))
        (claude-remote-home--choose-role "coach")
        (should (equal claude-remote-home-role "coach"))
        (should (= (length opened) 1))
        (setq claude-phone-view 'work)
        (claude-remote-home--choose-role "manager")
        (should (= (length opened) 1)))))))

(ert-deftest claude-remote-home-role-compose-from-a-transcript-writes-to-it ()
  "Compose opened over a role's transcript makes that role the recipient."
  (claude-remote-home-role-test--phone
   (claude-remote-home-role-test--streamed
    (cl-letf (((symbol-function 'claude-transcript-buffer-p) (lambda (&rest _) t))
              ((symbol-function 'claude-transcript-file)
               (lambda (&rest _) (claude-remote-transcript-file "mechanic"))))
      (claude-remote-home--role-from-transcript)
      (should (equal claude-remote-home-role "mechanic"))))))

(ert-deftest claude-remote-home-role-live-block-is-the-managers ()
  "The gateway's live block is the manager's reply: on the phone it is drawn in
the manager's transcript only."
  (require 'claude-transcript-stream)
  (let ((claude-transcript-phone t))
    (cl-letf (((symbol-function 'claude-transcript-buffer-p) (lambda (&rest _) t)))
      (with-temp-buffer
        (should (claude-transcript-stream--buffer-p))
        (setq-local claude-transcript--role "manager")
        (should (claude-transcript-stream--buffer-p))
        (setq-local claude-transcript--role "mechanic")
        (should-not (claude-transcript-stream--buffer-p))))))

(provide 'claude-remote-home-role-test)
;;; claude-remote-home-role-test.el ends here
