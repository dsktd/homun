;;; nm-rewind-test.el --- the rewind op of a user block, against the stub owner -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)
(require 'nm-rewind)
(require 'nm-test-stub)

(defconst nm-rewind-test--doc
  (concat "{\"session\":{\"v\":1},\"turns\":[{\"id\":\"t1\",\"started\":1}],\"blocks\":["
          "{\"id\":\"u0\",\"turn\":\"t1\",\"type\":\"user\",\"text\":\"do the thing\"},"
          "{\"id\":\"a1\",\"turn\":\"t1\",\"type\":\"text\",\"text\":\"Done.\"}]}")
  "A session of one turn: what the user said, and the reply.")

(defmacro nm-rewind-test--with (&rest body)
  "Run BODY in the transcript of role r on the stub owner, its files in a temporary root."
  (declare (indent 0))
  `(let ((nm-root (make-temp-file "nmrewind" t))
         (nm-op--inflight (make-hash-table :test #'equal))
         (nm-op--watched (make-hash-table :test #'equal))
         (nm-view--live nil) (kill-ring nil))
     (unwind-protect
         (nm-stub-with
           (setq nm-stub-answer #'nm-stub-owner)
           (nm-op-restore)
           (nm-stub-join sock nm-rewind-test--doc)
           (unwind-protect
               (with-current-buffer (nm-transcript-open "r") ,@body)
             (dolist (name '("*nm:transcript r*" "*nm:compose r*"))
               (when (get-buffer name) (kill-buffer name)))))
       (delete-directory nm-root t))))

(defun nm-rewind-test--sent ()
  "The rewind ops the stub owner received."
  (seq-filter (lambda (m) (equal (alist-get 'op m) "rewind")) nm-stub-got))

(ert-deftest nm-rewind-sends-the-block-and-gives-the-words-back ()
  (nm-rewind-test--with
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
      (goto-char (nm-view-pos "u0"))
      (nm-rewind)
      (nm-stub-wait (lambda () (nm-rewind-test--sent)))
      (should (equal (alist-get 'block (car (nm-rewind-test--sent))) "u0"))
      (nm-stub-wait (lambda () (null (nm-get "ui/ops"))))
      (should (equal (with-current-buffer "*nm:compose r*" (buffer-string)) "do the thing"))
      ;; a box that holds a draft keeps it: the words go to the kill ring
      (goto-char (nm-view-pos "u0"))
      (nm-rewind)
      (nm-stub-wait (lambda () kill-ring))
      (should (equal (with-current-buffer "*nm:compose r*" (buffer-string)) "do the thing"))
      (should (equal (car kill-ring) "do the thing")))))

(ert-deftest nm-rewind-acts-only-on-a-message-of-the-user-and-after-a-yes ()
  (nm-rewind-test--with
    (goto-char (nm-view-pos "a1"))
    (should-error (nm-rewind) :type 'user-error)
    (with-temp-buffer (should-error (nm-rewind) :type 'user-error))
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) nil)))
      (goto-char (nm-view-pos "u0"))
      (nm-rewind))
    (should-not (nm-get "ui/ops"))
    (should-not (get-buffer "*nm:compose r*"))))

(ert-deftest nm-rewind-a-refusal-is-a-failed-row-with-its-reason ()
  (nm-rewind-test--with
    (setq nm-stub-mode 'off)
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
      (goto-char (nm-view-pos "u0"))
      (nm-rewind))
    (nm-stub-wait (lambda () (eq (alist-get 'state (car (nm-get "ui/ops"))) 'failed)))
    (nm-view-render)
    (should (string-match-p "not sent: input disabled\nrewind" (buffer-string)))
    ;; a refusal leaves the compose box alone
    (should-not (get-buffer "*nm:compose r*"))
    ;; Retry sends the block again under a new id
    (setq nm-stub-mode 'on)
    (nm-op-retry (alist-get 'id (car (nm-get "ui/ops"))))
    (nm-stub-wait (lambda () (null (nm-get "ui/ops"))))
    (should (equal (alist-get 'block (car (nm-rewind-test--sent))) "u0"))))

(ert-deftest nm-rewind-is-in-the-command-table-and-on-the-transcript ()
  (should (eq (keymap-lookup (nm-view-keymap 'transcript) "R") #'nm-rewind))
  (should (assq 'nm-rewind (nm-keys-rows "talk"))))

(provide 'nm-rewind-test)
;;; nm-rewind-test.el ends here
