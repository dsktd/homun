;;; neomoon-activity-test.el --- ERT for the activity feed -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -L container/emacs/widgetry -l tests/el/neomoon-activity-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'neomoon-activity)

(defun neomoon-activity-test--use (id name input &optional ts)
  `((type . "assistant") (timestamp . ,(or ts "2026-11-29T12:03:04.000Z"))
    (message (content ((type . "tool_use") (id . ,id) (name . ,name) (input ,@input))))))

(defun neomoon-activity-test--result (id result &optional error text)
  `((type . "user") (toolUseResult . ,result)
    (message (content ((type . "tool_result") (tool_use_id . ,id) (is_error . ,(if error t :false))
                       (content . ,(or text "ok")))))))

(defmacro neomoon-activity-test--in-zone (zone &rest body)
  "Run BODY with local time ZONE (a TZ rule such as \"UTC\" or \"EST5\")."
  (declare (indent 1))
  `(let ((old (getenv "TZ")))
     (set-time-zone-rule ,zone)
     (unwind-protect (progn ,@body) (set-time-zone-rule old))))

(ert-deftest neomoon-activity-tools ()
  "Each tool becomes one entry with what the feed shows of it."
  (neomoon-activity-test--in-zone "UTC0"
  (let ((entries
         (neomoon-activity-entries
          (list (neomoon-activity-test--use "1" "Read" '((file_path . "/x/a.el") (offset . 10) (limit . 5)))
                (neomoon-activity-test--result "1" '((file (startLine . 10) (numLines . 5) (content . "l10\nl11"))))
                (neomoon-activity-test--use "2" "Edit" '((file_path . "/x/a.el") (old_string . "a") (new_string . "b\nc")))
                (neomoon-activity-test--result "2" '((structuredPatch ((newStart . 7) (newLines . 2) (lines " ctx" "-a" "+b" "+c")))))
                (neomoon-activity-test--use "3" "Grep" '((pattern . "defun") (path . "/x")))
                (neomoon-activity-test--result "3" nil nil "a.el\nb.el\nc.el")
                (neomoon-activity-test--use "4" "Bash" '((command . "ls -la") (description . "List files")))
                (neomoon-activity-test--result "4" nil t "boom")
                (neomoon-activity-test--use "5" "mcp__plugin_homun_emacs__buffer_get" '((name . "*b*")))
                (neomoon-activity-test--use "6" "WebFetch" '((url . "https://example.org")))
                (neomoon-activity-test--use "7" "Frobnicate" '((thing . "x")))))))
    (should (= (length entries) 7))
    (pcase-let ((`(,read ,edit ,grep ,bash ,mcp ,web ,other) entries))
      (should (equal (list (plist-get read :line) (plist-get read :end) (plist-get read :pline)) '(10 14 10)))
      (should (equal (plist-get read :preview) "l10\nl11"))
      (should (equal (plist-get read :time) "12:03:04"))
      (should (equal (plist-get edit :line) 7))
      (should (equal (plist-get edit :diff) ["-a" "+b" "+c"]))
      (should (equal (plist-get grep :hits) 3))
      (should (string-match-p "defun" (plist-get grep :title)))
      (should (equal (plist-get bash :title) "List files: ls -la"))
      (should (equal (plist-get bash :status) "error"))
      (should (equal (plist-get mcp :status) "running"))
      (should (equal (neomoon-activity--label (plist-get mcp :tool)) "emacs buffer_get"))
      (should (equal (plist-get web :title) "https://example.org"))
      (should (equal (plist-get other :title) "x"))))))

(ert-deftest neomoon-activity-cap ()
  "The state keeps at most `neomoon-activity-max' entries."
  (let ((neomoon-activity-max 3))
    (should (equal (mapcar (lambda (e) (plist-get e :id))
                           (neomoon-activity-entries
                            (mapcar (lambda (i) (neomoon-activity-test--use (number-to-string i) "Bash" '((command . "x"))))
                                    (number-sequence 1 5))))
                   '("3" "4" "5")))))

(ert-deftest neomoon-activity-json-roundtrip ()
  "The phone's entries survive the API's JSON."
  (let* ((e (car (neomoon-activity-entries
                  (list (neomoon-activity-test--use "1" "Edit" '((file_path . "/x/a.el") (old_string . "a") (new_string . "b")))))))
         (back (car (neomoon-activity--from-json
                     (json-serialize (vector (neomoon-activity--json-entry e)))))))
    (should (equal (plist-get back :file) "/x/a.el"))
    (should (equal (plist-get back :diff) ["-a" "+b"]))
    (should (null (plist-get back :line)))))

(defmacro neomoon-activity-test--with-file (var &rest body)
  (declare (indent 1))
  `(let ((,var (make-temp-file "activity" nil ".jsonl")))
     (unwind-protect (progn ,@body)
       (when (get-buffer neomoon-activity-buffer) (kill-buffer neomoon-activity-buffer))
       (when (get-buffer neomoon-activity-preview-buffer) (kill-buffer neomoon-activity-preview-buffer))
       (delete-file ,var))))

(defun neomoon-activity-test--append (file &rest records)
  (let ((coding-system-for-write 'utf-8-unix))
    (write-region (mapconcat (lambda (r) (concat (json-encode r) "\n")) records "") nil file t 'quiet)))

(ert-deftest neomoon-activity-feed-appends ()
  "The feed reads only new whole lines, updates an entry in place and previews its file."
  (neomoon-activity-test--with-file file
    (let ((src (make-temp-file "src" nil ".txt" (mapconcat #'number-to-string (number-sequence 1 50) "\n"))))
      (unwind-protect
          (progn
            (neomoon-activity-test--append file (neomoon-activity-test--use "1" "Read" `((file_path . ,src) (offset . 20) (limit . 3))))
            (with-current-buffer (get-buffer-create neomoon-activity-buffer)
              (neomoon-activity-mode)
              (neomoon-activity--follow (list :name "test" :file file))
              (should (string-match-p "lines 20–22" (buffer-string)))
              ;; Half a line waits
              (write-region "{\"type\":" nil file t 'quiet)
              (neomoon-activity--read (current-buffer))
              (should (= (count-lines (point-min) (point-max)) 2)) ; header and entry
              (write-region "\"x\"}\n" nil file t 'quiet)
              (neomoon-activity-test--append file (neomoon-activity-test--result "1" nil t "nope"))
              (neomoon-activity--read (current-buffer))
              (should (= (count-lines (point-min) (point-max)) 3)) ; and its error line
              (should (string-match-p "✗" (buffer-string)))
              (goto-char (point-min)) (forward-line 1)
              (should (equal (plist-get (neomoon-activity--entry) :line) 20)))
            (with-current-buffer neomoon-activity-preview-buffer
              (should (string-match-p "^20$" (buffer-string)))
              (should (equal (buffer-substring (line-beginning-position) (line-end-position)) "20"))))
        (delete-file src)))))

(ert-deftest neomoon-activity-refetch-keeps-unchanged-entries ()
  "A refetch (the phone, on each glance) leaves an entry that did not change where it
is, markers and all; the finished one is redrawn, a new one added, a dropped one goes."
  (let* ((a (list :id "a" :tool "Read" :title "a.el" :time "12:00:00" :status "ok"))
         (b (list :id "b" :tool "Bash" :title "make" :time "12:00:01" :status "running"))
         (c (list :id "c" :tool "Grep" :title "foo" :time "12:00:02" :status "ok"))
         (answer nil)
         (neomoon-activity-preview-follows nil))
    (cl-letf (((symbol-function 'neomoon-activity--remote-p) (lambda () t))
              ((symbol-function 'claude-remote-act)
               (lambda (_kind _id _args done) (funcall done (list :ok t :reply answer))))
              ((symbol-function 'claude-remote-home-api-body) #'identity)
              ((symbol-function 'neomoon-activity--from-json) (lambda (entries) (copy-tree entries))))
      (unwind-protect
          (with-current-buffer (get-buffer-create neomoon-activity-buffer)
            (neomoon-activity-mode)
            (setq answer (list a b))
            (neomoon-activity--follow (list :name "bg" :agent "abc12345"))
            (should (= (count-lines (point-min) (point-max)) 3))
            (goto-char (point-min)) (search-forward "a.el")
            (let ((in-a (copy-marker (point))) (at (point)))
              (setq answer (list a (plist-put (copy-sequence b) :status "error") c))
              (neomoon-activity--fetch (current-buffer))
              (should (= in-a at))
              (should (equal (plist-get (get-text-property in-a 'neomoon-activity) :id) "a"))
              (should (string-match-p "✗.*make\n.*Grep" (buffer-string)))
              (should (= (count-lines (point-min) (point-max)) 4))
              ;; The oldest left the agent's window of entries: its line goes, the rest stay
              (goto-char (point-min)) (search-forward "foo")
              (let ((in-c (copy-marker (point))))
                (setq answer (list (plist-put (copy-sequence b) :status "error") c))
                (neomoon-activity--fetch (current-buffer))
                (should-not (string-match-p "a\\.el" (buffer-string)))
                (should (equal (plist-get (get-text-property in-c 'neomoon-activity) :id) "c"))
                (should (looking-back "foo" (line-beginning-position)))
                (should (= in-c (point))))))
        (remove-hook 'claude-remote-record-functions #'neomoon-activity--on-record)
        (kill-buffer neomoon-activity-buffer)))))

(ert-deftest neomoon-activity-preview-from-transcript ()
  "Without the file (the phone), the preview shows the text the transcript carries."
  (let ((e (list :file "/nonexistent/f.el" :line 5 :pline 5 :end 5 :preview "five\nsix")))
    (unwind-protect
        (with-current-buffer (neomoon-activity--preview e)
          (should (string-prefix-p "five" (buffer-string)))
          (should (equal (buffer-substring (line-beginning-position) (line-end-position)) "five")))
      (kill-buffer neomoon-activity-preview-buffer))))

(require 'widgetry-activity)

(ert-deftest widgetry-activity-blink-keeps-text ()
  "A blink tick changes faces only: text and display of the wait never change."
  (with-temp-buffer
    (insert (widgetry-activity-latest '((:kind wait :pending t))))
    (let ((text (buffer-string)) (cols (string-width (buffer-string))))
      (setq widgetry-activity--blink t)
      (dotimes (_ 3)
        (cl-letf (((symbol-function 'get-buffer-window) (lambda (&rest _) t)))
          (should (widgetry-activity--blink-tick (current-buffer))))
        (should (equal (buffer-string) text))
        (should (= (string-width (buffer-string)) cols))
        (should-not (seq-some (lambda (o) (overlay-get o 'display))
                              (overlays-in (point-min) (point-max))))))))

(ert-deftest neomoon-activity-follows-the-board-selection ()
  "A new board selection retargets the feed once; the same one costs nothing; no
feed, no work."
  (let ((follows nil))
    (unwind-protect
        (cl-letf (((symbol-function 'neomoon-activity--remote-p) #'ignore) ; not the phone, which claude-remote-test loads
                  ((symbol-function 'neomoon-activity--follow)
                   (lambda (target) (push target follows) (setq neomoon-activity--target target))))
          (neomoon-activity--on-select '(:transcript "/x/a.jsonl" :desc "a"))
          (should-not follows)               ; no feed yet
          (neomoon-activity-buffer-get '(:name "main" :file "/x/main.jsonl"))
          (setq follows nil)
          (neomoon-activity--on-select '(:transcript "/x/a.jsonl" :desc "a"))
          (neomoon-activity--on-select '(:transcript "/x/a.jsonl" :desc "a"))
          (should (equal follows '((:name "a" :file "/x/a.jsonl"))))
          (neomoon-activity--on-select '(:transcript "/x/b.jsonl" :desc "b"))
          (should (equal (car follows) '(:name "b" :file "/x/b.jsonl")))
          ;; a row with nothing to follow leaves the feed where it is
          (neomoon-activity--on-select '(:desc "none"))
          (should (= (length follows) 2)))
      (when (get-buffer neomoon-activity-buffer) (kill-buffer neomoon-activity-buffer)))))

(ert-deftest neomoon-activity-rows-align ()
  "Every row's tool column starts at the same column."
  (let (cols)
    (dolist (e (list (list :id "1" :tool "Edit" :title "a.el" :time "12:00:00"
                           :status "error" :diff ["-a" "+b"])
                     (list :id "2" :tool "Read" :title "b.el" :time "12:00:01"
                           :status "running")
                     (list :id "3" :tool "Bash" :title "ls" :time "12:00:02"
                           :status "ok")))
      (let ((row (substring-no-properties (neomoon-activity--row e))))
        (push (string-match (plist-get e :tool) row) cols)))
    (should (equal cols '(9 9 9)))))

(ert-deftest neomoon-activity-same-tool-use-id-is-one-row ()
  "A tool_use seen twice (a replayed record, with or without a timestamp) is one entry."
  (let* ((state (neomoon-activity-state))
         (use (neomoon-activity-test--use "t1" "Write" '((file_path . "/x/a.md") (content . "a"))))
         (bare (neomoon-activity-test--use "t1" "Write" '((file_path . "/x/a.md") (content . "a")) "")))
    (neomoon-activity-step state use)
    (neomoon-activity-step state (neomoon-activity-test--result "t1" nil))
    (neomoon-activity-step state bare)
    (should (= 1 (length (car state))))
    (should (string-match-p "\\`[0-9][0-9]:[0-9][0-9]:04\\'" (plist-get (car (car state)) :time)))))

(ert-deftest neomoon-activity-row-shows-the-file-name-and-hints-the-path ()
  (let* ((state (neomoon-activity-state))
         (e (car (neomoon-activity-step
                  state (neomoon-activity-test--use "t2" "Read" '((file_path . "/deep/dir/notes.md")))))))
    (let ((row (neomoon-activity--row e)))
      (should (string-match-p "notes\\.md" row))
      (should-not (string-match-p "/deep/dir" row))
      (should (equal "/deep/dir/notes.md" (get-text-property 0 'help-echo row))))))

;;;; The redesigned feed: a fixture transcript of two turns

(defconst neomoon-activity-test--fixture
  (expand-file-name "activity-fixture.jsonl" (file-name-directory (or load-file-name buffer-file-name))))

(defun neomoon-activity-test--fixture-state ()
  (let ((state (neomoon-activity-state)))
    (dolist (r (neomoon-activity-parse-lines
                (with-temp-buffer (insert-file-contents neomoon-activity-test--fixture) (buffer-string))))
      (neomoon-activity-step state r))
    state))

(defun neomoon-activity-test--render (&optional width)
  "The feed buffer's text after following the fixture, at WIDTH columns."
  (let ((neomoon-activity-wrap-width (or width neomoon-activity-wrap-width 60)))
    (with-current-buffer (get-buffer-create neomoon-activity-buffer)
      (neomoon-activity-mode)
      (setq neomoon-activity--state (neomoon-activity-test--fixture-state))
      (let ((neomoon-activity-preview-follows nil)) (neomoon-activity--draw nil))
      (substring-no-properties (buffer-string)))))

(ert-deftest neomoon-activity-tick-formats-only-changed-entries ()
  "A second's tick formats the running entry again; a settled one keeps its text."
  (neomoon-activity-test--in-zone "UTC0"
    (unwind-protect
        (progn
          (neomoon-activity-test--render)
          (with-current-buffer neomoon-activity-buffer
            (let ((formatted nil) (real (symbol-function 'neomoon-activity--format)))
              (cl-letf (((symbol-function 'neomoon-activity--format)
                         (lambda (e &rest args)
                           (push (plist-get e :status) formatted)
                           (apply real e args)))
                        ((symbol-function 'float-time) (let ((f (symbol-function 'float-time)))
                                                          (lambda (&rest a) (+ 2 (apply f a))))))
                (neomoon-activity--draw nil))
              (should formatted)
              (should (equal (delete-dups formatted) '("running"))))))
      (when (get-buffer neomoon-activity-buffer) (kill-buffer neomoon-activity-buffer)))))

(ert-deftest neomoon-activity-durations-come-from-the-timestamps ()
  "A duration is the result's timestamp minus the tool_use's."
  (let ((es (reverse (car (neomoon-activity-test--fixture-state)))))
    (should (< (abs (- (plist-get (nth 0 es) :dur) 0.4)) 0.001))
    (should (< (abs (- (plist-get (nth 1 es) :dur) 0.1)) 0.001))
    (should (null (plist-get (nth 2 es) :dur)))
    (should (equal (neomoon-activity--duration 0.4) "0.4s"))
    (should (equal (neomoon-activity--duration 14.2) "14s"))
    (should (equal (neomoon-activity--duration 72) "1m 12s"))))

(ert-deftest neomoon-activity-turns-group-the-entries ()
  "A user prompt starts a turn; its entries carry the turn and its first words."
  (let ((es (reverse (car (neomoon-activity-test--fixture-state)))))
    (should (equal (mapcar (lambda (e) (plist-get e :turn)) es) '(1 1 2)))
    (should (equal (plist-get (car es) :tlabel) "Check which R1 commits reached main please"))
    (should (equal (plist-get (nth 2 es) :tlabel) "Now run the flanks tests"))))

(ert-deftest neomoon-activity-times-are-local ()
  "The header and entry times are in the local zone, not UTC."
  (neomoon-activity-test--in-zone "EST5"
    (should (equal (plist-get (car (neomoon-activity-entries
                                    (list (neomoon-activity-test--use "1" "Bash" '((command . "x"))))))
                              :time)
                   "07:03:04"))
    (let ((text (neomoon-activity-test--render 70)))
      (should (string-match-p "^── 18:52 · Check which" text))
      (should (string-match-p "^── 19:10 · Now run the flanks" text)))))

(ert-deftest neomoon-activity-feed-layout ()
  "Turns have headers, older ones fold, the status and duration sit in one column,
and a long command wraps in full."
  (neomoon-activity-test--in-zone "UTC0"
    (unwind-protect
        (let* ((neomoon-activity-wrap-width 60) (text (neomoon-activity-test--render)))
          ;; the older turn is folded to its header, with its count and time
          (should (string-match-p "^── 23:52 · Check which.*2 tools · 2\\.1s$" text))
          (should-not (string-match-p "merge-base" text))
          ;; the newest turn is open, running: a spinner, no ✓
          (should (string-match-p "^── 00:10 · Now run the flanks tests.*1 tool · .+$" text))
          (should (string-match-p "^ [⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏]  \\(?:[0-9a-z]+ \\)?[0-9a-z]+ +Run the flanks tests$" text))
          (should (string-match-p "^ +\\$ make test$" text))
          ;; open the older turn: the column, the full wrapped command and the output line
          (with-current-buffer neomoon-activity-buffer
            (goto-char (point-min))
            (neomoon-activity-toggle)
            (setq text (substring-no-properties (buffer-string))))
          (should (string-match-p "^ ✓  0\\.4s +Check which R1 commits reached main$" text))
          (should (string-match-p "^ ✗  0\\.1s +" text))
          (should-not (string-match-p "…\\(\n\\| \\)" (replace-regexp-in-string "→ [^\n]*" "" text)))
          (should (string-match-p "^ +\\$ for c in 1b161ccd 70d1f159" text))
          (should (string-match-p "merge-base --is-ancestor \\$c main" text))
          (should (string-match-p "→ 1b161ccd no (3 lines)" text))
          (should (string-match-p "→ invalid: only faces" text))
          ;; no line is wider than the width plus the column
          (dolist (l (split-string text "\n"))
            (unless (string-prefix-p "──" l) (should (<= (string-width l) 60)))))
      (when (get-buffer neomoon-activity-buffer) (kill-buffer neomoon-activity-buffer)))))

(ert-deftest neomoon-activity-wrap-keeps-everything ()
  "Wrapping breaks at spaces and never cuts or elides."
  (let* ((cmd "aaa bbb ccc ddd eee fff ggg hhh iii jjj kkk lll mmm nnn ooo ppp")
         (lines (neomoon-activity--wrap cmd 20)))
    (should (> (length lines) 3))
    (should (equal (split-string (string-join lines " ")) (split-string cmd)))
    (dolist (l lines) (should (<= (string-width l) 20)))
    (should-not (seq-some (lambda (l) (string-search "…" l)) lines))
    (should (equal (neomoon-activity--wrap "  indented\nsecond" 40) '("  indented" "second")))))

(ert-deftest neomoon-activity-output-buffer-has-the-whole-output ()
  "RET opens the full command and output in a buffer of its own."
  (unwind-protect
      (progn
        (neomoon-activity-test--render 60)
        (with-current-buffer neomoon-activity-buffer
          (let ((neomoon-activity--folds (make-hash-table :test #'equal)))
            (puthash '(turn 1) 'open neomoon-activity--folds)
            (neomoon-activity--draw nil)
            (goto-char (point-min)) (search-forward "Check which R1 commits reached main\n")
            (cl-letf (((symbol-function 'pop-to-buffer) #'set-buffer))
              (neomoon-activity-open-output))))
        (with-current-buffer neomoon-activity-output-buffer
          (should (string-match-p "git merge-base --is-ancestor \\$c main && echo" (buffer-string)))
          (should (string-match-p "6ab5f8ab yes" (buffer-string)))))
    (dolist (b (list neomoon-activity-buffer neomoon-activity-output-buffer))
      (when (get-buffer b) (kill-buffer b)))))

(ert-deftest neomoon-activity-all-merges-and-tags ()
  "Each transcript is read on its own, and the merged feed is chronological, tagged and capped."
  (let* ((dir (make-temp-file "act-all" t))
         (a (expand-file-name "a.jsonl" dir)) (b (expand-file-name "b.jsonl" dir))
         (write (lambda (file &rest lines)
                  (with-temp-file file
                    (dolist (l lines) (insert (json-serialize l :null-object nil) "\n"))))))
    (unwind-protect
        (progn
          (funcall write a
                   '(:type "assistant" :timestamp "2026-11-29T12:00:01.000Z"
                     :message (:content [(:type "tool_use" :id "a1" :name "Bash" :input (:command "x"))]))
                   '(:type "assistant" :timestamp "2026-11-29T12:00:05.000Z"
                     :message (:content [(:type "tool_use" :id "a2" :name "Bash" :input (:command "z"))])))
          (funcall write b
                   '(:type "assistant" :timestamp "2026-11-29T12:00:03.000Z"
                     :message (:content [(:type "tool_use" :id "b1" :name "Bash" :input (:command "y"))])))
          (with-temp-buffer
            (neomoon-activity-mode)
            (setq neomoon-activity--target (neomoon-activity--all-target)
                  neomoon-activity--state (neomoon-activity-state))
            (cl-letf (((symbol-function 'neomoon-activity--draw) #'ignore))
              (dolist (f (list (cons a '(:name "Bolt" :emoji "B")) (cons b '(:name "Sub"))))
                (push (list :file (car f) :offset 0 :watch nil :state (neomoon-activity-state) :tag (cdr f))
                      neomoon-activity--sources)
                (neomoon-activity--source-read (current-buffer) (car f))))
            (let ((es (reverse (car neomoon-activity--state))))
              (should (equal (mapcar (lambda (e) (plist-get e :id)) es) '("a1" "b1" "a2")))
              (should (equal (mapcar (lambda (e) (plist-get e :agent)) es) '("Bolt" "Sub" "Bolt"))))
            (should (string-match-p "Sub" (neomoon-activity--tagged (cadr (reverse (car neomoon-activity--state))) "x\ny\n")))
            (should (= 2 (length (neomoon-activity--merge (mapcar (lambda (s) (plist-get s :state)) neomoon-activity--sources) 2))))))
      (delete-directory dir t))))

(ert-deftest neomoon-activity-merge-keeps-one-entry-per-tool-use-id ()
  "A tool-use id replayed by a resumed transcript is one node, not a duplicate key."
  (let ((states (list (cons (list (list :id "x" :ts 3) (list :id "y" :ts 2)) nil)
                      (cons (list (list :id "x" :ts 1) (list :id nil :ts 0)) nil))))
    (should (equal (mapcar (lambda (e) (plist-get e :id))
                           (neomoon-activity--merge states 10))
                   '("x" "y" nil)))))

(ert-deftest neomoon-activity-focus-all-follows ()
  "The focus value `all' follows the merged feed and the next default is merged too."
  (let (got (neomoon-activity--focus-all nil))
    (unwind-protect
        (cl-letf (((symbol-function 'neomoon-activity-buffer-get) (lambda (target) (setq got target))))
          (get-buffer-create neomoon-activity-buffer)
          (neomoon-activity--on-focus 'all)
          (should (plist-get got :all))
          (should neomoon-activity--focus-all)
          (neomoon-activity--on-focus nil)
          (should-not neomoon-activity--focus-all))
      (kill-buffer neomoon-activity-buffer))))

;;; neomoon-activity-test.el ends here
