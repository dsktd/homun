;;; nm-transport.el --- How the editor reaches its owners: one interface, two ways -*- lexical-binding: t -*-

;; The desktop and a remote client are one editor (design/neomoon-next/PLAN.md,
;; "The remote client"); they differ in the transport only.  A transport is
;; two functions, OPEN (CONN) -> a function that stops it, and SEND (CONN
;; ALIST), which `nm-shim' calls for every connection, and the capabilities
;; it gives the editor:
;;
;;   files  the host's files are here: sources are read and watched
;;   cli    the owners' CLIs and the bus are here: the editor runs `neom ...'
;;          and serves its API to them
;;   relay  the documents come from the gateway, read only
;;
;; `local' (the shim's sockets, in nm-shim.el) has files and cli, `remote' (the
;; gateway's channel, in remote/nm-remote-link.el) has relay.  An app says
;; what it needs in `nm-apps-needs'; one that a transport cannot give is not
;; started and says why.  The transport is chosen once, by `nm-start'.

;;; Code:

(require 'cl-lib)

(defconst nm-transport-kinds
  '((local :provides (files cli) :where "here")
    (remote :provides (relay) :where "remotely" :window 3))
  "The transports, with what each gives the editor.
:window is the number of turns of a session's first snapshot, so that a slow
link draws at once; the rest follows (`nm-shim').  None: all the owner holds.")

(defconst nm-transport-needs
  '((files . "host files") (cli . "the owner's CLI"))
  "What an app may need of its transport, with the words that say it.")

(defvar nm-transport 'local "The name of the transport in use.")
(defvar nm-transport--impls nil "The registered (OPEN . SEND) of each transport, by name.")

(defun nm-transport-register (name open send)
  "Make the transport NAME: OPEN and SEND are what `nm-shim' calls."
  (setf (alist-get name nm-transport--impls) (cons open send)))

(defun nm-transport-use (name)
  "Use the transport NAME from now on; the connections made later take it."
  (unless (assq name nm-transport-kinds) (user-error "No transport %s" name))
  (setq nm-transport name))

(defun nm-transport-impl ()
  "The (OPEN . SEND) of the transport in use."
  (or (alist-get nm-transport nm-transport--impls)
      (error "The transport %s is not loaded" nm-transport)))

(defun nm-can (capability)
  "Non-nil when the transport in use gives CAPABILITY: `files', `cli' or `relay'."
  (memq capability (plist-get (alist-get nm-transport nm-transport-kinds) :provides)))

(defun nm-transport-lacks (needs)
  "Why the transport in use cannot give NEEDS (capabilities), else nil.
The reason is \"needs host files\" for the first one missing."
  (when-let* ((missing (cl-find-if-not #'nm-can needs)))
    (concat "needs " (alist-get missing nm-transport-needs))))

(defun nm-transport-where ()
  "The words for the transport in use: \"here\" or \"remotely\"."
  (plist-get (alist-get nm-transport nm-transport-kinds) :where))

(defun nm-transport-window ()
  "The turns the first snapshot of a session is asked to cover, or nil for all."
  (plist-get (alist-get nm-transport nm-transport-kinds) :window))

(provide 'nm-transport)
;;; nm-transport.el ends here
