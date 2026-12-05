;;; neomoon-haiku.el --- One fast Claude Haiku call through the haiku service -*- lexical-binding: t -*-

;; `neomoon-haiku-request' sends one short request to the `haiku' service of the manager's
;; container (container/services/haiku/serve.py), which makes the call through Claude Code
;; with that container's sign-in; no credential is ever here.  Neomoon's daemon talks HTTP to the service's Unix socket in the
;; shared ~/claude; a remote device posts the gateway's `haiku' action, which forwards to the
;; same socket.  It is for quick suggestions (actions at point, a last resort completion), so
;; it is quiet: where it cannot run (no socket, no gateway) it calls nothing and returns nil.

;;; Code:

(require 'homun-obsolete)

(require 'neomoon-paths)

(require 'subr-x)
(require 'neomoon-data)
(require 'neomoon-ask)

(defvar neomoon-haiku-socket (neomoon-service-file "haiku/sock")
  "The socket of the manager's haiku service.")

(defvar neomoon-haiku-timeout 25 "Seconds after which a call is given up.")

(defvar neomoon-haiku-last-latency nil
  "Seconds the last call took, end to end, or nil.")

(defvar claude-bus-transport)
(defvar claude-remote-device)
(declare-function claude-remote--request "claude-remote")

(defun neomoon-haiku--remote-p () (bound-and-true-p claude-bus-transport))

(defun neomoon-haiku-available-p ()
  "Non-nil when a call can be made here: the service's socket, a device's gateway."
  (if (neomoon-haiku--remote-p)
      (fboundp 'claude-remote--request)
    (file-exists-p neomoon-haiku-socket)))

(defalias 'neomoon-haiku--answer #'neomoon-ask--answer
  "The (TEXT . ERROR) of the service's HTTP answer, which core's ask parses too.")

(defun neomoon-haiku--local (request finish)
  "Post REQUEST (an alist) to the service's socket; FINISH gets TEXT and ERROR.
Return the connection, or nil when the service is not there."
  (let* ((body (json-serialize request))
         (out "") (timer nil)
         (proc (condition-case nil
                   (make-network-process
                    :name "neomoon-haiku" :family 'local :service neomoon-haiku-socket
                    :coding 'binary :noquery t
                    :filter (lambda (_ s) (setq out (concat out s)))
                    :sentinel
                    (lambda (p event)
                      (unless (process-live-p p)
                        (when (timerp timer) (cancel-timer timer))
                        (unless (string-prefix-p "deleted" event) ; cancelled
                          (let ((answer (neomoon-haiku--answer out)))
                            (funcall finish (car answer) (cdr answer)))))))
                 (file-error nil))))
    (when proc
      (setq timer (run-at-time neomoon-haiku-timeout nil
                               (lambda ()
                                 (when (process-live-p proc)
                                   (delete-process proc)
                                   (funcall finish nil "the haiku service timed out")))))
      (process-send-string
       proc (concat (format "POST / HTTP/1.0\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n"
                            (string-bytes body))
                    body))
      proc)))

(defun neomoon-haiku--remote (request finish)
  "Post REQUEST (an alist) as the gateway's `haiku' action.
FINISH gets TEXT and ERROR.
Return a process that stands for the call: deleting it drops the answer."
  (let ((handle (make-pipe-process :name "neomoon-haiku-remote" :noquery t :buffer nil
                                   :sentinel #'ignore)))
    (claude-remote--request
     "POST" "act"
     (list :id (format "%s-haiku-%s" claude-remote-device (neomoon-data-id))
           :ts (floor (float-time)) :kind "haiku"
           :args (list :kind (alist-get 'kind request)
                       :system (alist-get 'system request)
                       :prompt (alist-get 'prompt request)
                       :max_tokens (number-to-string (alist-get 'max_tokens request))))
     (lambda (answer)
       (when (process-live-p handle)
         (delete-process handle)
         (let* ((res (cdr answer))
                (text (and (plist-get res :ok)
                           (alist-get 'text (ignore-errors (neomoon-data-json (plist-get res :reply)))))))
           (funcall finish text
                    (unless text
                      (format "%s" (or (plist-get res :error)
                                       (if (car answer) (format "gateway %s" (car answer))
                                         "the gateway cannot be reached")))))))))
    handle))

(defun neomoon-haiku-request (system user max-tokens callback &optional kind)
  "Ask the model USER under SYSTEM, at most MAX-TOKENS (400 at most), as KIND.
KIND is what the call is for: \"actions\", \"complete\" or \"explain\" (the default).
CALLBACK gets the reply's TEXT and an ERROR string, one of them nil.
Return the call's process, or nil (and call nothing) when no call can be made.
Deleting the process cancels the call: CALLBACK is then not called."
  (when (neomoon-haiku-available-p)
    (let* ((t0 (float-time))
           (request `((kind . ,(or kind "explain")) (system . ,system) (prompt . ,user)
                      (max_tokens . ,max-tokens)))
           (finish (lambda (text error)
                     (setq neomoon-haiku-last-latency (- (float-time) t0))
                     (funcall callback text error))))
      (if (neomoon-haiku--remote-p)
          (neomoon-haiku--remote request finish)
        (neomoon-haiku--local request finish)))))

(defun neomoon-haiku-json (string)
  "The first JSON value in STRING (prose or fences around it allowed), or nil."
  (when-let* ((start (string-match "[[{]" string)))
    (ignore-errors
      (with-temp-buffer
        (insert (substring string start))
        (goto-char (point-min))
        (json-parse-buffer :object-type 'alist :array-type 'list)))))

(provide 'neomoon-haiku)
;;; neomoon-haiku.el ends here
