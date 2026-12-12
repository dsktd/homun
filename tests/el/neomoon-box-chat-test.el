;;; neomoon-box-chat-test.el --- ERT for the chat with a box role's control socket -*- lexical-binding: t -*-
;; bin/neom-ert tests/el/neomoon-box-chat-test.el

(require 'ert)
(require 'cl-lib)
(require 'json)
(require 'neomoon-box-chat)
(require 'claude-compose)

(defmacro neomoon-box-chat-test--with (reply &rest body)
  "Run BODY with role `bot' whose socket a fake server answers with REPLY (a function of the
request line, returning the answer line, `close' or nil for none); `sock' names the socket."
  (declare (indent 1))
  `(let* ((neomoon-root (make-temp-file "chat" t))
          (sock (expand-file-name "ctl.sock" neomoon-root))
          (seen nil)
          (server (make-network-process
                   :name "fake-bot" :server t :family 'local :service sock :noquery t
                   :filter (lambda (proc line)
                             (push line seen)
                             (let ((answer (funcall ,reply line)))
                               (cond ((eq answer 'close) (delete-process proc))
                                     (answer (process-send-string proc (concat answer "\n")))))))))
     (unwind-protect
         (cl-letf (((symbol-function 'neomoon-tools--roles)
                    (lambda () (list (list 'bot (list 'box (cons 'chat sock)))
                                     (list 'plain (cons 'name "Plain"))))))
           ,@body)
       (delete-process server)
       (delete-directory neomoon-root t))))

(defun neomoon-box-chat-test--send (text)
  "Send TEXT to role bot; return (DONE-CALLED . ERROR) once the answer is in."
  (let (result)
    (neomoon-box-chat-send "bot" text (lambda (err) (setq result (list err))))
    (with-timeout (5 (ignore))
      (while (null result) (accept-process-output nil 0.05)))
    result))

(defun neomoon-box-chat-test--log ()
  (mapcar (lambda (l) (let ((r (json-parse-string l :object-type 'alist)))
                        (cons (alist-get 'who r) (alist-get 'text r))))
          (split-string (with-temp-buffer (insert-file-contents (neomoon-box-chat-log "bot")) (buffer-string))
                        "\n" t)))

(ert-deftest neomoon-box-chat-socket-reads-the-manifest ()
  (neomoon-box-chat-test--with (lambda (_) nil)
    (should (equal sock (neomoon-box-chat-socket 'bot)))
    (should-not (neomoon-box-chat-socket "plain"))
    (should (functionp (claude-compose-route-send (claude-compose-route 'bot))))
    (should-not (claude-compose-route-send (claude-compose-route 'plain)))))

(ert-deftest neomoon-box-chat-ok-reply-is-logged ()
  (neomoon-box-chat-test--with (lambda (_) "{\"ok\":true,\"lines\":[\"hello\",\"there\"]}")
    (should (equal '(nil) (neomoon-box-chat-test--send "hi")))
    (let ((req (json-parse-string (car seen) :object-type 'alist)))
      (should (equal "chat" (alist-get 'cmd req)))
      (should (equal "hi" (alist-get 'text req)))
      (should (equal (neomoon-client) (alist-get 'session req))))
    (should (equal '(("user" . "hi") ("bot" . "hello\nthere")) (neomoon-box-chat-test--log)))))

(ert-deftest neomoon-box-chat-refusal-is-an-error-turn ()
  (neomoon-box-chat-test--with (lambda (_) "{\"ok\":false,\"error\":\"busy: one at a time\"}")
    (should (equal '("busy: one at a time") (neomoon-box-chat-test--send "hi")))
    (should (equal '(("user" . "hi") ("error" . "busy: one at a time")) (neomoon-box-chat-test--log)))))

(ert-deftest neomoon-box-chat-missing-socket-is-an-error-turn ()
  (neomoon-box-chat-test--with (lambda (_) nil)
    (delete-process server)
    (delete-file sock)
    (let ((result (neomoon-box-chat-test--send "hi")))
      (should (string-prefix-p "cannot reach the program" (car result))))
    (should (equal '("user" "error") (mapcar #'car (neomoon-box-chat-test--log))))))

(ert-deftest neomoon-box-chat-closed-connection-is-an-error-turn ()
  (neomoon-box-chat-test--with (lambda (_) 'close)
    (let ((result (neomoon-box-chat-test--send "hi")))
      (should (equal '("the program closed the connection") result)))))

(ert-deftest neomoon-box-chat-silence-times-out ()
  (neomoon-box-chat-test--with (lambda (_) nil)
    (let ((neomoon-box-chat-timeout 0.2))
      (should (equal '("no reply in 0.2 s") (neomoon-box-chat-test--send "hi"))))
    (should (equal '("user" "error") (mapcar #'car (neomoon-box-chat-test--log))))))

(ert-deftest neomoon-box-chat-compose-restores-the-text-on-error ()
  (neomoon-box-chat-test--with (lambda (_) "{\"ok\":false,\"error\":\"model down\"}")
    (with-temp-buffer
      (claude-compose-mode)
      (setq claude-compose--route (claude-compose-route 'bot))
      (insert "hello")
      (claude-compose--send-direct "hello")
      (erase-buffer)
      (with-timeout (5 (ignore))
        (while (string-empty-p (buffer-string)) (accept-process-output nil 0.05)))
      (should (equal "hello" (buffer-string))))))

(ert-deftest neomoon-box-chat-view-shows-turns-and-pending ()
  (neomoon-box-chat-test--with (lambda (_) nil)
    (neomoon-box-chat--note "bot" (neomoon-client) 'user "question")
    (let ((buffer (neomoon-box-chat-buffer "bot")))
      (unwind-protect
          (with-current-buffer buffer
            (should (string-match-p "question" (buffer-string)))
            (should (string-match-p "…" (buffer-string)))
            (neomoon-box-chat--note "bot" (neomoon-client) 'bot "answer")
            (neomoon-store-poll (neomoon-box-chat--store "bot"))
            (neomoon-box-chat-redraw buffer)
            (should (string-match-p "answer" (buffer-string)))
            (should-not (string-match-p "…" (buffer-string))))
        (kill-buffer buffer)))))

(provide 'neomoon-box-chat-test)
;;; neomoon-box-chat-test.el ends here
