;;; nm-signin.el --- Renew the manager's Claude sign-in from the editor -*- lexical-binding: t -*-

;; `nm-signin' shows the view `signin' and asks the `signin' service in the
;; manager's container (container/services/signin/broker.py; a Unix socket,
;; since this container's ~/.claude is read-only) to start `claude auth
;; login'.  The view says what to do: o opens the sign-in page, c takes the
;; code the page gives back (`read-passwd', so it is never shown) and p takes
;; it from the clipboard; s starts again and k cancels.  While a login runs
;; the service is asked again every 2 seconds, through `nm-defer'.
;;
;; Everything the service sends is data: only its state, a claude.ai or
;; anthropic.com URL and one cleaned line are drawn.  The code goes to the
;; service and nowhere else: not into a buffer, the kill ring, a file, a
;; process's arguments, a log, the bus or the transcript.  The service hands
;; whoever starts a login a nonce that code and cancel must carry.  The
;; phone's path through the gateway is not ported: it needs the transport's
;; request, which the remote client does not have yet (not available
;; remotely, as `nm-apps-needs' says).

;;; Code:

(require 'subr-x)
(require 'nm-paths)
(require 'nm-state)
(require 'nm-sched)
(require 'nm-shim)
(require 'nm-view)
(require 'nm-region)
(require 'nm-theme)
(require 'nm-apps)

(defvar nm-signin-socket nil "The socket of the signin service, else signin/sock of the services.")
(defconst nm-signin-url-regexp "\\`https://\\(?:claude\\.ai\\|[a-z.]*anthropic\\.com\\)/[!-~]+\\'"
  "The only addresses the page is opened at.")
(defvar nm-signin--nonce nil "The nonce of the login this daemon started.")

(defun nm-signin--socket () (or nm-signin-socket (nm-service-file "signin/sock")))

(defun nm-signin--failed (text) `((state . "failed") (message . ,text)))

(defun nm-signin-request (op callback &optional code)
  "Ask the service OP (start get code cancel), with CODE for code.
CALLBACK gets the reply, an alist, once it answers or fails.  A start
replaces any running login and keeps its nonce; code and cancel carry it."
  (let* ((out "") done
         (finish (lambda (reply) (unless done (setq done t) (funcall callback reply))))
         (req `((op . ,op) ,@(and (equal op "start") '((restart . t)))
                ,@(and (member op '("code" "cancel")) `((nonce . ,(or nm-signin--nonce ""))))
                ,@(and code `((code . ,code))))))
    (condition-case err
        (let ((proc (make-network-process
                     :name "nm-signin" :family 'local :service (nm-signin--socket)
                     :coding 'utf-8 :noquery t
                     :filter (lambda (p s)
                               (setq out (concat out s))
                               (when (string-search "\n" out)
                                 (let ((reply (ignore-errors (nm-shim--decode out))))
                                   (when-let* ((nonce (alist-get 'nonce reply))) (setq nm-signin--nonce nonce))
                                   (funcall finish (or (assq-delete-all 'nonce reply)
                                                       (nm-signin--failed "the signin service gave no answer"))))
                                 (delete-process p)))
                     :sentinel (lambda (_ _)
                                 (funcall finish (nm-signin--failed "the signin service closed the connection"))))))
          (process-send-string proc (concat (json-serialize req) "\n"))
          (nm-defer (lambda () (when (process-live-p proc) (delete-process proc))
                      (funcall finish (nm-signin--failed "the signin service gave no answer")))
                    5))
      (file-error (funcall finish (nm-signin--failed
                                   (format "the signin service is not running (%s)"
                                           (error-message-string err))))))))

(defun nm-signin--ask (op &optional code)
  "Ask OP (with CODE), keep the reply as the document \"signin\", poll while it runs."
  (nm-signin-request
   op
   (lambda (reply)
     (nm-ui-set "signin" reply)
     (when (member (alist-get 'state reply) '("starting" "open" "checking"))
       (nm-defer (lambda () (when (get-buffer "*nm:signin*") (nm-signin--ask "get"))) 2 "signin poll")))
   code))

(defun nm-signin--nodes (_arg)
  "The lines of the view: the state, what to do, the keys that fit."
  (let* ((r (nm-get "ui/signin")) (state (or (alist-get 'state r) "idle"))
         (expires (alist-get 'expires r)) (msg (alist-get 'message r)) (err (alist-get 'error r))
         (url (alist-get 'url r)) (url (and (stringp url) (string-match-p nm-signin-url-regexp url) url)))
    `(("title" . ("Sign in: manager" . bold))
      ("expiry" . (,(if (numberp expires) (format-time-string "Signed in until %a %d %b %H:%M." expires)
                      "Sign-in expiry unknown.")
                   . nm-time))
      ("state" . (,(pcase state
                     ("idle" "s starts a new sign-in of the manager.")
                     ("starting" "Starting the sign-in…")
                     ("open" (if url "o opens the sign-in page; approve, then c types the code it shows (p pastes it)."
                               "Waiting for the sign-in page…"))
                     ("checking" "Checking the code…")
                     ("ok" "Signed in.")
                     (_ "The sign-in failed: s starts again."))
                  . nil))
      ,@(and (stringp msg) (not (string-empty-p msg)) `(("msg" . (,(string-trim msg) . nm-time))))
      ,@(and (stringp err) `(("err" . (,err . nm-error))))
      ,@(and (member state '("starting" "open" "checking")) '(("cancel" . ("k cancels." . nm-time)))))))

(defun nm-signin--draw (data _arg) (concat (propertize (car data) 'face (cdr data)) "\n"))

(defun nm-signin-open-page ()
  "Open the sign-in page in the browser."
  (interactive)
  (let ((url (nm-get "ui/signin" 'url)))
    (if (and (stringp url) (string-match-p nm-signin-url-regexp url)) (browse-url url)
      (user-error "No sign-in page yet"))))

(defun nm-signin--send (code)
  "Send CODE to the service when it is not empty."
  (let ((code (string-trim (or code ""))))
    (when (string-empty-p code) (user-error "No code"))
    (nm-signin--ask "code" code)))

(defun nm-signin-code ()
  "Type the code the sign-in page gave; it is not shown."
  (interactive)
  (nm-signin--send (read-passwd "Code from the sign-in page: ")))

(defun nm-signin-paste ()
  "Send the code in the clipboard."
  (interactive)
  (nm-signin--send (gui-get-selection 'CLIPBOARD 'STRING)))

(defun nm-signin-start () "Start a sign-in." (interactive) (nm-signin--ask "start"))
(defun nm-signin-cancel () "Cancel the running sign-in." (interactive) (nm-signin--ask "cancel"))

(nm-defview signin
  :reads '(("ui/signin"))
  :nodes #'nm-signin--nodes
  :draw #'nm-signin--draw
  :keys (define-keymap "s" #'nm-signin-start "k" #'nm-signin-cancel "o" #'nm-signin-open-page
          "c" #'nm-signin-code "p" #'nm-signin-paste))

(defun nm-signin ()
  "Renew the manager's Claude sign-in: show the view and start one."
  (interactive)
  (nm-region-pin 'stage 'signin)
  (nm-signin-start))

(nm-app nm-signin :commands ((nm-signin "S" "tools" stage)))

(provide 'nm-signin)
;;; nm-signin.el ends here
