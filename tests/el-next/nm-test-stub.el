;;; nm-test-stub.el --- a stub of the shim socket for the tests of the new tree -*- lexical-binding: t -*-

;; A Unix socket server in this Emacs standing in for a role's `shim.sock'.
;; `nm-stub-with' binds a fresh replica and the socket `sock'; the role is r.
;; Every line the client sends is decoded into `nm-stub-got' (newest first)
;; and passed to `nm-stub-answer', a function of the decoded line that a test
;; sets to play the owner (`nm-stub-owner' is one).

(require 'ert)
(require 'cl-lib)
(require 'nm-shim)

(defvar nm-stub-got nil "Lines the stub received, newest first.")
(defvar nm-stub-client nil "The stub's side of the connection.")
(defvar nm-stub-answer nil "A function of each decoded line the stub receives, or nil.")

(defun nm-stub-wire (text)
  "TEXT, JSON, as hash tables and vectors, as json-serialize takes it."
  (json-parse-string text :object-type 'hash-table :array-type 'array
                     :null-object :null :false-object :false))

(defun nm-stub-wait (pred)
  "Let the sockets run until PRED holds; fail after three seconds."
  (let ((end (+ (float-time) 3)))
    (while (and (not (funcall pred)) (< (float-time) end))
      (accept-process-output nil 0.02))
    (should (funcall pred))))

(defun nm-stub-say (line)
  "Send LINE, a string, to the client."
  (process-send-string nm-stub-client (concat line "\n")))

(defun nm-stub-snap (state seq &optional epoch base v)
  "A snapshot line of the wire STATE at SEQ."
  (json-serialize `((type . "snapshot") (v . ,(or v 1)) (epoch . ,(or epoch "e1"))
                    (seq . ,seq) (blocks_base . ,(or base 0)) (state . ,state))))

(defun nm-stub-delta (seq op path value &optional epoch)
  "A delta line, of EPOCH when given."
  (json-serialize `((type . "delta") (seq . ,seq) (op . ,op) (path . ,path)
                    (value . ,value) ,@(and epoch `((epoch . ,epoch))))))

(defmacro nm-stub-with (&rest body)
  "Run BODY with a fresh replica, a stub server and `sock' naming its socket."
  (declare (indent 0))
  `(let* ((nm-state--docs (make-hash-table :test #'equal))
          (nm-state--dirty nil) (nm-state--subs nil)
          (nm-shim--conns (make-hash-table :test #'equal))
          (dir (make-temp-file "nmshim" t)) (sock (expand-file-name "s" dir))
          (server (make-network-process
                   :name "nm-stub" :server t :family 'local :service sock
                   :noquery t :coding 'utf-8
                   :filter (lambda (_p s)
                             (dolist (l (split-string s "\n" t))
                               (let ((msg (nm-shim--decode l)))
                                 (push msg nm-stub-got)
                                 (when nm-stub-answer (funcall nm-stub-answer msg)))))
                   :log (lambda (_s c _m) (setq nm-stub-client c)))))
     (setq nm-stub-got nil nm-stub-client nil nm-stub-answer nil)
     (nm-stub-reset)
     (unwind-protect (progn ,@body)
       (nm-shim-disconnect "r")
       (delete-process server)
       (delete-directory dir t))))

(defun nm-stub-join (sock &optional state)
  "Connect role r to SOCK, answer its hello with a snapshot of STATE at seq 0."
  (nm-shim-connect "r" sock)
  (nm-stub-wait (lambda () (and nm-stub-client nm-stub-got)))
  (nm-stub-say (nm-stub-snap
                (nm-stub-wire
                 (or state "{\"session\":{\"v\":1},\"blocks\":[{\"id\":\"a\",\"text\":\"ab\"}]}"))
                0))
  (nm-stub-wait (lambda () (nm-get "session/r"))))

(defun nm-stub-seq ()
  "The seq the replica of r holds."
  (plist-get (nm-state-meta "session/r") :seq))

;;; The owner: set `nm-stub-answer' to `nm-stub-owner' to play the broker.

(defvar nm-stub-mode 'on
  "How the owner answers input: `on', `off' (input disabled) or `mute' (acts, sends no ack).")
(defvar nm-stub-acts nil "The ops the owner acted on, newest first.")
(defvar nm-stub-acks nil "The ack of each id the owner has seen, as (ID . ACK).")
(defvar nm-stub-next 1 "The seq of the next delta the owner sends.")

(defun nm-stub-reset ()
  "Forget what the owner did, and number its next delta 1."
  (setq nm-stub-mode 'on nm-stub-acts nil nm-stub-acks nil nm-stub-next 1))

(defun nm-stub-owner (msg)
  "Play the broker for MSG: act once per id, answer a seen id again, refuse when off.
A say adds a user block, an approve or deny sets permission 0 (the effect is a delta)."
  (let ((op (alist-get 'op msg)) (id (alist-get 'id msg)))
    (when (member op '("say" "interrupt" "background" "stop" "rewind" "approve" "deny"))
      (let ((ack (cond ((eq nm-stub-mode 'off)
                        `((type . "ack") (id . ,id) (ok . :false) (error . "input disabled")))
                       ((cdr (assoc id nm-stub-acks)))
                       (t (push msg nm-stub-acts)
                          (pcase op
                            ("say" (nm-stub--effect "add" "/blocks"
                                                    `((id . ,(format "u%d" (length nm-stub-acts)))
                                                      (type . "user") (text . ,(alist-get 'text msg))
                                                      (device . ,(or (alist-get 'device msg) ""))
                                                      (state . "closed"))))
                            ("approve" (nm-stub--effect "set" "/permissions/0/state" "allowed"))
                            ("deny" (nm-stub--effect "set" "/permissions/0/state" "denied")))
                          (let ((a `((type . "ack") (id . ,id) (ok . t))))
                            (push (cons id a) nm-stub-acks)
                            a)))))
        (unless (eq nm-stub-mode 'mute) (nm-stub-say (json-serialize ack)))))))

(defun nm-stub--effect (op path value)
  "Send the delta that is the effect of an op."
  (nm-stub-say (nm-stub-delta nm-stub-next op path value))
  (cl-incf nm-stub-next))

(provide 'nm-test-stub)
;;; nm-test-stub.el ends here
