;;; neomoon-bus-backend.el --- Neomoon as a backend, over the bus and homund -*- lexical-binding: t -*-

;; The protocol of `neomoon-backend' answered by today's calls: the bus (`claude-bus'), the
;; board and its role directories (`claude-board'), the approval spool (`claude-approve')
;; and the host's capability table (`neomoon-host').  Behaviour is what those calls did
;; before the seam existed.

;;; Code:

(require 'cl-lib)
(require 'neomoon-backend)
(require 'neomoon-host)

(declare-function claude-bus-send "claude-bus")
(declare-function claude-bus-tail "claude-bus")
(declare-function claude-bus-path "claude-bus")
(declare-function claude-board--tasks "claude-board")
(declare-function claude-board--mains "claude-board")
(declare-function claude-approve-answer "claude-approve")
(defvar claude-bus-reader)

(cl-defstruct (neomoon-bus-backend (:include neomoon-backend)))

(cl-defmethod neomoon-backend-sessions ((_b neomoon-bus-backend))
  (require 'claude-board)
  (claude-board--mains))

(cl-defmethod neomoon-backend-board ((_b neomoon-bus-backend))
  (require 'claude-board)
  (claude-board--tasks))

(cl-defmethod neomoon-backend-transcript-source ((b neomoon-bus-backend) session)
  (plist-get (seq-find (lambda (s) (eq (plist-get s :role) session)) (neomoon-backend-sessions b))
             :transcript))

(cl-defmethod neomoon-backend-send ((_b neomoon-bus-backend) to alarm msg)
  (require 'claude-bus)
  (claude-bus-send to alarm msg))

(cl-defmethod neomoon-backend-approve ((_b neomoon-bus-backend) id verdict)
  (require 'claude-approve)
  (claude-approve-answer id verdict))

(cl-defmethod neomoon-backend-agent-op ((b neomoon-bus-backend) op agent &optional text)
  "OP `stop' asks the manager on the bus: AGENT is the task id, TEXT its text."
  (pcase op
    ('stop (neomoon-backend-send b 'manager "tasks-stop"
                                 (format "tasks-stop: %s %s" agent (or text ""))))
    (_ (user-error "Neomoon backend: no agent op %S" op))))

(cl-defmethod neomoon-backend-capable-p ((_b neomoon-bus-backend) capability)
  (neomoon-host--capable-p capability))

(cl-defmethod neomoon-backend-subscribe ((_b neomoon-bus-backend) topic handler)
  "TOPIC is a role: its bus inbox is followed under this Emacs's reader name."
  (require 'claude-bus)
  (claude-bus-tail (claude-bus-path (format "%s" topic) "inbox.jsonl") handler
                   :cursor claude-bus-reader))

(provide 'neomoon-bus-backend)
;;; neomoon-bus-backend.el ends here
