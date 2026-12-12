;;; nm-remote-offline-test.el --- a remote client that starts with the gateway down -*- lexical-binding: t -*-

;; The kept state of a document is loaded, marked stale, while every request
;; to the gateway fails; a message waits in ui/ops; when the gateway answers
;; the snapshot ends the stale mark, the message goes, and the cache follows.

(require 'ert)
(require 'nm-op)
(require 'nm)
(require 'nm-remote)

(defvar nm-remote-offline-test--queue nil "Requests not answered, oldest last.")

(defun nm-remote-offline-test--down (_method _path _body _secs callback)
  "A gateway that cannot be reached: CALLBACK fails at once."
  (funcall callback (cons nil "cannot connect to the gateway")))

(defun nm-remote-offline-test--up (method path body _secs callback)
  "A gateway that answers when the test says: queue the request."
  (push (list method path body callback) nm-remote-offline-test--queue))

(ert-deftest nm-remote-offline-start-from-the-cache ()
  (let* ((nm-state--docs (make-hash-table :test #'equal))
         (nm-state--dirty nil) (nm-state--subs nil)
         (nm-shim--conns (make-hash-table :test #'equal))
         (nm-remote-link--cells (make-hash-table :test #'eq))
         (nm-remote-link-mux nil) (nm-remote-link--chan nil)
         (nm-remote-link--muxed (make-hash-table :test #'eq))
         (nm-op--inflight (make-hash-table :test #'equal))
         (nm-op--watched (make-hash-table :test #'equal))
         (nm-root (make-temp-file "nmoff" t))
         (nm-remote-dir (file-name-as-directory nm-root))
         (nm-remote--cached nil)
         (nm-remote-link-url "https://gw.invalid/neomoon-gateway/")
         (nm-remote-link-key "k") (nm-transport 'remote)
         (nm-remote-link-request-function #'nm-remote-offline-test--down)
         (nm-remote-offline-test--queue nil)
         (file (nm-remote--cache-file "session/m")))
    (cl-letf (((symbol-function 'nm-defer) #'ignore)
              ((symbol-function 'nm-idle) (lambda (fn &rest _) (funcall fn))))
      (unwind-protect
          (progn
            (make-directory (file-name-directory file) t)
            (with-temp-file file (prin1 '((blocks ((text . "kept")))) (current-buffer)))
            (nm-op-restore)
            (nm-remote--cache '("session/m"))
            (nm-shim-connect "m")
            ;; down: the kept state is drawn, stale, with the link down
            (should (equal (nm-get "session/m" 'blocks 0 'text) "kept"))
            (should (nm-remote-stale-p "session/m"))
            (should (eq (nm-get "ui/shim/m" 'state) 'down))
            (should (string-match-p "session/m" (nm-remote--stale-strip)))
            (should (string-match-p "link down" (nm-link-strip)))
            ;; a message waits for the link
            (let ((id (nm-op-say "m" "offline hello")))
              (should (eq (alist-get 'state (car (nm-op-list "m"))) 'pending))
              ;; the gateway comes back
              (setq nm-remote-link-request-function #'nm-remote-offline-test--up)
              (nm-shim-retry "m")
              (delete-directory (file-name-directory file) t)
              (let ((poll (car nm-remote-offline-test--queue)))
                (setq nm-remote-offline-test--queue nil)
                (funcall (nth 3 poll)
                         (cons 200 (cons "{\"type\":\"snapshot\",\"epoch\":\"e1\",\"seq\":1,\"v\":1,\"state\":{\"blocks\":[{\"text\":\"live\"}]}}\n" ""))))
              (should (eq (nm-get "ui/shim/m" 'state) 'live))
              (should-not (nm-remote-stale-p "session/m"))
              (should-not (nm-remote--stale-strip))
              (should (cl-find-if (lambda (r) (and (equal (car r) "POST")
                                                   (string-match-p (regexp-quote id) (nth 2 r))))
                                  nm-remote-offline-test--queue))
              ;; private: it holds transcripts
              (should (= (file-modes file) #o600))
              (should (= (file-modes (file-name-directory file)) #o700))
              ;; the cache holds the owner's state for the next start
              (should (string-match-p "live" (with-temp-buffer
                                               (insert-file-contents file)
                                               (buffer-string))))))
        (nm-shim-disconnect "m")
        (delete-directory nm-root t)))))

;;; nm-remote-offline-test.el ends here
