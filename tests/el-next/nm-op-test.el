;;; nm-op-test.el --- ops with ids, the pending file and the acks, against the stub owner -*- lexical-binding: t -*-

;; The stub plays the broker (`nm-stub-owner'): it acts once per id, answers
;; a seen id again, and refuses when input is off.  The plan's checks: a
;; conversation and a permission answer, a daemon killed mid-send loses no
;; text, and a double-sent id acts once.

(require 'ert)
(require 'nm-op)
(require 'nm-test-stub)

(defconst nm-op-test--doc
  "{\"session\":{\"v\":1},\"blocks\":[],\"permissions\":[{\"id\":\"p1\",\"state\":\"asked\"}]}")

(defmacro nm-op-test--with (&rest body)
  "Run BODY on the stub owner, with the ops file in a temporary root and the owner playing the broker."
  (declare (indent 0))
  `(let ((nm-root (make-temp-file "nmop" t))
         (nm-op--inflight (make-hash-table :test #'equal))
         (nm-op--watched (make-hash-table :test #'equal)))
     (unwind-protect
         (nm-stub-with
           (setq nm-stub-answer #'nm-stub-owner)
           ,@body)
       (delete-directory nm-root t))))

(defun nm-op-test--records () (nm-get "ui/ops"))

(ert-deftest nm-op-a-conversation-and-a-permission-answer ()
  (nm-op-test--with
    (nm-op-restore)
    (nm-stub-join sock nm-op-test--doc)
    (let ((id (nm-op-say "r" "hello there")))
      ;; pending until the owner answers, then gone; the user block is the effect
      (nm-stub-wait (lambda () (null (nm-op-test--records))))
      (should (equal (alist-get 'text (nm-get "session/r" 'blocks 0)) "hello there"))
      (should (equal (alist-get 'device (nm-get "session/r" 'blocks 0)) "host"))
      (should (equal (alist-get 'id (seq-find (lambda (m) (equal (alist-get 'op m) "say")) nm-stub-got)) id)))
    (nm-op-approve "r" "p1")
    (nm-stub-wait (lambda () (equal (nm-get "session/r" 'permissions 0 'state) "allowed")))
    (nm-stub-wait (lambda () (null (nm-op-test--records))))
    (should (= (length nm-stub-acts) 2))))

(ert-deftest nm-op-a-record-is-on-disk-before-the-socket-sees-it ()
  (nm-op-test--with
    (nm-op-restore)
    (nm-stub-join sock nm-op-test--doc)
    (let (seen)
      (cl-letf (((symbol-function 'nm-shim-send)
                 (lambda (&rest _)
                   (setq seen (with-temp-buffer (insert-file-contents (nm-ui-file "ops")) (buffer-string))))))
        (nm-op-say "r" "first the file"))
      (should (string-match-p "first the file" seen)))))

(ert-deftest nm-op-input-disabled-is-shown-and-retry-acts-once ()
  (nm-op-test--with
    (nm-op-restore)
    (nm-stub-join sock nm-op-test--doc)
    (setq nm-stub-mode 'off)
    (let (signals)
      (add-hook 'nm-op-signal-hook (lambda (kind rec) (push (list kind (alist-get 'error rec)) signals)))
      (let ((id (nm-op-say "r" "anyone?")))
        (nm-stub-wait (lambda () (eq (alist-get 'state (car (nm-op-test--records))) 'failed)))
        (should (equal (alist-get 'error (car (nm-op-test--records))) "input disabled"))
        (should (equal signals '((failed "input disabled"))))
        (should-not nm-stub-acts)
        (setq nm-stub-mode 'on)
        (nm-op-retry id)
        (nm-stub-wait (lambda () (null (nm-op-test--records))))
        (should (= (length nm-stub-acts) 1)))
      (remove-hook 'nm-op-signal-hook (car nm-op-signal-hook)))))

(ert-deftest nm-op-a-kill-mid-send-loses-no-text-and-a-double-sent-id-acts-once ()
  (nm-op-test--with
    (nm-op-restore)
    (nm-stub-join sock nm-op-test--doc)
    (setq nm-stub-mode 'mute)               ; the owner takes the text, its ack is lost
    (let ((id (nm-op-say "r" "do not lose me")))
      (nm-stub-wait (lambda () nm-stub-acts))
      ;; the editor is killed: memory goes, the file stays
      (nm-shim-disconnect "r")
      (nm-sched-cancel (list 'nm-op id))
      (clrhash nm-op--inflight) (clrhash nm-op--watched) (clrhash nm-state--docs)
      (setq nm-state--subs nil nm-stub-client nil nm-stub-got nil nm-stub-mode 'on)
      (should-not (nm-get "ui/ops"))
      ;; the next run restores it, pending, and sends it again with the same id once linked
      (nm-op-restore)
      (should (equal (alist-get 'text (car (nm-op-test--records))) "do not lose me"))
      (should (equal (alist-get 'id (car (nm-op-test--records))) id))
      (nm-stub-join sock "{\"session\":{\"v\":1},\"blocks\":[{\"id\":\"u1\",\"type\":\"user\",\"text\":\"do not lose me\"}]}")
      (nm-stub-wait (lambda () (null (nm-op-test--records))))
      (let ((says (seq-filter (lambda (m) (equal (alist-get 'op m) "say")) nm-stub-got)))
        (should (= (length says) 1))
        (should (equal (alist-get 'id (car says)) id)))
      (should (= (length nm-stub-acts) 1))
      (should (= (length (nm-get "session/r" 'blocks)) 1)))))

(ert-deftest nm-op-only-a-say-waits-for-the-link ()
  (nm-op-test--with
    (nm-op-restore)
    ;; no connection at all: a say stays pending, an interrupt fails where the user sees it
    (nm-op-say "r" "later")
    (nm-op-interrupt "r")
    (let ((recs (nm-op-test--records)))
      (should (eq (alist-get 'state (nth 0 recs)) 'pending))
      (should (equal (alist-get 'error (nth 0 recs)) "not connected"))
      (should (eq (alist-get 'state (nth 1 recs)) 'failed)))
    ;; and on restore an unacknowledged interrupt is not sent late
    (nm-ui-set "ops" `(((id . "x") (role . "r") (op . "interrupt") (state . pending))))
    (nm-op-restore)
    (should (eq (alist-get 'state (car (nm-op-test--records))) 'failed))
    (should (string-match-p "stopped" (alist-get 'error (car (nm-op-test--records)))))))

(ert-deftest nm-op-no-ack-in-time-is-marked-late-and-signalled ()
  (nm-op-test--with
    (nm-op-restore)
    (nm-stub-join sock nm-op-test--doc)
    (setq nm-stub-mode 'mute)
    (let ((nm-op-ack-wait 0.1) signals)
      (add-hook 'nm-op-signal-hook (lambda (kind _) (push kind signals)))
      (nm-op-say "r" "slow")
      (nm-stub-wait (lambda () (alist-get 'late (car (nm-op-test--records)))))
      (should (equal signals '(late)))
      (remove-hook 'nm-op-signal-hook (car nm-op-signal-hook)))))

(ert-deftest nm-op-the-detail-message-is-a-say-and-stop-is-a-stop-op ()
  (should (eq nm-detail-send-function #'nm-op-agent))
  (let (said)
    (cl-letf (((symbol-function 'nm-op-say) (lambda (role text) (push (list role text) said))))
      (nm-op-agent 'message "manager" "toolu_a" "hello"))
    (should (equal said '(("manager" "[to agent toolu_a] hello")))))
  (nm-op-test--with
    (nm-op-restore)
    (nm-stub-join sock nm-op-test--doc)
    (let ((id (nm-op-agent 'stop "r" "toolu_a" nil)))
      (nm-stub-wait (lambda () (null (nm-op-test--records))))
      (let ((msg (seq-find (lambda (m) (equal (alist-get 'op m) "stop")) nm-stub-got)))
        (should (equal (alist-get 'id msg) id))
        (should (equal (alist-get 'agent msg) "toolu_a"))))))

(provide 'nm-op-test)
;;; nm-op-test.el ends here
