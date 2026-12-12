;;; nm-transcript-stream-test.el --- a live transcript from the shim socket -*- lexical-binding: t -*-

;; A stub of the shim socket (as in nm-shim-test) is fed the session document
;; of the `edits' fixture as its snapshot, then a new turn as deltas, the
;; reply streamed in pieces.  The transcript must follow with no Lisp timer
;; made or armed, and draw only the node that changed.

(require 'ert)
(require 'nm-shim)
(require 'nm-transcript)
(require 'nm-test-util)

(defconst nm-transcript-stream-test--dir (file-name-directory (or load-file-name buffer-file-name)))
(defvar nm-transcript-stream-test--client nil "The stub's side of the connection.")
(defvar nm-transcript-stream-test--got nil "Lines the stub received.")

(defun nm-transcript-stream-test--wait (pred)
  "Let the sockets run until PRED holds; fail after three seconds."
  (let ((end (+ (float-time) 3)))
    (while (and (not (funcall pred)) (< (float-time) end)) (accept-process-output nil 0.02))
    (should (funcall pred))))

(defun nm-transcript-stream-test--send (alist)
  "Send ALIST to the client as one JSON line."
  (process-send-string nm-transcript-stream-test--client (concat (json-serialize alist) "\n")))

(defun nm-transcript-stream-test--delta (seq op path value)
  (nm-transcript-stream-test--send `((type . "delta") (seq . ,seq) (op . ,op) (path . ,path) (value . ,value))))

(defun nm-transcript-stream-test--text ()
  (with-current-buffer "*nm:transcript manager*" (nm-test-visible (buffer-string))))

(ert-deftest nm-transcript-follows-a-streaming-reply-with-no-timer ()
  (let* ((nm-state--docs (make-hash-table :test #'equal)) (nm-state--dirty nil) (nm-state--subs nil)
         (nm-view--live nil) (nm-shim--conns (make-hash-table :test #'equal))
         (dir (make-temp-file "nmstream" t)) (sock (expand-file-name "s" dir))
         (state (with-temp-buffer
                  (insert-file-contents (expand-file-name "fixtures/edits.state.json"
                                                          nm-transcript-stream-test--dir))
                  (json-parse-string (buffer-string) :object-type 'hash-table :array-type 'array)))
         (server (make-network-process
                  :name "nm-stream-stub" :server t :family 'local :service sock :noquery t :coding 'utf-8
                  :filter (lambda (_p s) (push s nm-transcript-stream-test--got))
                  :log (lambda (_s c _m) (setq nm-transcript-stream-test--client c)))))
    (set-time-zone-rule "EST5")
    (nm-state-load "roles" '((manager . "Placeholder")))
    (unwind-protect
        (cl-letf (((symbol-function 'get-buffer-window) (lambda (&rest _) t))
                  ((symbol-function 'get-buffer-window-list) (lambda (&rest _) nil)))
          (setq nm-transcript-stream-test--got nil nm-transcript-stream-test--client nil)
          (nm-shim-connect "manager" sock)
          (nm-transcript-stream-test--wait (lambda () (and nm-transcript-stream-test--client
                                                           nm-transcript-stream-test--got)))
          (nm-transcript-stream-test--send `((type . "snapshot") (v . 1) (epoch . "e1") (seq . 0)
                                             (blocks_base . 0) (state . ,state)))
          (nm-transcript-stream-test--wait (lambda () (nm-get "session/manager")))
          (let ((buf (nm-transcript-open "manager")) (n (length (nm-get "session/manager" 'blocks)))
                (timers (length timer-list)) (idle (length timer-idle-list)))
            (should (string-match-p "Done\\.\\'" (nm-transcript-stream-test--text)))
            (nm-transcript-stream-test--delta
             1 "add" "/turns" '((id . "t2") (n . 2) (state . "running") (started . 1794975000.0)
                                (ended . :null) (usage . :null)))
            (nm-transcript-stream-test--delta
             2 "add" "/blocks" '((id . "u9") (turn . "t2") (type . "user") (text . "again") (device . "host")
                                 (state . "closed") (text_fallback . "again")))
            (nm-transcript-stream-test--delta
             3 "add" "/blocks" '((id . "m9:0") (turn . "t2") (type . "text") (text . "") (state . "open")
                                 (text_fallback . "")))
            (nm-transcript-stream-test--wait (lambda () (string-match-p "again" (nm-transcript-stream-test--text))))
            (let ((seq 3))
              (dolist (piece '("Hel" "lo " "**world**"))
                (nm-transcript-stream-test--delta (cl-incf seq) "append" (format "/blocks/%d/text" (1+ n)) piece)
                (nm-transcript-stream-test--wait
                 (lambda () (equal (with-current-buffer buf nm-view-drawn) '("m9:0"))))
                (with-current-buffer buf (setq nm-view-drawn nil))))
            (nm-transcript-stream-test--wait
             (lambda () (string-match-p "Hello world\\'" (nm-transcript-stream-test--text))))
            (should (string-match-p "You  23:10\nagain\n\nPlaceholder  23:10\nHello world\\'"
                                    (nm-transcript-stream-test--text)))
            (should (= timers (length timer-list)))
            (should (= idle (length timer-idle-list)))
            (should (zerop (hash-table-count nm-sched--pending)))
            (kill-buffer buf)))
      (set-time-zone-rule nil)
      (nm-shim-disconnect "manager")
      (delete-process server)
      (delete-directory dir t))))

(provide 'nm-transcript-stream-test)
;;; nm-transcript-stream-test.el ends here
