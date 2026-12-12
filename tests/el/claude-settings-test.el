;;; claude-settings-test.el --- ERT for saving in claude-settings.el -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -l tests/el/claude-settings-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'claude-settings)
(require 'neomoon-test-helper)

(defvar claude-settings-test-a 1)
(defvar claude-settings-test-b 2)

(defmacro claude-settings-test--with-file (&rest body)
  (declare (indent 0))
  `(neomoon-test-with-temp-dir (dir "claude-settings")
     (let* ((claude-settings-file (expand-file-name "settings.eld" dir))
          (claude-settings--pending nil)
          (claude-settings--defaults nil))
     (cl-letf (((symbol-function 'claude-settings--redraw) #'ignore))
       (setq-default claude-settings-test-a 1 claude-settings-test-b 2)
       ,@body))))

(ert-deftest claude-settings-flush-saves-every-pending-change ()
  (claude-settings-test--with-file
    (claude-settings-set 'claude-settings-test-a 10)
    (claude-settings-set 'claude-settings-test-b 20)
    (claude-settings--flush)
    (should (equal '((claude-settings-test-a . 10) (claude-settings-test-b . 20))
                   (claude-settings--saved)))
    (should-not claude-settings--pending)))

(ert-deftest claude-settings-flush-drops-a-reset ()
  (claude-settings-test--with-file
    (claude-settings-set 'claude-settings-test-a 10)
    (claude-settings-set 'claude-settings-test-b 20)
    (claude-settings--flush)
    (claude-settings-set 'claude-settings-test-a 1)
    (claude-settings--flush)
    (should (equal '((claude-settings-test-b . 20)) (claude-settings--saved)))))

(ert-deftest claude-settings-saved-reports-a-corrupt-file ()
  (claude-settings-test--with-file
    (with-temp-file claude-settings-file (insert "((a . 1"))
    (should-not (claude-settings--saved))))

(ert-deftest claude-settings-scene-has-a-control-and-reset-per-row ()
  (claude-settings-test--with-file
    (let* ((claude-settings-groups
            '(("Test" (claude-settings-test-a integer "A number." :min 0 :max 9 :step 1)
                      (claude-settings-test-b boolean "A flag."))))
           (root (claude-settings-scene)))
      (neomoon-stage-validate root)
      (should (equal (alist-get 'kind (car (neomoon-stage--find root "set-claude-settings-test-a"))) "slider"))
      (should (equal (alist-get 'kind (car (neomoon-stage--find root "set-claude-settings-test-b"))) "toggle"))
      ;; a control reports its value to the setting; a reset brings the default back
      (funcall (gethash "set-claude-settings-test-a" neomoon-stage-actions) 3.0)
      (should (eql (default-value 'claude-settings-test-a) 3))
      (funcall (gethash "reset-claude-settings-test-a" neomoon-stage-actions))
      (should (eql (default-value 'claude-settings-test-a) 1)))))

(ert-deftest claude-settings-retired-keys-are-ignored-and-dropped ()
  (claude-settings-test--with-file
    (let ((claude-settings-retired '(claude-settings-test-b)))
      (claude-settings--write '((claude-settings-test-b . 9)))
      (claude-settings-load)
      (should (eql (default-value 'claude-settings-test-b) 2))
      (claude-settings-set 'claude-settings-test-a 5)
      (claude-settings--flush)
      (should (equal '((claude-settings-test-a . 5)) (claude-settings--saved))))))

(ert-deftest claude-settings-livefix-is-on-the-page-off-with-its-cost-and-spend ()
  (claude-settings-test--with-file
    (require 'claude-livefix)
    (should (eq 'off (default-value 'claude-livefix)))
    (let* ((root (claude-settings-scene))
           (text (prin1-to-string root)))
      (should (neomoon-stage--find root "set-claude-livefix"))
      (should (neomoon-stage--find root "set-claude-livefix-daily-cap"))
      (should (string-match-p "plan's usage.*today" text)))))

(ert-deftest claude-settings-layout-width-rows ()
  (let ((vars (mapcar #'car (apply #'append (mapcar #'cdr claude-settings-groups)))))
    (should (memq 'neomoon-layout-board-width vars))
    (should (memq 'neomoon-layout-right-width vars))))

(ert-deftest claude-settings-advanced-starts-folded ()
  (claude-settings-test--with-file
    (let ((claude-settings-groups '(("Advanced" (claude-settings-test-a boolean "A flag."))))
          (claude-settings--open nil))
      (should-not (neomoon-stage--find (claude-settings-scene) "set-claude-settings-test-a"))
      (setq claude-settings--open t)
      (should (neomoon-stage--find (claude-settings-scene) "set-claude-settings-test-a")))))

(ert-deftest claude-settings-local-model-writes-the-off-file ()
  (let* ((root (make-temp-file "lm" t))
         (neomoon-root root)
         (off (neomoon-service-file "local-model/off"))
         (neomoon-local-model t))
    (unwind-protect
        (progn
          (set-default 'neomoon-local-model nil)
          (should (file-exists-p off))
          (set-default 'neomoon-local-model t)
          (should-not (file-exists-p off)))
      (set-default 'neomoon-local-model t)
      (delete-directory root t))))
