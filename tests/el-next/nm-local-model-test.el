;;; nm-local-model-test.el --- the local model's board row and its off switch -*- lexical-binding: t -*-

(require 'ert)
(require 'nm-local-model)

(defun nm-local-model-test--row (status)
  (let ((nm-state--docs (make-hash-table :test #'equal)) (nm-state--dirty nil) (nm-state--subs nil))
    (nm-state-load "local-model" status)
    (car (nm-local-model-rows))))

(ert-deftest nm-local-model-row-states ()
  (let ((now (float-time)))
    (should-not (nm-local-model-test--row nil))
    (should-not (nm-local-model-test--row `((at . ,(- now 100)) (up . t))))
    (let ((row (nm-local-model-test--row `((at . ,now) (up . t) (busy . :false) (model . "q.gguf") (tps . 42.5) (caller . "mechanic")))))
      (should (equal (plist-get row :state) "running"))
      (should (equal (plist-get row :latest) "busy: mechanic · q.gguf · 42.5 tok/s")))
    (should (equal (plist-get (nm-local-model-test--row `((at . ,now) (up . t) (busy . :false))) :latest) "idle"))
    (let ((row (nm-local-model-test--row `((at . ,now) (up . :false)))))
      (should (equal (plist-get row :state) "failed"))
      (should (equal (plist-get row :latest) "server down")))))

(ert-deftest nm-local-model-setting-writes-the-off-file ()
  (let* ((nm-root (make-temp-file "lm" t)) (off (nm-service-file "local-model/off")))
    (unwind-protect
        (progn (set-default 'nm-local-model nil)
               (should (file-exists-p off))
               (set-default 'nm-local-model t)
               (should-not (file-exists-p off)))
      (set-default 'nm-local-model t)
      (delete-directory nm-root t))))
