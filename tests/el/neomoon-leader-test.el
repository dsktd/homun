;;; neomoon-leader-test.el --- ERT for neomoon-leader -*- lexical-binding: t -*-
;; Needs evil (tests/el/run.sh provides it):
;; emacs --batch -L container/emacs -L <evil> -l tests/el/neomoon-leader-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'evil)
(require 'neomoon-leader)
(defvar neomoon-layout-lock)

(defmacro neomoon-leader-test--in (setup &rest body)
  "Run BODY in a temp buffer after SETUP, under evil with the leader installed.
Evil and the leader go back to how they were, so no later test runs under them."
  (declare (indent 1))
  `(let ((evil-was evil-mode) (leader-was neomoon-leader-mode))
     (unwind-protect
         (progn
           (evil-mode 1)
           (neomoon-leader-install)
           (with-temp-buffer
             (set-window-buffer (selected-window) (current-buffer))
             ,setup
             (evil-normal-state)
             ,@body))
       (unless leader-was (neomoon-leader-mode -1))
       (unless evil-was (evil-mode -1)))))

(defun neomoon-leader-test--run (keys)
  "Run what KEYS are bound to here; return what it reached, as (WHAT . ARGS)."
  (let (reached)
    (cl-letf (((symbol-function 'neomoon-switch-role) (lambda () (push '(role-next) reached)))
              ((symbol-function 'neomoon-switch-role-previous) (lambda () (push '(role-previous) reached)))
              ((symbol-function 'neomoon-stage-tab-next) (lambda (&optional prev) (push (list 'tab prev) reached))))
      (call-interactively (key-binding (kbd keys))))
    (car reached)))

(defun neomoon-leader-test--spc (state)
  "What SPC runs in STATE here."
  (evil-change-state state)
  (key-binding (kbd "SPC")))

(ert-deftest neomoon-leader-spc-in-compose ()
  (require 'claude-compose)
  (neomoon-leader-test--in (progn (text-mode) (claude-compose-mode 1))
    (should (eq 'neomoon-leader (neomoon-leader-test--spc 'normal)))
    (should (eq 'neomoon-leader (neomoon-leader-test--spc 'visual)))
    (should (eq 'self-insert-command (neomoon-leader-test--spc 'insert)))
    ;; gt / gT: the next and previous role here, the stage's tabs in the stage's window
    (dolist (state '(normal motion))
      (evil-change-state state)
      (should (equal '(role-next) (neomoon-leader-test--run "gt")))
      (should (equal '(role-previous) (neomoon-leader-test--run "gT")))
      (set-window-parameter nil 'neomoon-region 'stage)
      (unwind-protect
          (progn (should (equal '(tab nil) (neomoon-leader-test--run "gt")))
                 (should (equal '(tab t) (neomoon-leader-test--run "gT"))))
        (set-window-parameter nil 'neomoon-region nil)))
    ;; the mouse's back and forward buttons do the same, in the window under the pointer
    (should (equal '(role-previous) (neomoon-leader-test--run "<mouse-8>")))
    (set-window-parameter nil 'neomoon-region 'stage)
    (unwind-protect
        (let ((last-input-event (list 'mouse-9 (posn-at-point))))
          (should (equal '(tab nil) (neomoon-leader-test--run "<mouse-9>"))))
      (set-window-parameter nil 'neomoon-region nil))))

(ert-deftest neomoon-leader-gt-leaves-a-selection-alone ()
  "In visual state gt / gT are evil's own, in a cockpit buffer too: selecting
text never switches the role or the stage tab."
  (require 'claude-compose)
  (neomoon-leader-test--in (progn (text-mode) (claude-compose-mode 1))
    (evil-change-state 'visual)
    (dolist (keys '("gt" "gT"))
      (should (key-binding (kbd keys)))
      (should-not (memq (key-binding (kbd keys)) '(neomoon-leader-next neomoon-leader-previous))))
    (evil-change-state 'normal)
    (should (eq (key-binding (kbd "gt")) 'neomoon-leader-next))))

(ert-deftest neomoon-leader-spc-in-board ()
  (require 'claude-board)
  (neomoon-leader-test--in (let ((inhibit-read-only t)) (delay-mode-hooks (claude-board-mode)))
    (should (eq 'neomoon-leader (neomoon-leader-test--spc 'normal)))
    (should (eq 'neomoon-leader (neomoon-leader-test--spc 'motion)))
    (should (eq 'neomoon-leader-local/claude-board-mode (neomoon-leader-local-menu)))))

(ert-deftest neomoon-leader-spc-in-transcript ()
  (require 'claude-transcript)
  (require 'claude-transcript-focus)
  (require 'neomoon-iface)
  (neomoon-leader-test--in (delay-mode-hooks (claude-transcript-mode))
    (should (eq 'neomoon-leader (neomoon-leader-test--spc 'normal)))
    (should (eq 'neomoon-leader (neomoon-leader-test--spc 'neomoon-interface))))
  (neomoon-leader-test--in (delay-mode-hooks (claude-transcript-focus-mode))
    (should (eq 'neomoon-leader (neomoon-leader-test--spc 'motion)))))

(ert-deftest neomoon-leader-spc-in-org ()
  (neomoon-leader-test--in (org-mode)
    (should (eq 'neomoon-leader (neomoon-leader-test--spc 'normal)))
    (should (memq (neomoon-leader-test--spc 'insert) '(self-insert-command org-self-insert-command)))
    ;; outside the cockpit the leader's gt / gT fall through: no role switch from an Org file
    (evil-change-state 'normal)
    (dolist (keys '("gt" "gT"))
      (should (key-binding (kbd keys)))
      (should-not (memq (key-binding (kbd keys))
                        '(neomoon-leader-next neomoon-leader-previous
                          neomoon-switch-role neomoon-switch-role-previous))))))

(ert-deftest neomoon-leader-local-define-builds-a-transient ()
  (neomoon-leader-local-define 'neomoon-leader-test-mode '(("f" . neomoon-leader-scratch)))
  (should (get 'neomoon-leader-local/neomoon-leader-test-mode 'transient--prefix))
  (should (equal "scratch" (neomoon-leader--describe 'neomoon-leader-scratch))))

(ert-deftest neomoon-leader-maximize-refuses-on-a-locked-layout ()
  (let ((neomoon-layout-lock t) deleted)
    (cl-letf (((symbol-function 'delete-other-windows) (lambda () (setq deleted t))))
      (set-window-parameter (selected-window) 'neomoon-region 'transcript)
      (unwind-protect (neomoon-leader-maximize)
        (set-window-parameter (selected-window) 'neomoon-region nil))
      (should-not deleted))))

(ert-deftest neomoon-leader-help-keys-reach-helpful ()
  "Each SPC h helpful key is bound to its helpful command."
  (dolist (w '(("f" . helpful-callable) ("v" . helpful-variable) ("k" . helpful-key)
               ("x" . helpful-command) ("o" . helpful-symbol) ("F" . helpful-function)
               ("m" . helpful-macro) ("." . helpful-at-point)))
    (should (eq (cdr w) (plist-get (cdr (transient-get-suffix 'neomoon-leader-help (car w))) :command)))))

(ert-deftest neomoon-leader-describe-new-key-is-free ()
  "Doom's SPC b N (new empty buffer) is left alone."
  (should-error (transient-get-suffix 'neomoon-leader-buffer-menu "N")))

(ert-deftest neomoon-leader-own-suffixes-are-defined ()
  "Every neomoon-leader-* command a leader menu names is defined (a deleted wrapper fails here)."
  (let (missing)
    (mapatoms
     (lambda (prefix)
       (when (and (string-prefix-p "neomoon-leader" (symbol-name prefix)) (get prefix 'transient--layout))
         (let ((walk nil))
           (setq walk (lambda (x)
                        (cond ((and (consp x) (plist-get (cdr-safe x) :command))
                               (let ((c (plist-get (cdr x) :command)))
                                 (when (and (symbolp c) (string-prefix-p "neomoon-leader" (symbol-name c))
                                            (not (fboundp c)))
                                   (push c missing))))
                              ((or (consp x) (vectorp x)) (mapc walk (append x nil))))))
           (funcall walk (get prefix 'transient--layout))))))
    (should-not missing)))

;;; neomoon-leader-test.el ends here
