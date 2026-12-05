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
     (unwind-protect (save-window-excursion ,@body)
       (when (get-buffer "*nm:transcript manager*") (kill-buffer "*nm:transcript manager*")))))

(ert-deftest nm-search-hits-are-one-per-node-oldest-first ()
  (nm-search-test--with
   (let ((hits (nm-search-hits "manager" "NEEDLE")))
     (should (equal (mapcar (lambda (h) (plist-get h :key)) hits) '("u1" "c1" "c2" "a2")))
     (should (equal (mapcar (lambda (h) (plist-get h :who)) hits) '("You" "Bash" "result" "Manager")))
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

;;; nm-search-test.el ends here
