;;; nm-transport-test.el --- one client, two transports -*- lexical-binding: t -*-

;; The desktop and a remote client are one editor with a transport each
;; (nm-transport.el): the capabilities they give, the app list that starts on
;; both, the reason an app gives where it cannot run, and the table of documents.

(require 'ert)
(require 'nm)
(require 'nm-remote-link)
(require 'nm-settings)

(defmacro nm-transport-test--with (&rest body)
  "Run BODY with a fresh replica and a temporary root, the transport put back after."
  (declare (indent 0))
  `(let ((nm-state--docs (make-hash-table :test #'equal)) (nm-state--dirty nil) (nm-state--subs nil)
         (nm-root (make-temp-file "nmtr" t)) (nm-transport nm-transport)
         (nm-apps nil) (nm-apps-disabled nil) (nm-roles '("r")))
     (unwind-protect (progn ,@body) (delete-directory nm-root t))))

(defun nm-transport-test--start (transport)
  "Start the editor on TRANSPORT with every link stubbed; the links made, in order."
  (let (links)
    (cl-letf (((symbol-function 'nm-shim-connect)
               (lambda (role &optional _socket doc) (push (or doc role) links))))
      (nm-start transport)
      (nm-stop))
    (nreverse links)))

(ert-deftest nm-transport-capabilities ()
  (let ((nm-transport 'local))
    (should (nm-can 'files)) (should (nm-can 'cli)) (should-not (nm-can 'relay))
    (should-not (nm-transport-lacks '(files cli))))
  (let ((nm-transport 'remote))
    (should-not (nm-can 'files)) (should-not (nm-can 'cli)) (should (nm-can 'relay))
    (should (equal (nm-transport-lacks '(cli files)) "needs the owner's CLI"))
    (should (equal (nm-transport-lacks '(files)) "needs host files"))
    (should-not (nm-transport-lacks nil))))

(ert-deftest nm-transport-both-are-registered-and-an-unknown-one-is-refused ()
  (should (functionp (car (alist-get 'local nm-transport--impls))))
  (should (functionp (cdr (alist-get 'remote nm-transport--impls))))
  (let ((nm-transport 'local)) (should-error (nm-transport-use 'carrier-pigeon) :type 'user-error)))

(ert-deftest nm-transport-the-same-app-list-starts-under-both ()
  "Every app of the index is started or named with its reason, on either transport."
  (nm-transport-test--with
    (let (listed)
      (let ((nm-transport 'local))
        (nm-transport-test--start 'local)
        (should (eq nm-transport 'local))
        (should-not nm-apps-unavailable)
        (setq listed (copy-sequence nm-apps-index))
        (should (> (length listed) 5))
        (dolist (app listed) (should (featurep app))))
      (let ((links (nm-transport-test--start 'remote)))
        (should (eq nm-transport 'remote))
        ;; the same index; nothing is lost between started and unavailable
        (should (equal nm-apps-index listed))
        (dolist (app listed)
          (should (or (featurep app) (assq app nm-apps-unavailable))))
        ;; what is left out is what `nm-apps-needs' says, with the reason a user reads
        (should (equal (sort (mapcar #'car nm-apps-unavailable) #'string<)
                       (sort (cl-loop for (app need) in nm-apps-needs
                                      when (and (memq app listed) (not (nm-can need))) collect app)
                             #'string<)))
        (should (equal (cdr (assq 'nm-notes nm-apps-unavailable))
                       "not available remotely: needs host files (writes context/notes.org)"))
        (should (equal (cdr (assq 'nm-queue nm-apps-unavailable))
                       "not available remotely: needs the owner's CLI (moves entries with the tracker CLI)"))
        ;; the replica says so for the settings page, which draws it
        (should (equal (nm-get "ui/apps" 'nm-notes) (cdr (assq 'nm-notes nm-apps-unavailable))))
        (should (string-match-p "not available remotely" (nm-settings--apps-head)))
        ;; and the relayed documents are followed through the transport
        (should (equal links (cons "r" (nm-source-relayed-docs))))))))

(ert-deftest nm-transport-the-table-of-documents ()
  (let ((nm-transport 'local)) (should-not (nm-source-relayed-docs)))
  (let ((nm-transport 'remote))
    (should (equal (nm-source-relayed-docs) '("tasks" "inbox" "queue" "doctor" "look" "resolved" "stage" "role-colours")))
    (should (nm-source-relayed-p "look"))
    (should-not (nm-source-relayed-p "usage")))
  ;; every document says what it is and who makes it
  (dolist (doc nm-source-docs)
    (should (stringp (plist-get (cdr doc) :what)))
    (should (stringp (plist-get (cdr doc) :from)))))

(ert-deftest nm-transport-the-first-snapshot-is-windowed-on-a-slow-link-only ()
  (let ((nm-transport 'local)) (should-not (nm-transport-window)))
  (let ((nm-transport 'remote)) (should (= (nm-transport-window) 3))))

;;; nm-transport-test.el ends here
