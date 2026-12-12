;;; claude-signin-test.el --- The manager's sign-in view and its API -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)
(require 'claude-signin)
(require 'claude-bus)
(require 'claude-remote)
(require 'neomoon-test-helper)

(defun claude-signin-test--draw (reply)
  (with-temp-buffer
    (rename-buffer claude-signin-buffer t)
    (let ((claude-signin-buffer (buffer-name)) (claude-signin--reply reply))
      (cl-letf (((symbol-function 'browse-url) #'ignore))
        (claude-signin--draw))
      (string-replace "\u00a0" " " (buffer-string)))))

(ert-deftest claude-signin-shows-only-claude-urls ()
  "The link button and code pill show for a claude.ai URL, never for another address."
  (let ((ok (claude-signin-test--draw '((state . "open") (url . "https://claude.ai/oauth/authorize?x=1"))))
        (bad (claude-signin-test--draw '((state . "open") (url . "https://evil.example/x")))))
    (should (string-search "Open sign-in page" ok))
    (should (string-search "Code" ok))
    (should-not (string-search "Open sign-in page" bad))
    (should-not (string-search "evil" bad))))

(ert-deftest claude-signin-draws-state-and-expiry ()
  (let ((text (claude-signin-test--draw '((state . "failed") (message . "Couldn't log in: no") (expires . 0)))))
    (should (string-search "The sign-in failed." text))
    (should (string-search "Couldn't log in: no" text))
    (should (string-search "Start again" text))
    (should (string-search "Signed in until" text))))

(ert-deftest claude-signin-redraw-leaves-unchanged-controls ()
  "A poll with the same state redraws neither node; a new message redraws only the text."
  (with-temp-buffer
    (rename-buffer claude-signin-buffer t)
    (let* ((claude-signin-buffer (buffer-name))
           (claude-signin--reply '((state . "open") (url . "https://claude.ai/x"))))
      (claude-signin--draw)
      (let ((at (car (neomoon-view-region 'controls))))
        (let ((inhibit-read-only t)) (put-text-property at (1+ at) 'probe t))
        (claude-signin--draw)
        (setq claude-signin--reply '((state . "open") (url . "https://claude.ai/x") (message . "hi")))
        (claude-signin--draw)
        (should (string-search "hi" (buffer-string)))
        (should (get-text-property (car (neomoon-view-region 'controls)) 'probe))))))

(ert-deftest claude-signin-without-service-fails-cleanly ()
  (let ((claude-signin-socket (make-temp-name "/tmp/no-signin-sock-")))
    (should (equal (alist-get 'state (claude-signin-request "get")) "failed"))))

(ert-deftest claude-signin-phone-posts-the-code-from-memory ()
  "On a phone each step is one direct POST of the signin action: never the outbox."
  (let ((claude-bus-transport 'remote) (claude-remote-device "phone") posted)
    (cl-letf (((symbol-function 'claude-remote--request)
               (lambda (method path body cb) (push (list method path body) posted)
                 (funcall cb '(200 :ok t :reply "{\"state\":\"checking\"}"))))
              ((symbol-function 'claude-remote-act) (lambda (&rest _) (error "queued to the outbox"))))
      (claude-signin--ask "code" "s3cret-code"))
    (pcase-let ((`(,method ,path ,body) (car posted)))
      (should (equal (list method path) '("POST" "act")))
      (should (equal (plist-get body :kind) "signin"))
      (should (equal (plist-get body :args) '(:op "code" :code "s3cret-code"))))
    (should (equal (alist-get 'state claude-signin--reply) "checking"))))

(ert-deftest claude-signin-daemon-keeps-and-sends-the-nonce ()
  "A start keeps the service's nonce out of the reply; code carries it."
  (let* ((sock (make-temp-name "/tmp/signin-test-")) (got nil)
         (server (make-network-process
                  :name "signin-test" :family 'local :service sock :server t :noquery t
                  :filter (lambda (proc text)
                            (let ((req (json-parse-string text :object-type 'alist)))
                              (push req got)
                              (process-send-string
                               proc (if (equal (alist-get 'op req) "start")
                                        "{\"state\":\"starting\",\"nonce\":\"n0\"}\n"
                                      "{\"state\":\"checking\"}\n"))))))
         (claude-signin-socket sock) (claude-signin--nonce nil))
    (unwind-protect
        (progn
          (should-not (assq 'nonce (claude-signin-request "start")))
          (should (equal claude-signin--nonce "n0"))
          (claude-signin-request "code" "c0de")
          (should (equal (alist-get 'restart (cadr got)) t))
          (should (equal (alist-get 'nonce (car got)) "n0"))
          (should (equal (alist-get 'code (car got)) "c0de")))
      (delete-process server)
      (ignore-errors (delete-file sock)))))
