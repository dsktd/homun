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
      (should (equal (nm-compose--text) "half a thou"))
      ;; the bar is read-only
      (goto-char (point-min))
      (should-error (delete-char 1) :type 'text-read-only))))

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

(provide 'nm-compose-test)
;;; nm-compose-test.el ends here
