;;; nm-queue-test.el --- the queue's keys run the tracker; DONE TODAY lists today's -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)
(require 'nm-queue)
(require 'nm-test-util)

(defmacro nm-queue-test--with (&rest body)
  "Run BODY in the board of a fresh replica with two queued entries.
`ran' collects the tracker's argument lists, `code' and `out' are what it
answers, `on' puts point on a row and `asked' collects the confirms."
  (declare (indent 0))
  `(let* ((nm-root (make-temp-file "nm-queue" t)) (nm-state--docs (make-hash-table :test #'equal))
          (nm-state--dirty nil) (nm-state--subs nil) (nm-view--live nil) (nm-board-roles nil)
          (nm-source--watches nil) (ran nil) (code 0) (out "") (asked nil) (answer t)
          (nm-queue-runner (lambda (argv done) (push (cdr argv) ran) (funcall done code out))))
     (nm-state-load "queue" '(((id . "7") (title . "First") (repo . "launcher") (agent . "implementer"))
                              ((id . "9") (title . "Second") (repo . "launcher"))))
     (cl-letf (((symbol-function 'y-or-n-p) (lambda (prompt) (push prompt asked) answer)))
       (cl-flet ((on (key) (goto-char (nm-view-pos key))))
         (unwind-protect (with-current-buffer (nm-view-open 'board) ,@body)
           (mapc (lambda (b) (when (buffer-live-p b) (kill-buffer b))) nm-view--live)
           (delete-directory nm-root t))))))

(ert-deftest nm-queue-keys-run-the-tracker-on-a-queued-row ()
  (nm-queue-test--with
    (should (eq (key-binding (kbd "M-k")) #'nm-board-row-key))
    (on "queue/9")
    (dolist (key '("M-k" "M-<up>" "M-j" "M-<down>" "S")) (nm-board-row-key key))
    (should (equal (reverse ran) '(("move" "9" "up") ("move" "9" "up") ("move" "9" "down")
                                   ("move" "9" "down") ("go" "9"))))
    ;; the divider and a key the app does not know are not taken
    (on "queue")
    (should-error (nm-board-row-key "S") :type 'user-error)
    (on "queue/9")
    (should-error (nm-board-row-key "z") :type 'user-error)))

(ert-deftest nm-queue-drop-asks-first ()
  (nm-queue-test--with
    (on "queue/7")
    (setq answer nil)
    (nm-board-row-key "x")
    (should (equal asked '("Drop #7 First? ")))
    (should-not ran)
    (setq answer t)
    (nm-board-row-key "x")
    (should (equal ran '(("state" "7" "drop"))))))

(ert-deftest nm-queue-a-failing-tracker-is-reported ()
  (nm-queue-test--with
    (setq code 2 out "no such entry\n")
    (let (warned)
      (cl-letf (((symbol-function 'display-warning) (lambda (_ text &rest _) (push text warned))))
        (on "queue/7")
        (nm-board-row-key "S"))
      (should (equal warned '("tracker go 7 failed (2): no such entry"))))))

(ert-deftest nm-queue-brief-is-made-from-the-entry-once ()
  (nm-queue-test--with
    (setq out "{\"id\":9,\"body\":\"Do the thing.\\n\"}")
    (on "queue/9")
    (save-window-excursion
      (nm-board-row-key "B")
      (let ((file (nm-queue-brief-file "9")))
        (should (equal (nm-source-text file) "task: 9\n\n# Second\n\nRepo: launcher\n\nDo the thing.\n"))
        ;; the entry had no agent type: it gets the default, then the brief is named
        (should (equal (reverse ran) `(("show" "9") ("set" "9" "AGENT" "implementer")
                                       ("set" "9" "BRIEF" ,file))))
        (should (equal (buffer-file-name) file))
        ;; an existing brief is only opened
        (setq ran nil)
        (with-current-buffer "*nm:board*" (nm-board-row-key "B"))
        (should-not ran)
        (kill-buffer (get-file-buffer file))))))

(defun nm-queue-test--org (today yesterday)
  "A tracker file with entries closed TODAY, YESTERDAY and long ago."
  (concat "* launcher\n"
          "** DONE [#B] Ship it :enhancement:\n   CLOSED: [" today " Fri 10:00]\n"
          "   :PROPERTIES:\n   :ID:       41\n   :END:\n"
          "** NEXT Still queued\n   :PROPERTIES:\n   :ID:       42\n   :END:\n"
          "** DROP Not this\n   CLOSED: [" today " Fri 11:00]\n   :PROPERTIES:\n   :ID:       43\n   :END:\n"
          "* context\n"
          "** DONE Old\n   CLOSED: [2026-01-02 Fri 09:00]\n   :PROPERTIES:\n   :ID:       5\n   :END:\n"
          "** DONE Late\n   CLOSED: [" yesterday " Thu 23:00]\n   :PROPERTIES:\n   :ID:       6\n   :END:\n"))

(ert-deftest nm-queue-done-today-lists-what-closed-today-and-reopens ()
  (nm-queue-test--with
    (let ((today (format-time-string "%Y-%m-%d"))
          (yesterday (format-time-string "%Y-%m-%d" (time-subtract nil 86400)))
          (file (nm-root-file "context/tracker.org")))
      (make-directory (file-name-directory file) t)
      (write-region (nm-queue-test--org today yesterday) nil file nil 'silent)
      (nm-source-read "queue-done")
      (should (equal (mapcar (lambda (e) (alist-get 'id e)) (nm-get "queue-done")) '("41" "43" "6")))
      (with-current-buffer (nm-view-open 'queue-done)
        (should (equal (nm-test-visible (buffer-string))
                       "DONE TODAY (2)\n✓ #41 Ship it  launcher   Reopen \n✗ #43 Not this  launcher   Reopen"))
        (should-error (nm-queue-reopen-at) :type 'user-error)
        (goto-char (nm-view-pos "43"))
        (nm-queue-reopen-at)
        (should (equal ran '(("state" "43" "todo"))))
        (save-window-excursion
          (nm-queue-visit)
          (should (looking-at-p "\\*\\* DROP Not this"))
          (kill-buffer))))))

(ert-deftest nm-queue-a-remote-client-reads-the-served-map-and-changes-nothing ()
  (nm-queue-test--with
    (let ((nm-transport 'remote))
      (nm-state-load "queue" '((queue ("9" (id . "9") (title . "Second") (order . "5"))
                                      ("7" (id . "7") (title . "First") (order . "2"))
                                      ("8" (id . "8") (title . "Last")))))
      (should (equal (mapcar (lambda (e) (alist-get 'id e)) (nm-detail-queue)) '("7" "9" "8")))
      (should (alist-get 'title (nm-queue--entry "9")))
      (should-error (nm-queue--tracker '("go" "9")) :type 'user-error)
      (should-not ran))))

(ert-deftest nm-queue-is-an-app-with-its-source-and-points ()
  (should (assq 'nm-queue nm-apps--table))
  (should (memq 'nm-queue-key nm-board-row-functions))
  (should (assoc "queue-done" nm-source--defs))
  (should (assq 'nm-queue-done nm-keys--rows)))

;;; nm-queue-test.el ends here
