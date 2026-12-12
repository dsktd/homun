;;; neomoon-box-chat.el --- Chat with a box role's program through its control socket -*- lexical-binding: t -*-

;; A `box' role (lib/roles.nu) runs one program and no Claude session.  When its manifest names
;; `box.chat', the host path of a JSON-lines control socket, the role has a chat: a request
;; {"cmd":"chat","session":CLIENT,"text":TEXT} in, {"ok":true,"lines":[...]} or
;; {"ok":false,"error":MSG} out, one line each.  The compose box of such a role sends there (see
;; `claude-compose-route'), asynchronously, and both turns go to the chat log
;; ~/claude/.services/<role>-chat/<client>.jsonl as {ts, who: user|bot|error, text}.  The role's
;; tab shows that log through `neomoon-store' (the `box-chat' view).  The CLIENT is the session
;; name the program keeps, so each screen has its own.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'neomoon-host)
(require 'neomoon-paths)
(require 'neomoon-sched)
(require 'neomoon-store)
(require 'neomoon-view)
(require 'claude-transcript-faces)

(declare-function neomoon-tools--roles "neomoon-tools")
(declare-function claude-role-name "claude-identity")

(defconst neomoon-box-chat-timeout 130 "Seconds a reply may take before it is an error.")
(defconst neomoon-box-chat-shown 100 "How many of the last turns the view draws.")

(defvar-local neomoon-box-chat--role nil "The role (a string) this chat buffer shows.")

;;;; The manifest and the log

(defun neomoon-box-chat-socket (role)
  "The control socket of ROLE (a string or symbol) from its `box.chat', or nil."
  (when-let* ((roles (ignore-errors (neomoon-tools--roles)))
              (path (alist-get 'chat (alist-get 'box (alist-get (intern (format "%s" role)) roles))))
              ((stringp path)))
    (expand-file-name (replace-regexp-in-string "\\`@root" "~/claude" path))))

(defun neomoon-box-chat-log (role &optional client)
  "The chat log of ROLE for CLIENT (default: this Emacs's)."
  (neomoon-service-file (format "%s-chat/%s.jsonl" role (or client (neomoon-client)))))

(defun neomoon-box-chat-record (role client turn)
  "Append TURN (ts, who, text as an alist or plist) to ROLE's log for CLIENT."
  (let ((file (neomoon-box-chat-log role client)))
    (make-directory (file-name-directory file) t)
    (write-region (concat (json-serialize turn) "\n") nil file 'append 'silent)))

(defun neomoon-box-chat--note (role client who text)
  "Append the turn WHO (user, bot or error) of TEXT to the log of ROLE for CLIENT."
  (neomoon-box-chat-record role client `((ts . ,(format-time-string "%FT%T%z")) (who . ,(symbol-name who))
                                         (text . ,text))))

;;;; The request

(defun neomoon-box-chat--answer (line)
  "(WHO . TEXT) for the answer LINE of the socket."
  (condition-case nil
      (let ((ans (json-parse-string line :object-type 'alist :array-type 'list)))
        (if (eq (alist-get 'ok ans) t)
            (cons 'bot (mapconcat #'identity (alist-get 'lines ans) "\n"))
          (cons 'error (format "%s" (or (alist-get 'error ans) "the program refused")))))
    (error (cons 'error "the program answered with something that is not JSON"))))

(defun neomoon-box-chat--request (socket client text fn)
  "Ask SOCKET for a chat reply to TEXT as session CLIENT.
Call FN once with (WHO . TEXT).
Never waits: the reply comes through the process, else the timeout."
  (let* ((name (format "box-chat:%s:%s" client (float-time)))
         (buffer (generate-new-buffer " *box-chat*" t))
         proc finished)
    (cl-flet ((finish (answer)
                (unless finished
                  (setq finished t)
                  (neomoon-sched-cancel name)
                  (when (process-live-p proc) (delete-process proc))
                  (kill-buffer buffer)
                  (funcall fn answer))))
      (condition-case err
          (progn
            (setq proc (make-network-process
                        :name name :family 'local :service socket :buffer buffer :noquery t
                        :coding 'utf-8-unix
                        :filter (lambda (_ chunk)
                                  (let ((line (with-current-buffer buffer
                                                (goto-char (point-max))
                                                (insert chunk)
                                                (goto-char (point-min))
                                                (and (search-forward "\n" nil t)
                                                     (buffer-substring (point-min) (1- (point)))))))
                                    (when line (finish (neomoon-box-chat--answer line)))))
                        :sentinel (lambda (p _)
                                    (unless (process-live-p p)
                                      (finish (cons 'error "the program closed the connection"))))))
            (process-send-string proc (concat (json-serialize `((cmd . "chat") (session . ,client) (text . ,text)))
                                              "\n"))
            (neomoon-sched-after-idle
             0 (lambda () (finish (cons 'error (format "no reply in %s s" neomoon-box-chat-timeout))))
             name :wait neomoon-box-chat-timeout :always t))
        (error (finish (cons 'error (format "cannot reach the program: %s" (error-message-string err)))))))))

(defun neomoon-box-chat-send (role text done)
  "Send TEXT to ROLE's program as this Emacs's client.
Call DONE with nil, or the error text.
Both turns are logged; an error is a turn too."
  (let ((client (neomoon-client)))
    (neomoon-box-chat--note role client 'user text)
    (neomoon-box-chat--request
     (or (neomoon-box-chat-socket role) (error "%s has no box.chat" role)) client text
     (lambda (answer)
       (neomoon-box-chat--note role client (car answer) (cdr answer))
       (funcall done (and (eq (car answer) 'error) (cdr answer)))))))

;;;; The view

(defun neomoon-box-chat--parse (line)
  (condition-case nil (json-parse-string line :object-type 'alist) (error nil)))

(defun neomoon-box-chat--store (role)
  (let ((store (neomoon-store-open 'lines (neomoon-box-chat-log role) #'neomoon-box-chat--parse)))
    (neomoon-store-poll store)
    store))

(defun neomoon-box-chat--model (role)
  "The last turns of ROLE's log, oldest first, and whether a request is still open."
  (let* ((records (neomoon-store-records (neomoon-box-chat--store role)))
         (shown (last records neomoon-box-chat-shown))
         (final (car (last shown)))
         (open (and final (equal (alist-get 'who final) "user")
                    (ignore-errors
                      (< (float-time (time-since (date-to-time (alist-get 'ts final))))
                         neomoon-box-chat-timeout)))))
    (list :turns shown :pending open)))

(defun neomoon-box-chat--nodes (layout _viewport)
  (let ((i 0))
    (append
     (mapcar (lambda (turn)
               (let* ((who (alist-get 'who turn)) (text (or (alist-get 'text turn) ""))
                      (face (pcase who ("user" 'claude-transcript-you-body) ("error" 'claude-transcript-error)
                                   (_ 'claude-transcript-claude-body))))
                 (list (cl-incf i) (list who text)
                       (propertize (format "%s %s\n\n"
                                           (propertize (pcase who ("user" "you") ("error" "!") (_ "bot")) 'face 'bold)
                                           (replace-regexp-in-string "\n" "\n    " text))
                                   'face face))))
             (plist-get layout :turns))
     (when (plist-get layout :pending)
       (list (list 'pending 0 (propertize "  …\n" 'face 'shadow)))))))

(defvar neomoon-box-chat--role-model nil "The role the next `box-chat' model call reads.")

(neomoon-view-define 'box-chat
  :model (lambda () (neomoon-box-chat--model neomoon-box-chat--role-model))
  :layout (lambda (data _width) data)
  :text #'neomoon-box-chat--nodes)

(defun neomoon-box-chat-redraw (buffer)
  "Draw the chat of BUFFER again."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (let ((inhibit-read-only t) (neomoon-box-chat--role-model neomoon-box-chat--role)
            (keep (and (get-buffer-window buffer t) (= (point) (point-max)))))
        (neomoon-view-render 'box-chat buffer)
        (when (or keep (= (point-min) (point-max))) (goto-char (point-max)))
        (dolist (w (get-buffer-window-list buffer nil t)) (set-window-point w (point-max)))))))

(define-derived-mode neomoon-box-chat-mode special-mode "Chat"
  "A box role's chat, read only; the role's compose box sends."
  (setq truncate-lines nil word-wrap t))

(defun neomoon-box-chat-buffer (role)
  "The chat buffer of ROLE (a string), made and following its log on first use."
  (let ((buffer (get-buffer-create (format "*chat: %s*" (claude-role-name role)))))
    (with-current-buffer buffer
      (unless (derived-mode-p 'neomoon-box-chat-mode)
        (neomoon-box-chat-mode)
        (setq neomoon-box-chat--role role)
        (make-directory (file-name-directory (neomoon-box-chat-log role)) t)
        (let ((store (neomoon-box-chat--store role)))
          (neomoon-store-subscribe store (lambda (_) (neomoon-box-chat-redraw buffer)))
          (neomoon-store-watch store))))
    (neomoon-box-chat-redraw buffer)
    buffer))

(provide 'neomoon-box-chat)
;;; neomoon-box-chat.el ends here
