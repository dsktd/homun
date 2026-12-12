;;; nm-search-test.el --- search of a session's blocks, and the jump to a hit -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)
(require 'nm-search)

(defconst nm-search-test--doc
  '((session (id . "s"))
    (turns ((id . "t1") (started . 1794973880.0)) ((id . "t2") (started . 1794973940.0)))
    (blocks ((id . "u1") (turn . "t1") (type . "user") (text . "Please find the Needle in here"))
            ((id . "a1") (turn . "t1") (type . "text") (text . "Looking."))
            ((id . "c1") (turn . "t1") (type . "tool_use") (tool . "Bash") (use_id . "x1")
             (input (command . "grep -r needle .")))
            ((id . "r1") (turn . "t1") (type . "tool_result") (tool_use . "x1") (text . "a.el: the needle\n"))
            ((id . "c2") (turn . "t1") (type . "tool_use") (tool . "Read") (use_id . "x2")
             (input (file_path . "/w/b.el")))
            ((id . "r2") (turn . "t1") (type . "tool_result") (tool_use . "x2") (text . "one\ntwo needle\n"))
            ((id . "s1") (turn . "t1") (type . "text") (agent . "ag") (text . "subagent needle"))
            ((id . "u2") (turn . "t2") (type . "user") (text . "thanks"))
            ((id . "a2") (turn . "t2") (type . "text") (text . "Found the needle twice."))))
  "A session: the word needle in a prompt, a call, two results and a reply.")

(defmacro nm-search-test--with (&rest body)
  "Run BODY on a fresh replica holding the session of role manager."
  `(let ((nm-state--docs (make-hash-table :test #'equal)) (nm-state--dirty nil)
         (nm-state--subs nil) (nm-view--live nil))
     (nm-state-load "session/manager" nm-search-test--doc)
     (nm-state-load "roles" '((manager . "Placeholder")))
     (unwind-protect (save-window-excursion ,@body)
       (when (get-buffer "*nm:transcript manager*") (kill-buffer "*nm:transcript manager*")))))

(ert-deftest nm-search-hits-are-one-per-node-oldest-first ()
  (nm-search-test--with
   (let ((hits (nm-search-hits "manager" "NEEDLE")))
     (should (equal (mapcar (lambda (h) (plist-get h :key)) hits) '("u1" "c1" "c2" "a2")))
     (should (equal (mapcar (lambda (h) (plist-get h :who)) hits) '("You" "Bash" "result" "Placeholder")))
     (should (equal (mapcar (lambda (h) (plist-get h :fold)) hits) '(nil "c1" "c2" nil)))
     (should (equal (mapcar (lambda (h) (plist-get h :after)) hits) '(8 6 3 0)))
     (should (equal (plist-get (car hits) :time) 1794973880.0))
     (should (equal (substring-no-properties (plist-get (car hits) :snippet))
                    "Please find the Needle in here")))
   (should-not (nm-search-hits "manager" "absent"))
   (should-not (nm-search-hits "manager" ""))))

(ert-deftest nm-search-snippet-is-one-line-around-the-match ()
  (should (equal (substring-no-properties
                  (nm-search--snippet (concat (make-string 40 ?a) "\nXY\n" (make-string 80 ?b)) "xy"))
                 (concat "…" (make-string 29 ?a) " XY " (make-string 49 ?b))))
  (should-not (nm-search--snippet "abc" "z")))

(ert-deftest nm-search-show-draws-back-to-the-hit-and-puts-point-on-it ()
  (nm-search-test--with
   (let ((nm-transcript-viewport 2))
     (nm-search-show "manager" (car (nm-search-hits "manager" "needle")) "needle")
     (should (equal (buffer-name) "*nm:transcript manager*"))
     (should (equal (nm-view-key-at) "u1"))
     (should (looking-at "Needle in here")))))

(ert-deftest nm-search-show-opens-the-tool-row-that-holds-the-hit ()
  (nm-search-test--with
   (nm-search-show "manager" (nth 2 (nm-search-hits "manager" "needle")) "needle")
   (should (alist-get 'c2 (nm-get "ui/folds")))
   (should (equal (nm-view-key-at) "c2"))
   (should (looking-at "needle"))
   (should (string-match-p "two \\'" (buffer-substring (pos-bol) (point))))))

(ert-deftest nm-search-one-hit-is-shown-at-once-and-many-are-offered-in-order ()
  (nm-search-test--with
   (let (offered)
     (cl-letf (((symbol-function 'completing-read)
                (lambda (_prompt table &rest _)
                  (setq offered (all-completions "" table))
                  (nth 3 offered))))
       (nm-search "thanks")
       (should-not offered)
       (should (equal (nm-view-key-at) "u2"))
       (nm-search "needle")
       (should (= (length offered) 4))
       (should (string-match-p "\\`  1  [0-9:]+  You " (car offered)))
       (should (equal (nm-view-key-at) "a2"))
       (should (string-match-p "No match" (nm-search "absent")))))))

(ert-deftest nm-search-s-is-a-key-of-the-transcript ()
  (should (eq (keymap-lookup (nm-view-keymap 'transcript) "s") #'nm-search)))

;;; Past sessions: the owner's list, asked for through a stub of its socket

(require 'nm-test-stub)

(defconst nm-search-test--sessions
  (concat "{\"sessions\":{"
          "\"aaaaaaaa-1\":{\"id\":\"aaaaaaaa-1\",\"started\":1794000000,\"ended\":1794000600,"
          "\"bytes\":2097152,\"title\":\"Fix the login timeout\",\"current\":false},"
          "\"bbbbbbbb-2\":{\"id\":\"bbbbbbbb-2\",\"started\":1794100000,\"ended\":1794100600,"
          "\"bytes\":1024,\"title\":\"\",\"current\":true}}}")
  "The sessions document of a role with one past session and the current one.")

(defmacro nm-search-test--with-owner (&rest body)
  "Run BODY with a stub owner serving the sessions of role r, in UTC."
  (declare (indent 0))
  `(nm-stub-with
     (setq nm-stub-answer
           (lambda (msg)
             (when (equal (alist-get 'op msg) "hello")
               (nm-stub-say (nm-stub-snap (nm-stub-wire nm-search-test--sessions) 0)))))
     (set-time-zone-rule t)
     (unwind-protect
         (cl-letf (((symbol-function 'nm-sessions-socket) (lambda (_) sock))
                   ((symbol-function 'nm-search--role) (lambda () "r")))
           ,@body)
       (set-time-zone-rule nil))))

(ert-deftest nm-search-sessions-are-fetched-listed-newest-first-and-not-followed ()
  (nm-search-test--with-owner
    (nm-search-sessions-fetch "r")
    (should-not (gethash "sessions/r" nm-shim--conns))
    (should-not (nm-get "ui/shim/sessions/r"))
    (let ((hits (nm-search-sessions-hits "r" "")))
      (should (equal (mapcar #'car hits)
                     '("2026-11-08 01:16     0.0 MB  (current) (no words of yours)  bbbbbbbb"
                       "2026-11-06 21:30     2.0 MB  Fix the login timeout  aaaaaaaa"))))
    (should (equal (mapcar (lambda (h) (alist-get 'id (cdr h))) (nm-search-sessions-hits "r" "LOGIN"))
                   '("aaaaaaaa-1")))
    (should (= (length (nm-search-sessions-hits "r" "2026-11-0")) 2))
    (should (= (length (nm-search-sessions-hits "r" "2026-11-06")) 1))
    (should (equal (mapcar (lambda (h) (alist-get 'id (cdr h))) (nm-search-sessions-hits "r" "bbbbbbbb-2"))
                   '("bbbbbbbb-2")))
    (should-not (nm-search-sessions-hits "r" "absent"))))

(ert-deftest nm-search-sessions-copies-the-id-of-the-one-chosen ()
  (nm-search-test--with-owner
    (let ((kill-ring nil) offered)
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_prompt table &rest _)
                   (setq offered (all-completions "" table))
                   (cadr offered))))
        (should (string-match-p "id copied" (nm-search-sessions "login")))
        (should-not offered)
        (should (equal (car kill-ring) "aaaaaaaa-1"))
        (nm-search-sessions "")
        (should (= (length offered) 2))
        (should (equal (car kill-ring) "aaaaaaaa-1"))
        (should (string-match-p "No past session" (nm-search-sessions "absent")))))))

(ert-deftest nm-search-sessions-say-why-there-is-no-list ()
  (nm-search-test--with-owner
    (cl-letf (((symbol-function 'nm-sessions-socket) (lambda (_) (concat sock ".none"))))
      (should (string-match-p "serves no list"
                              (cadr (should-error (nm-search-sessions-fetch "r") :type 'user-error)))))
    (let ((nm-transport 'remote))
      (should (string-match-p "not available remotely"
                              (cadr (should-error (nm-search-sessions-fetch "r") :type 'user-error)))))
    (setq nm-stub-answer nil)
    (should (string-match-p "did not answer"
                            (cadr (should-error (nm-search-sessions-fetch "r") :type 'user-error))))
    (should-not (gethash "sessions/r" nm-shim--conns))))

(ert-deftest nm-search-S-is-a-key-of-the-transcript ()
  (should (eq (keymap-lookup (nm-view-keymap 'transcript) "S") #'nm-search-sessions)))

;;; nm-search-test.el ends here
