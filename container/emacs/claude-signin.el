;;; claude-signin.el --- Renew the manager's Claude sign-in from Emacs -*- lexical-binding: t -*-

;; Sign in (menu S on the desktop, I on the phone's transcript menu) opens *homun-signin*: it
;; asks the `signin' service in the manager's container (container/services/signin/broker.py,
;; a Unix socket, since this container's ~/.claude is read-only with its credentials masked) to
;; start `claude auth login', then shows the sign-in page as a link button and takes the code the
;; page gives back with a secret pill: typed (desktop) or pasted from the clipboard (Paste, both),
;; or on the phone in its text window (Type code).  The phone posts each step as the gateway's
;; `signin' action straight from memory (`claude-remote--request', never the outbox), and the
;; gateway talks to the socket itself.  The service hands whoever starts a login a nonce that
;; code and cancel must carry: the daemon keeps its own here, the gateway its own.
;;
;; Everything the service sends is data: only its state, a claude.ai or anthropic.com URL and one
;; cleaned line are drawn.  The code goes to the service and nowhere else: not into a buffer, the
;; kill ring, a file, a process's arguments, a log, the bus or the transcript.

;;; Code:

(require 'neomoon-paths)

(require 'subr-x)
(require 'neomoon-data)
(require 'neomoon-view)

(defvar claude-bus-transport)
(defvar claude-remote-device)
(declare-function claude-remote--request "claude-remote")
(declare-function neomoon-ask-text "neomoon-ask")
(declare-function widget-setup "wid-edit")

(defvar claude-signin-socket (neomoon-service-file "signin/sock")
  "The socket of the manager's signin service.")

(defconst claude-signin-buffer "*homun-signin*")

(defconst claude-signin-url-regexp "\\`https://\\(?:claude\\.ai\\|[a-z.]*anthropic\\.com\\)/[!-~]+\\'"
  "The only addresses the link button opens.")

(defvar claude-signin--reply nil "The service's newest reply, an alist.")
(defvar claude-signin--timer nil "The poll while a sign-in runs.")
(defvar claude-signin--nonce nil "The nonce of the login this daemon started.")

;;; Talking to the service

(defun claude-signin-request (op &optional code)
  "Ask the signin service OP (start get code cancel), with CODE for code; the reply
as an alist.  Daemon side: the socket is in this container's ~/claude.  A start
replaces any running login and keeps its nonce; code and cancel carry it."
  (let ((out "") (proc nil)
        (req `((op . ,op)
               ,@(and (equal op "start") '((restart . t)))
               ,@(and (member op '("code" "cancel")) `((nonce . ,(or claude-signin--nonce ""))))
               ,@(and code `((code . ,code))))))
    (condition-case err
        (unwind-protect
            (progn
              (setq proc (make-network-process
                          :name "homun-signin" :family 'local :service claude-signin-socket
                          :coding 'utf-8 :noquery t
                          :filter (lambda (_ s) (setq out (concat out s)))))
              (process-send-string proc (concat (json-serialize req) "\n"))
              (with-timeout (5 nil)
                (while (and (not (string-search "\n" out)) (process-live-p proc))
                  (accept-process-output proc 0.1)))
              (let ((reply (ignore-errors (neomoon-data-json out))))
                (when-let* ((nonce (alist-get 'nonce reply))) (setq claude-signin--nonce nonce))
                (or (assq-delete-all 'nonce reply)
                    '((state . "failed") (message . "the signin service gave no answer")))))
          (when proc (delete-process proc)))
      (file-error `((state . "failed")
                    (message . ,(format "the signin service is not running (%s)" (error-message-string err))))))))

(defun claude-signin--remote-p () (bound-and-true-p claude-bus-transport))

(defun claude-signin--ask (op &optional code)
  "Ask OP (with CODE) here or, on a phone, through the gateway; then redraw."
  (if (not (claude-signin--remote-p))
      (claude-signin--take (claude-signin-request op code))
    (claude-remote--request
     "POST" "act"
     (list :id (format "%s-signin-%s" claude-remote-device (neomoon-data-id))
           :ts (floor (float-time)) :kind "signin"
           :args (if code (list :op op :code code) (list :op op)))
     (lambda (answer)
       (let ((res (cdr answer)))
         (claude-signin--take
          (or (and (plist-get res :ok)
                   (ignore-errors (neomoon-data-json (plist-get res :reply))))
              `((state . "failed")
                (message . ,(format "%s" (or (plist-get res :error)
                                             (if (car answer) (format "gateway %s" (car answer))
                                               "the gateway cannot be reached"))))))))))))

(defun claude-signin--take (reply)
  "Keep REPLY, redraw, and poll while the sign-in runs."
  (setq claude-signin--reply reply)
  (claude-signin--draw)
  (when (timerp claude-signin--timer) (cancel-timer claude-signin--timer))
  (setq claude-signin--timer
        (and (member (alist-get 'state reply) '("starting" "open" "checking"))
             (get-buffer claude-signin-buffer)
             (run-at-time 2 nil #'claude-signin--ask "get"))))

;;; The view

(defun claude-signin--send (code &rest _)
  "Send CODE (the secret pill's `:accept'): non-nil when it went."
  (let ((code (string-trim (or code ""))))
    (unless (string-empty-p code)
      (claude-signin--ask "code" code)
      t)))

(defun claude-signin--type-code ()
  "The phone's text window for the code."
  (neomoon-ask-text "Code from the sign-in page" (lambda (text) (claude-signin--send text))))

(defun claude-signin--expiry (expires)
  (if (numberp expires)
      (format "Signed in until %s." (format-time-string "%a %d %b %H:%M" expires))
    "Sign-in expiry unknown."))

(defun claude-signin--buttons (specs)
  (widget-create 'widgetry-buttons
                 :buttons (mapcar (lambda (s) (list :label (car s) :notify (lambda (&rest _) (funcall (cdr s)))))
                                  specs)))

(defun claude-signin--print (data)
  "Insert one node: the `text' above the buttons, or the `controls' of STATE and
URL."
  (pcase data
    (`(text ,state ,expires ,msg ,err)
     (insert (propertize "Sign in: manager" 'face '(:weight bold :height 1.3)) "\n"
             (propertize (claude-signin--expiry expires) 'face 'shadow) "\n\n"
             (pcase state
               ("idle" "Start renews the manager's Claude sign-in.")
               ("starting" "Starting the sign-in…")
               ("open" "1. Open the sign-in page and approve.\n2. Copy the code it shows, then Paste it here.")
               ("checking" "Checking the code…")
               ("ok" "Signed in.")
               (_ "The sign-in failed."))
             "\n")
     (when (and (stringp msg) (not (string-empty-p msg)))
       (insert (propertize (string-trim msg) 'face 'shadow) "\n"))
     (when (stringp err) (insert (propertize err 'face 'error) "\n"))
     (insert "\n"))
    (`(controls ,state ,url)
     (when (require 'widgetry nil t)
       (when (and url (equal state "open"))
         (claude-signin--buttons (list (cons "Open sign-in page" (lambda () (browse-url url)))))
         (insert "\n\n")
         (widget-create 'widgetry-secret :value " Code " :prompt "Code from the sign-in page: "
                        :accept #'claude-signin--send)
         (when (claude-signin--remote-p)
           (insert " ")
           (claude-signin--buttons (list (cons "Type code" #'claude-signin--type-code))))
         (insert "\n\n"))
       (claude-signin--buttons
        (if (member state '("starting" "open" "checking"))
            (list (cons "Cancel" (lambda () (claude-signin--ask "cancel"))))
          (list (cons (if (equal state "idle") "Start" "Start again") (lambda () (claude-signin--ask "start"))))))
       (widget-setup)))))

(defun claude-signin--draw ()
  "Draw the sign-in: the text and the controls are two nodes, so a poll that
changes neither leaves a half-typed code alone."
  (when-let* ((buffer (get-buffer claude-signin-buffer)))
    (with-current-buffer buffer
      (let* ((r claude-signin--reply) (state (or (alist-get 'state r) "idle"))
             (url (alist-get 'url r))
             (url (and (stringp url) (string-match-p claude-signin-url-regexp url) url))
             (text `(text ,state ,(alist-get 'expires r) ,(alist-get 'message r) ,(alist-get 'error r)))
             (controls `(controls ,state ,url)))
        (neomoon-view-draw (list (list 'text text text) (list 'controls controls controls))
                           #'claude-signin--print)))))

;;;###autoload
(defun claude-signin ()
  "Renew the manager's Claude sign-in: open *homun-signin* and start a sign-in."
  (interactive)
  (let ((buffer (get-buffer-create claude-signin-buffer)))
    (with-current-buffer buffer
      (special-mode)
      (when (fboundp 'widgetry-mode) (widgetry-mode 1))
      (setq-local neomoon-stage-tab "signin"))
    (setq claude-signin--reply nil)
    (pop-to-buffer buffer)
    (claude-signin--ask "start")
    buffer))

(provide 'claude-signin)
;;; claude-signin.el ends here
