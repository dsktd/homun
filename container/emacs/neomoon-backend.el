;;; neomoon-backend.el --- The protocol between Neomoon and what runs the sessions -*- lexical-binding: t -*-

;; Neomoon's views ask a backend for sessions, a board, a transcript's file and the
;; few verbs that act (send, approve, agent-op, subscribe), and for its capabilities.  Neomoon
;; is one backend (`neomoon-bus-backend'); a test's fixture is another.  A view calls the
;; short functions below (`neomoon-board', `neomoon-send', ...), which dispatch on
;; `neomoon-current-backend'; a backend implements the `neomoon-backend-*' generics.
;;
;; Shapes: a session is a plist (:role SYMBOL :desc :transcript FILE :running :model
;; :started), a task of the board a plist as `claude-board--tasks' returns.

;;; Code:

(require 'cl-lib)

(cl-defstruct neomoon-backend
  "Base of every backend object.")

(defvar neomoon-backend nil
  "The backend object in use, or nil for the default (Neomoon's).")

(declare-function make-neomoon-bus-backend "neomoon-bus-backend")

(defun neomoon-current-backend ()
  "`neomoon-backend', or the Neomoon backend when none is set."
  (or neomoon-backend
      (progn (require 'neomoon-bus-backend)
             (setq neomoon-backend (make-neomoon-bus-backend)))))

(cl-defgeneric neomoon-backend-sessions (backend)
  "The sessions of BACKEND whose transcripts are visible, as plists.")
(cl-defgeneric neomoon-backend-transcript-source (backend session)
  "The transcript file of SESSION (a role symbol) in BACKEND, or nil.")
(cl-defgeneric neomoon-backend-send (backend to alarm msg)
  "Send the user's message MSG as ALARM to TO; return its id.")
(cl-defgeneric neomoon-backend-approve (backend id verdict)
  "Answer the permission request ID with VERDICT (\"allow\", \"deny\" or JSON).")
(cl-defgeneric neomoon-backend-board (backend)
  "The running tasks of the board, in order, as plists.")
(cl-defgeneric neomoon-backend-agent-op (backend op agent &optional text)
  "Do OP (`stop' or `message') on AGENT, with TEXT for a message.")
(cl-defgeneric neomoon-backend-capable-p (backend capability)
  "Non-nil when BACKEND, or the Emacs it serves, has CAPABILITY (a symbol).")
(cl-defgeneric neomoon-backend-subscribe (backend topic handler)
  "Call HANDLER with each new message of TOPIC; return a handle to stop it.")

(defun neomoon-sessions () "Sessions of the current backend." (neomoon-backend-sessions (neomoon-current-backend)))
(defun neomoon-board () "Board tasks of the current backend." (neomoon-backend-board (neomoon-current-backend)))
(defun neomoon-transcript-source (session)
  "Transcript file of SESSION in the current backend."
  (neomoon-backend-transcript-source (neomoon-current-backend) session))
(defun neomoon-send (to alarm msg)
  "Send MSG as ALARM to TO through the current backend."
  (neomoon-backend-send (neomoon-current-backend) to alarm msg))
(defun neomoon-approve (id verdict)
  "Answer request ID with VERDICT through the current backend."
  (neomoon-backend-approve (neomoon-current-backend) id verdict))
(defun neomoon-agent-op (op agent &optional text)
  "Do OP on AGENT (with TEXT) through the current backend."
  (neomoon-backend-agent-op (neomoon-current-backend) op agent text))
(defun neomoon-capable-p (capability)
  "Non-nil when the current backend has CAPABILITY."
  (neomoon-backend-capable-p (neomoon-current-backend) capability))

(provide 'neomoon-backend)
;;; neomoon-backend.el ends here
