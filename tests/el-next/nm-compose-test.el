;;; nm-compose-test.el --- the compose box: draft in state, send is an op -*- lexical-binding: t -*-

(require 'ert)
(require 'nm-compose)
(require 'nm-test-stub)

(defmacro nm-compose-test--with (&rest body)
  "Run BODY on the stub owner with the files in a temporary root, and a clean box."
  (declare (indent 0))
  `(let ((nm-root (make-temp-file "nmcompose" t))
         (nm-op--inflight (make-hash-table :test #'equal))
         (nm-op--watched (make-hash-table :test #'equal)))
     (unwind-protect
         (nm-stub-with
           (setq nm-stub-answer #'nm-stub-owner)
           (nm-op-restore)
           (nm-compose-restore)
           (unwind-protect (progn ,@body)
             (when (get-buffer "*nm:compose r*")
               (let ((kill-buffer-hook nil)) (kill-buffer "*nm:compose r*")))
             (nm-sched-cancel '(nm-compose "r"))))
       (delete-directory nm-root t))))

(defun nm-compose-test--type (text)
  (with-current-buffer (nm-compose-open "r") (goto-char (point-max)) (insert text)))

(ert-deftest nm-compose-send-is-an-op-and-the-box-empties ()
  (nm-compose-test--with
    (nm-stub-join sock "{\"session\":{\"v\":1},\"blocks\":[],\"permissions\":[]}")
    (nm-compose-test--type "hello\nsecond line")
    (with-current-buffer "*nm:compose r*"
      (nm-compose-send)
      (should (equal (nm-compose--text) ""))
      (should (equal (alist-get 'r (nm-get "ui/draft")) "")))
    (nm-stub-wait (lambda () (null (nm-op-list))))
    (should (equal (alist-get 'text (nm-get "session/r" 'blocks 0)) "hello\nsecond line"))
    (should (= (length nm-stub-acts) 1))))

(ert-deftest nm-compose-drop-removes-the-newest-unsent-message ()
  (nm-compose-test--with
    (nm-ui-set "ops" '(((id . "a") (role . "r") (op . "say") (text . "old") (state . failed))
                       ((id . "b") (role . "r") (op . "say") (text . "new") (state . pending))
                       ((id . "c") (role . "x") (op . "say") (text . "other") (state . pending))))
    (with-current-buffer (nm-compose-open "r")
      (cl-letf (((symbol-function 'y-or-n-p) (lambda (_) nil)))
        (nm-compose-drop))
      (should (= 3 (length (nm-op-list))))
      (cl-letf (((symbol-function 'y-or-n-p) (lambda (_) t)))
        (nm-compose-drop))
      (should (equal (mapcar (lambda (r) (alist-get 'id r)) (nm-op-list)) '("a" "c")))
      (nm-compose-drop)
      (should (equal (mapcar (lambda (r) (alist-get 'id r)) (nm-op-list)) '("c")))
      (should-error (nm-compose-drop) :type 'user-error))))

(ert-deftest nm-compose-real-typing-works-after-the-bar ()
  (nm-compose-test--with
    (with-current-buffer (nm-compose-open "r")
      (goto-char (point-max))
      (let ((last-command-event ?a)) (self-insert-command 1))
      (default-indent-new-line)
      (let ((last-command-event ?b)) (self-insert-command 1))
      (should (equal (nm-compose--text) "a\nb"))
      (kill-region (point-min) (point-max))
      (should (equal (nm-compose--text) "")))))

(ert-deftest nm-compose-whole-buffer-operators-work ()
  (nm-compose-test--with
    (with-current-buffer (nm-compose-open "r")
      (dolist (op (list (lambda () (goto-char (point-min)) (kill-whole-line 2))
                        (lambda () (kill-region (point-min) (point-max)))
                        #'erase-buffer))
        (erase-buffer) (insert "one\ntwo")
        (funcall op)
        (should (equal (nm-compose--text) ""))
        (insert "again")
        (should (equal (nm-compose--text) "again"))))))

(ert-deftest nm-compose-the-bar-is-in-the-header-not-the-text ()
  (nm-compose-test--with
    (with-current-buffer (nm-compose-open "r")
      (should (equal (buffer-string) ""))
      (let ((h (eval (cadr header-line-format) t)))
        (should (string-match-p "Send" h))
        (should (string-match-p "Clear" h)))
      (should (functionp (get-text-property 0 'nm-widget (nm-compose--bar)))))))

(ert-deftest nm-compose-a-terminal-header-click-finds-the-button-by-column ()
  (nm-compose-test--with
    (with-current-buffer (nm-compose-open "r")
      (let (ran)
        (cl-letf (((symbol-function 'posn-string) (lambda (_) nil))
                  ((symbol-function 'posn-col-row) (lambda (_) '(2 . 0)))
                  ((symbol-function 'event-start) (lambda (_) (list (selected-window) 1))))
          (setq nm-compose--bar-string
                (propertize " Send " 'nm-widget (lambda () (setq ran t))))
          (nm-compose-bar-press 'e))
        (should ran)))))

(ert-deftest nm-compose-an-empty-box-does-not-send ()
  (nm-compose-test--with
    (nm-compose-test--type "  \n ")
    (with-current-buffer "*nm:compose r*"
      (should-error (nm-compose-send) :type 'user-error))
    (should-not (nm-op-list))))

(ert-deftest nm-compose-the-draft-survives-a-restart-and-is-stored-when-idle ()
  (nm-compose-test--with
    (nm-compose-test--type "half a thou")
    ;; typing queued one named idle job, no timer of its own
    (should (gethash '(nm-compose "r") nm-sched--pending))
    (with-current-buffer "*nm:compose r*" (nm-compose--store))
    (let ((kill-buffer-hook nil)) (kill-buffer "*nm:compose r*"))
    ;; the editor restarts: memory is empty, the file is not
    (clrhash nm-state--docs)
    (setq nm-state--subs nil)
    (nm-compose-restore)
    (with-current-buffer (nm-compose-open "r")
      (should (equal (nm-compose--text) "half a thou")))))

(ert-deftest nm-compose-the-header-says-what-waits-and-what-failed ()
  (nm-compose-test--with
    (with-current-buffer (nm-compose-open "r")
      (should (string-match-p "To r · link unknown" (nm-compose--status)))
      (nm-state-load "ui/shim/r" '((state . down) (text . "the socket closed")))
      (should (string-match-p "link down: the socket closed" (nm-compose--status)))
      (nm-ui-set "ops" '(((id . "a") (role . "r") (op . "say") (state . pending))
                         ((id . "b") (role . "r") (op . "say") (state . failed) (error . "input disabled"))))
      (should (string-match-p "1 waiting · 1 not sent" (nm-compose--status))))))

(ert-deftest nm-compose-restores-a-draft-file-of-the-old-string-keyed-shape ()
  (nm-compose-test--with
    (nm-state-load "ui/draft" '(("r" . "fix these issues") ("s" . "") "junk" ("t" . 5)))
    (nm-state-flush)
    (should (equal (nm-compose--drafts (nm-get "ui/draft")) '((r . "fix these issues") (s . ""))))
    (should (equal (nm-compose--draft "r") "fix these issues"))
    (with-current-buffer (nm-compose-open "r") (should (equal (nm-compose--text) "fix these issues")))))

(ert-deftest nm-compose-the-placeholder-is-an-overlay-and-is-not-sendable ()
  (nm-compose-test--with
    (with-current-buffer (nm-compose-open "r")
      (should (equal (buffer-string) ""))
      (should (overlay-get nm-compose--hint 'after-string))
      (insert "x") (nm-compose--hint-update)
      (should-not (overlay-get nm-compose--hint 'after-string))
      (erase-buffer) (insert nm-compose-placeholder)
      (should-error (nm-compose-send) :type 'user-error)
      (should-not (nm-op-list)))))

(ert-deftest nm-compose-history-browses-sent-messages-and-returns-the-typed-text ()
  (nm-compose-test--with
    (nm-stub-join sock "{\"session\":{\"v\":1},\"blocks\":[],\"permissions\":[]}")
    (with-current-buffer (nm-compose-open "r")
      (dolist (m '("one" "two")) (insert m) (nm-compose-send))
      ;; let the ops finish before the stub server goes
      (nm-stub-wait (lambda () (null (nm-op-list))))
      (insert "draft")
      (nm-compose-previous) (should (equal (nm-compose--text) "two"))
      (nm-compose-previous) (should (equal (nm-compose--text) "one"))
      (should-error (nm-compose-previous) :type 'user-error)
      (nm-compose-next) (nm-compose-next)
      (should (equal (nm-compose--text) "draft")))))

(ert-deftest nm-compose-the-header-shows-a-working-turn ()
  (nm-compose-test--with
    (with-current-buffer (nm-compose-open "r")
      (should-not (string-match-p "working" (nm-compose--status)))
      (nm-state-load "session/r" `((session (state . "running"))
                                   (turns ((id . "t") (state . "running") (started . ,(- (float-time) 125))))))
      (should (string-match-p "working 2m" (nm-compose--status))))))

(ert-deftest nm-compose-box-keeps-its-role-when-the-mode-runs-again ()
  (nm-compose-test--with
    (nm-compose-test--type "hi")
    (with-current-buffer "*nm:compose r*"
      (nm-compose-mode)
      (should (equal nm-compose--role "r")))
    (with-current-buffer (nm-compose-open "r")
      (should (equal nm-compose--role "r"))
      (should nm-compose--subs)
      (nm-compose--store))))

(provide 'nm-compose-test)
;;; nm-compose-test.el ends here

(ert-deftest nm-compose-background-is-a-background-op ()
  (nm-compose-test--with
    (nm-stub-join sock "{\"session\":{\"v\":1},\"blocks\":[],\"permissions\":[]}")
    (with-current-buffer (nm-compose-open "r")
      (should (eq (key-binding (kbd "C-c C-b")) #'nm-compose-background))
      (nm-compose-background))
    (nm-stub-wait (lambda () (null (nm-op-list))))
    (should (seq-find (lambda (m) (equal (alist-get 'op m) "background")) nm-stub-got))))
