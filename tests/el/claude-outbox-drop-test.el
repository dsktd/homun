;;; claude-outbox-drop-test.el --- ERT: Drop on a failed message, a Stop that races the tail -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -L tests/el -l tests/el/claude-outbox-drop-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'claude-transcript)
(require 'claude-transcript-view)
(require 'claude-compose)

(defmacro claude-outbox-drop-test--with (&rest body)
  `(let ((claude-compose--outbox nil) (claude-compose--dropped nil)
         (claude-compose-outbox-functions nil) (claude-compose-stop-grace 0.4))
     ,@body))

(defun claude-outbox-drop-test--sent (id text)
  (let ((m (claude-compose--add id text 'sending)))
    (claude-compose--set m 'sent)
    m))

(defun claude-outbox-drop-test--press (text word)
  "Press the WORD button of the outbox string TEXT with RET."
  (let ((pos (string-match word text)))
    (should pos)
    (funcall (lookup-key (get-text-property pos 'keymap text) (kbd "RET")))))

(ert-deftest claude-outbox-drop-button-drops-a-failed-item ()
  (claude-outbox-drop-test--with
   (let ((m (claude-compose--add "1" "gone" 'failed "refused")))
     (let ((text (claude-transcript-tail-outbox-string claude-compose--outbox))
           (claude-compose--info nil))
       (cl-letf (((symbol-function 'claude-compose--pump) #'ignore))
         (claude-outbox-drop-test--press text "drop")))
     (should-not (memq m claude-compose--outbox))
     (should-not (string-match-p "gone" (claude-transcript-tail-outbox-string claude-compose--outbox)))
     ;; a re-render or a sync does not bring it back
     (claude-compose--add "1" "gone" 'failed "again")
     (should-not claude-compose--outbox))))

(ert-deftest claude-outbox-drop-stop-before-tail-is-not-failed ()
  (claude-outbox-drop-test--with
   (let ((m (claude-outbox-drop-test--sent "1" "hello")))
     (cl-letf (((symbol-function 'claude-compose--tail-caught-up-p) (lambda (_) nil)))
       (claude-compose-turn-ended (+ (float-time) 1))
       (should (eq 'sent (plist-get m :state)))
       (sleep-for 0.7)
       (should (eq 'failed (plist-get m :state)))
       (should (plist-get m :unconfirmed))
       (should (string-match-p "not confirmed" (plist-get m :error)))))))

(ert-deftest claude-outbox-drop-seen-before-tail-catches-up-keeps-it-sent ()
  (claude-outbox-drop-test--with
   (let ((m (claude-outbox-drop-test--sent "1" "hello")) (caught nil))
     (cl-letf (((symbol-function 'claude-compose--tail-caught-up-p) (lambda (_) caught)))
       (claude-compose-turn-ended (+ (float-time) 1))
       (should (claude-compose-seen "hello"))
       (setq caught t)
       (sleep-for 0.5)
       (should-not (eq 'failed (plist-get m :state)))))))

(ert-deftest claude-outbox-drop-late-seen-clears-not-confirmed ()
  (claude-outbox-drop-test--with
   (let ((m (claude-outbox-drop-test--sent "1" "hello")))
     (claude-compose--unconfirm (list m))
     (should (eq 'failed (plist-get m :state)))
     (should (claude-compose-seen "hello"))
     (should-not (eq 'failed (plist-get m :state)))
     (should-not (plist-get m :unconfirmed)))))

(ert-deftest claude-outbox-drop-retry-keeps-the-other-unconfirmed-message ()
  (claude-outbox-drop-test--with
   (let* ((claude-compose-queue-dir (make-temp-file "cq" t))
          (a (claude-outbox-drop-test--sent "1" "first"))
          (b (claude-outbox-drop-test--sent "2" "second")))
     (plist-put a :bus 'manager)
     (plist-put b :bus 'manager)
     (claude-compose--unconfirm (list a b))
     (should (eq 'failed (plist-get b :state)))
     (cl-letf (((symbol-function 'claude-compose--pump) #'ignore)
               ((symbol-function 'claude-bus-user-retry) #'ignore)
               ((symbol-function 'claude-compose--bus-sync) #'ignore)
               ((symbol-function 'claude-compose--tail-caught-up-p) (lambda (_) nil)))
       (claude-compose-retry)
       (claude-compose--sync))
     (should (eq 'pending (plist-get a :state)))
     (should (memq b claude-compose--outbox))
     (should (eq 'failed (plist-get b :state))))))

(provide 'claude-outbox-drop-test)
;;; claude-outbox-drop-test.el ends here
