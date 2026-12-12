;;; nm-keys-test.el --- every suffix of the SPC menus is a command -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)
(require 'nm-keys)

(defun nm-keys-test--commands (prefix)
  "The suffix commands in the layout of transient PREFIX, as symbols."
  (let (out)
    (cl-labels ((walk (x)
                  (cond ((and (consp x) (proper-list-p x)
                              (plist-get (cdr x) :command))
                         (push (plist-get (cdr x) :command) out))
                        ((and (consp x) (proper-list-p x)) (mapc #'walk x))
                        ((vectorp x) (mapc #'walk x)))))
      (walk (get prefix 'transient--layout)))
    out))

(ert-deftest nm-keys-menu-suffixes-are-commands ()
  "No suffix of an nm-keys menu names a missing command."
  (dolist (menu '(nm-keys-buffer-menu nm-keys-window-menu nm-keys-toggle-menu
                  nm-keys-file-menu nm-keys-leader-menu))
    (let ((cmds (nm-keys-test--commands menu)))
      (should cmds)
      (dolist (c cmds)
        (should (commandp c))))))

(ert-deftest nm-keys-init-enables-winner ()
  (nm-keys-init)
  (should (fboundp 'winner-undo))
  (should winner-mode))
