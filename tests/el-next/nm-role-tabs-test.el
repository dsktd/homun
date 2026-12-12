;;; nm-role-tabs-test.el --- the role tabs: marks, attention, current, gt/gT -*- lexical-binding: t -*-

(require 'ert)
(require 'nm-state)
(require 'nm-role-tabs)

(defmacro nm-role-tabs-test--with (&rest body)
  "Run BODY on a fresh replica: manager waiting (asked), mechanic running with
one unread reply, scout idle; the manager in focus."
  `(let ((nm-state--docs (make-hash-table :test #'equal)) (nm-state--dirty nil)
         (nm-state--subs nil) (nm-board-roles '("manager" "mechanic")) (nm-role-tabs--sig nil))
     (nm-state-load "session/manager" '((session (state . "idle")) (permissions . (((state . "asked"))))))
     (nm-state-load "session/mechanic" '((session (state . "running"))
                                         (blocks . (((type . "text") (id . "r1") (text . "r1"))))))
     (nm-state-load "session/scout" '((session (state . "idle"))))
     (nm-state-load "ui/read" '(("mechanic" . "gone")))
     (nm-state-load "ui/focus" '((role . "manager")))
     (cl-letf (((symbol-function 'nm-ui-set) (lambda (n v) (nm-state-load (concat "ui/" n) v))))
       ,@body)))

(defun nm-role-tabs-test--tab (role)
  (nth 2 (nm-role-tabs--item role (nm-get "ui/focus" 'role))))

(ert-deftest nm-role-tabs-one-tab-per-session-with-marks ()
  (nm-role-tabs-test--with
   (should (equal (mapcar #'car (nm-role-tabs-format)) '(nm-role-manager nm-role-mechanic nm-role-scout)))
   (should (equal (substring-no-properties (nm-role-tabs-test--tab "manager")) " Manager ! "))
   (should (equal (substring-no-properties (nm-role-tabs-test--tab "mechanic")) " Mechanic … 1 "))
   (should (equal (substring-no-properties (nm-role-tabs-test--tab "scout")) " Scout "))))

(ert-deftest nm-role-tabs-attention-and-current-faces ()
  (nm-role-tabs-test--with
   (let ((face (lambda (r) (get-text-property 1 'face (nm-role-tabs-test--tab r)))))
     (should (memq 'nm-role-tab-attention (funcall face "manager")))
     (should (memq 'tab-bar-tab (funcall face "manager")))
     (should (memq 'nm-role-tab-attention (funcall face "mechanic")))
     (should (memq 'tab-bar-tab-inactive (funcall face "mechanic")))
     (should-not (memq 'nm-role-tab-attention (funcall face "scout"))))))

(ert-deftest nm-role-tabs-a-frame-with-the-role-wears-its-mark ()
  (nm-role-tabs-test--with
   (cl-letf (((symbol-function 'nm-role-frame) (lambda (r) (equal r "scout"))))
     (should (string-match-p "⧉" (nm-role-tabs-test--tab "scout")))
     (should-not (string-match-p "⧉" (nm-role-tabs-test--tab "mechanic"))))))

(ert-deftest nm-role-tabs-gt-and-gT-step-the-roles-and-wrap ()
  (nm-role-tabs-test--with
   (let ((nm-keys-step-function #'nm-role-step))
     (nm-keys-tab-next) (should (equal (nm-get "ui/focus" 'role) "mechanic"))
     (nm-keys-tab-next) (nm-keys-tab-next) (should (equal (nm-get "ui/focus" 'role) "manager"))
     (nm-keys-tab-prev) (should (equal (nm-get "ui/focus" 'role) "scout")))))

(ert-deftest nm-role-tabs-a-change-redraws-once ()
  (nm-role-tabs-test--with
   (let ((n 0))
     (cl-letf (((symbol-function 'force-mode-line-update) (lambda (&rest _) (cl-incf n))))
       (nm-role-tabs--changed) (nm-role-tabs--changed)
       (should (= n 1))
       (nm-state-load "ui/focus" '((role . "scout")))
       (nm-role-tabs--changed)
       (should (= n 2))))))

(provide 'nm-role-tabs-test)
;;; nm-role-tabs-test.el ends here
