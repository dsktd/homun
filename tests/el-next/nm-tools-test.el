;;; nm-tools-test.el --- tool rows and folds -*- lexical-binding: t -*-

(require 'ert)
(require 'nm-tools)
(require 'nm-test-util)

(defun nm-tools-test--row (name input &optional text ok turn ctx)
  "The visible row of a TOOL NAME call with INPUT and, with TEXT, its result."
  (nm-test-visible
   (nm-tools-row `((tool . ,name) (input . ,input))
                 (and text `((text . ,text) (ok . ,(if (eq ok :false) :false t))))
                 (append (list :turn turn) ctx))))

(ert-deftest nm-tools-rows-of-the-known-tools ()
  (should (equal (nm-tools-test--row "Edit" '((file_path . "/w/a.nu") (old_string . "x\ny") (new_string . "z")) "ok")
                 "✎ a.nu  +1 −2 ✓ 1 line"))
  (should (equal (nm-tools-test--row "Write" '((file_path . "/w/n") (content . "a\nb\n")) "done")
                 "✎ n  +2 −0 ✓ 1 line"))
  (should (equal (nm-tools-test--row "Read" '((file_path . "/w/r") (offset . 10) (limit . 5)) "x")
                 "📄 r  lines 10–14 ✓ 1 line"))
  (should (equal (nm-tools-test--row "Grep" '((pattern . "p") (path . "/w")) "a\nb\nc")
                 "🔍 p  in /w  → 3 files ✓ 3 lines"))
  (should (equal (nm-tools-test--row "Grep" '((pattern . "p")) "No matches found")
                 "🔍 p  → 0 files ✓ 1 line"))
  (should (equal (nm-tools-test--row "WebSearch" '((query . "q")) "[{\"title\":\"a\"},{\"title\":\"b\"}]")
                 "🌐 q  → 2 results ✓ 1 line"))
  (should (equal (nm-tools-test--row "Bash" '((command . "ls") (description . "List")) "a\nb")
                 " $ ls   # List ✓ 2 lines")))

(ert-deftest nm-tools-status-tells-running-failed-and-interrupted-apart ()
  (should (equal (nm-tools-test--row "Grep" '((pattern . "p")) "boom" :false) "🔍 p ✗ error"))
  (should (equal (nm-tools-test--row "Grep" '((pattern . "p")) nil nil "interrupted")
                 "🔍 p ⏹ interrupted"))
  (should (equal (nm-tools-test--row "Grep" '((pattern . "p"))) "🔍 p"))
  (should (equal (nm-tools-test--row "Agent" '((description . "d") (subagent_type . "t")))
                 "▶ d · t ⋯ running"))
  (should (equal (nm-tools-test--row "Agent" '((description . "d")) "Async agent launched\nid")
                 "▶ d ⋯ running")))

(ert-deftest nm-tools-send-message-names-the-agent-it-goes-to ()
  (should (equal (nm-tools-test--row "SendMessage" '((to . "a1") (summary . "s")) "sent" nil nil
                                     (list :describe (lambda (to) (and (equal to "a1") "Fix gate"))))
                 "✉ Fix gate · s ✓ delivered"))
  (should (equal (nm-tools-test--row "SendMessage" '((to . "mech"))) "✉ mech queued")))

(ert-deftest nm-tools-generic-row-and-mcp-label ()
  (should (equal (nm-tools-label "mcp__plugin_x_emacs__buffer_get") "emacs buffer_get"))
  (should (equal (nm-tools-test--row "Weird" '((n . 1) (description . "does it")) "r")
                 "⚙ Weird  does it ✓ 1 line")))

(ert-deftest nm-tools-body-shows-input-then-a-cut-result ()
  (let ((body (nm-test-visible
               (nm-tools-body '((tool . "Bash") (input . ((command . "ls"))))
                              `((ok . t) (text . ,(mapconcat #'number-to-string (number-sequence 1 30) "\n")))
                              3))))
    (should (equal body "command: ls\nResult:\n1\n2\n3\n… 27 more lines")))
  (should (string-match-p "no result yet" (nm-tools-body '((tool . "Bash") (input . ((command . "ls")))) nil))))

(provide 'nm-tools-test)
;;; nm-tools-test.el ends here
