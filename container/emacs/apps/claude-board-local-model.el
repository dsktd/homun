;;; claude-board-local-model.el --- The local model (llama-server on the host) as a board row -*- lexical-binding: t -*-

;; SPDX-License-Identifier: Unlicense

;;; Commentary:

;; The `local-model' service (container/services/local-model) writes local-model/status.json
;; on every change, at least every 20 s, while `programs.neomoon.localModel' is declared and switched on: up or down,
;; busy or idle, the loaded model, the last tok/s and who is asking through `neomoon-ask-local'.
;; This app reads it through `neomoon-store' and hands the board one row in the form of a
;; `neom cmd' row (:kind cmd with a :cmd glance), so it is drawn like every other row.  No file,
;; or one older than `claude-board-local-model-stale' seconds, means no row.

;;; Code:

(require 'subr-x)
(require 'neomoon-paths)
(require 'neomoon-store)
(require 'neomoon-cmd-tasks)

(declare-function claude-board--refresh "claude-board")

(defvar claude-board-local-model-stale 60
  "Seconds after which a status file no longer counts.
The service rewrites it at least every 20 seconds.")

(defun claude-board-local-model--status ()
  "The status file as an alist, or nil when it is missing or stale."
  (let ((store (neomoon-store-open 'json (neomoon-service-file "local-model/status.json"))))
    (neomoon-store-poll store)
    (when-let* ((s (neomoon-store-value store))
                ((< (- (float-time) (or (alist-get 'at s) 0)) claude-board-local-model-stale)))
      s)))

(defun claude-board-local-model-rows ()
  "One cmd row for the local model while the service reports it."
  (when-let* ((s (claude-board-local-model--status)))
    (let* ((up (eq (alist-get 'up s) t)) (caller (alist-get 'caller s))
           (busy (or caller (eq (alist-get 'busy s) t)))
           (tps (alist-get 'tps s)))
      (list (list :kind 'cmd :id "local-model" :role 'manager :container "claude-manager"
                  :running t :desc "local model"
                  :cmd (neomoon-cmd-tasks-glance
                        (list :id "local-model" :title "local model"
                              :state (cond ((not up) "failed") (busy "running") (t "queued"))
                              :result (and (not up) "server down")
                              :note (if up
                                        (string-join (delq nil (list (alist-get 'model s)
                                                                     (and (numberp tps) (format "%.1f tok/s" tps))))
                                                     " · ")
                                      "server down")
                              :progress (list :current (cond ((not up) nil) (caller (format "busy: %s" caller))
                                                             (busy "busy") (t "idle"))))))))))

(defun claude-board-local-model-watch ()
  "Redraw the boards when the status file changes."
  (let ((store (neomoon-store-open 'json (neomoon-service-file "local-model/status.json"))))
    (neomoon-store-subscribe store
                             (lambda (_) (dolist (b (buffer-list))
                                           (when (eq (buffer-local-value 'major-mode b) 'claude-board-mode)
                                             (claude-board--refresh b)))))
    (neomoon-store-watch store)))

(provide 'claude-board-local-model)
;;; claude-board-local-model.el ends here
