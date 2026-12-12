;;; nm-local-model.el --- The local model: a board row and a setting -*- lexical-binding: t -*-

;; The `local-model' service writes local-model/status.json on every change
;; and at least every 20 s: up or down, busy or idle, the model, the last
;; tok/s and who is asking through `neomoon-ask-local'.  The source
;; "local-model" holds it and the board gets one row from it through
;; `nm-board-rows-functions'; no file, or one older than `nm-local-model-stale'
;; seconds, means no row.  The setting `nm-local-model' is the user's switch:
;; off writes local-model/off, which `neomoon-ask-local' reads (P2, P4).

;;; Code:

(require 'subr-x)
(require 'nm-paths)
(require 'nm-state)
(require 'nm-source)
(require 'nm-board)
(require 'nm-apps)

(defcustom nm-local-model t
  "Non-nil: roles and jobs may use the local model.
Nil writes local-model/off under the services."
  :type 'boolean :group 'nm)

(defvar nm-local-model-stale 60 "Seconds after which a status no longer counts.")

(defun nm-local-model--apply (_symbol value operation _where)
  "Write or delete the off file as VALUE says (a variable watcher)."
  (unless (memq operation '(makunbound let unlet))
    (let ((off (nm-service-file "local-model/off")))
      (if value
          (when (file-exists-p off) (delete-file off))
        (make-directory (file-name-directory off) t)
        (write-region "" nil off nil 'silent)))))

(add-variable-watcher 'nm-local-model #'nm-local-model--apply)

(defun nm-local-model-rows ()
  "One row while the service reports the model, else nil."
  (when-let* ((s (nm-get "local-model"))
              ((< (- (float-time) (or (alist-get 'at s) 0)) nm-local-model-stale)))
    (let* ((up (eq (alist-get 'up s) t)) (caller (alist-get 'caller s)) (tps (alist-get 'tps s))
           (busy (or caller (eq (alist-get 'busy s) t))))
      (list (list :key "local-model" :depth 0 :kind 'local :label "local model" :type "" :model ""
                  :state (cond ((not up) "failed") (busy "running") (t "done"))
                  :latest (if (not up) "server down"
                            (string-join (delq nil (list (cond (caller (format "busy: %s" caller)) (busy "busy") (t "idle"))
                                                         (alist-get 'model s)
                                                         (and (numberp tps) (format "%.1f tok/s" tps))))
                                         " · ")))))))

(nm-app nm-local-model
  :sources (("local-model" (lambda () (nm-service-file "local-model/status.json")) nm-source--json))
  :points ((nm-board-rows-functions . nm-local-model-rows)))

(provide 'nm-local-model)
;;; nm-local-model.el ends here
