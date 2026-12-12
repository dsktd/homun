;;; claude-board-local-model-test.el --- ERT: the local model's board row -*- lexical-binding: t -*-
;; bin/neom-ert tests/el/claude-board-local-model-test.el

(require 'ert)
(require 'claude-board-local-model)

(defun claude-board-local-model-test--rows (status)
  (cl-letf (((symbol-function 'claude-board-local-model--status) (lambda () status)))
    (claude-board-local-model-rows)))

(ert-deftest claude-board-local-model-row-states ()
  (should-not (claude-board-local-model-test--rows nil))
  (let* ((row (car (claude-board-local-model-test--rows
                    '((up . t) (busy . :false) (model . "qwen.gguf") (tps . 42.5) (caller . "mechanic")))))
         (line (neomoon-cmd-tasks-line (plist-get row :cmd))))
    (should (eq 'cmd (plist-get row :kind)))
    (should (equal "running" (plist-get (plist-get row :cmd) :state)))
    (should (string-match-p "local model · busy: mechanic · qwen.gguf · 42.5 tok/s" line)))
  (should (equal "queued" (plist-get (plist-get (car (claude-board-local-model-test--rows '((up . t) (busy . :false))))
                                                :cmd) :state)))
  (should (string-match-p "failed.*server down"
                          (neomoon-cmd-tasks-line (plist-get (car (claude-board-local-model-test--rows '((up . :false))))
                                                             :cmd)))))

(ert-deftest claude-board-local-model-stale-status-is-no-row ()
  (let* ((file (make-temp-file "lm" nil ".json"))
         (claude-board-local-model-stale 30))
    (cl-letf (((symbol-function 'neomoon-service-file) (lambda (_) file)))
      (with-temp-file file (insert (format "{\"at\":%f,\"up\":true}" (- (float-time) 100))))
      (should-not (claude-board-local-model--status))
      ;; another size: the store skips a reread when size and mtime match
      (with-temp-file file (insert (format "{\"at\":%f,\"up\":true,\"tps\":1}" (float-time))))
      (should (claude-board-local-model--status)))))
