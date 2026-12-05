;;; neomoon-work-test.el --- ERT for the stage's Work page -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -l tests/el/neomoon-work-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'neomoon-app-repair-context) ; before the page: its c key is added when the page loads
(require 'neomoon-app-progress)
(require 'neomoon-app-agenda)
(require 'neomoon-work)
(require 'neomoon-progress-timeline)

(defconst neomoon-work-test-groups
  '((:id homun :name "Homun" :keys ("homun" "emacs") :repos ("homun"))
    (:id yakin :name "yakin" :keys ("yakin"))))

(defun neomoon-work-test-parse (text fn)
  (with-temp-buffer (insert text) (goto-char (point-min)) (funcall fn)))

(ert-deftest neomoon-work-group-of ()
  (should (eq (neomoon-work-group-of '("x" "emacs") neomoon-work-test-groups) 'homun))
  (should (eq (neomoon-work-group-of (neomoon-work-words "Fix YAKIN pairing") neomoon-work-test-groups) 'yakin))
  (should (eq (neomoon-work-group-of '("nope") neomoon-work-test-groups) 'other)))

(ert-deftest neomoon-work-ticks-only-while-shown ()
  "The page's 1 s timer runs while a window shows the page, ends by itself once
none does, starts again when one shows it, and ends with the buffer."
  (let* ((dir (make-temp-file "neomoon-work" t))
         (neomoon-work-tracker-file (expand-file-name "tracker.org" dir))
         (neomoon-work-groups-file (expand-file-name "groups.eld" dir))
         (before (copy-sequence timer-list)))
    ;; The scheduler skips a tick while the user is busy; a redisplay here counts as input.
    (cl-letf (((symbol-function 'neomoon-sched-user-busy-p) #'ignore))
    (cl-flet ((ticking ()
                (seq-filter (lambda (tm) (and (equal (timer--repeat-delay tm) 1) (not (memq tm before))))
                            timer-list)))
      (unwind-protect
          (with-current-buffer (neomoon-work-page)
            (save-window-excursion
              (set-window-buffer nil (current-buffer))
              (mapc #'timer-event-handler (ticking))
              (should (= (length (ticking)) 1)))
            (mapc #'timer-event-handler (ticking)) ; a second passes with the page hidden
            (should-not (ticking))
            (save-window-excursion
              (set-window-buffer nil (current-buffer))
              (run-hook-with-args 'window-buffer-change-functions (selected-window))
              (should (= (length (ticking)) 1))))
        (when (get-buffer neomoon-work-buffer) (kill-buffer neomoon-work-buffer))
        (delete-directory dir t))
      (should-not (ticking))))))

(ert-deftest neomoon-work-errors-fold-by-default-when-long ()
  (let ((neomoon-work--folds nil)
        (long (list :id 'errors :name "Errors (5)" :open 0 :done 0 :errors '("a" "b" "c" "d" "e")))
        (short (list :id 'errors :name "Errors (2)" :open 0 :done 0 :errors '("a" "b"))))
    (should-not (neomoon-work--open-p '(group errors) long))
    (should (neomoon-work--open-p '(group errors) short))
    (should-not (string-match-p "!" (with-temp-buffer (neomoon-work--print (list long 800 0)) (buffer-string))))
    (let ((neomoon-work--folds '(((group errors) . t))))
      (should (string-match-p "!" (with-temp-buffer (neomoon-work--print (list long 800 0)) (buffer-string)))))))

(ert-deftest neomoon-work-fold-all-closes-sections ()
  (let ((neomoon-work--folds nil))
    (cl-letf (((symbol-function 'neomoon-work--keys-in-buffer) (lambda () '((group errors) (queue g))))
              ((symbol-function 'neomoon-work-draw) #'ignore))
      (neomoon-work-fold-all)
      (should (eq (alist-get '(group errors) neomoon-work--folds nil nil #'equal) 'closed)))))

(ert-deftest neomoon-work-parse-tracker ()
  (should (equal (neomoon-work-test-parse
                  "* yakin\n** TODO [#B] Pair pads :later:hw:\n   :PROPERTIES:\n** DONE Old\n* homun\n*** DOING Stage\nbody\n"
                  #'neomoon-work-parse-tracker)
                 '((:state todo :title "Pair pads" :keys ("yakin" "later" "hw"))
                   (:state done :title "Old" :keys ("yakin"))
                   (:state doing :title "Stage" :keys ("homun"))))))

(ert-deftest neomoon-work-parse-queue ()
  (let ((neomoon-work-queue-keys '("homun")))
    (should (equal (neomoon-work-test-parse
                    "{\"title\":\"a\",\"status\":\"queued\"}\n{\"title\":\"b\",\"status\":\"done\"}\nbroken\n"
                    #'neomoon-work-parse-queue)
                   '((:state queued :title "a" :keys ("homun"))
                     (:state bad :title "broken" :keys ("homun")))))))

(ert-deftest neomoon-work-parse-log ()
  (should (equal (neomoon-work-test-parse "1700000000\tstage: work\n1600000000\tx\ty\n" #'neomoon-work-parse-log)
                 '((:ts 1700000000 :subject "stage: work") (:ts 1600000000 :subject "x\ty")))))

(ert-deftest neomoon-work-assemble ()
  (let* ((out (neomoon-work-assemble
               neomoon-work-test-groups
               (list :agents (list (list :title "yakin fix" :keys '("yakin" "fix")))
                     :queue (list :error "queue: gone")
                     :tracker (list (list :state 'done :keys '("homun"))
                                    (list :state 'todo :title "t" :keys '("homun"))
                                    (list :state 'doing :title "d" :keys '("emacs"))
                                    (list :state 'drop :keys '("homun")))
                     :commits (list (cons "homun" (list (list :ts 1 :subject "old" :repo "homun")
                                                        (list :ts 2 :subject "new" :repo "homun")))))))
         (homun (car out)) (yakin (cadr out)))
    (should (equal (mapcar (lambda (g) (plist-get g :id)) out) '(homun yakin runner other)))
    (should (equal (mapcar (lambda (q) (plist-get q :title)) (plist-get homun :queued)) '("d" "t")))
    (should (= (plist-get homun :open) 2))
    (should (= (plist-get homun :done) 1))
    (should (equal (mapcar (lambda (c) (plist-get c :subject)) (plist-get homun :commits)) '("new" "old")))
    (should (equal (mapcar (lambda (a) (plist-get a :title)) (plist-get yakin :agents)) '("yakin fix")))
    ;; a failed source shows in every group, never silently
    (should (equal (plist-get yakin :errors) '("queue: gone")))))

;; The runner's jobs: running ones are agents of a Runner group, queued ones its queue
(ert-deftest neomoon-work-runner-jobs ()
  (let* ((dir (make-temp-file "runner" t))
         (neomoon-work-runner-dir (file-name-as-directory dir)))
    (unwind-protect
        (progn
          (should-not (neomoon-work-runner-jobs))
          (make-directory (expand-file-name "running" dir))
          (make-directory (expand-file-name "inbox" dir))
          (with-temp-file (expand-file-name "running/a.json" dir)
            (insert "{\"id\":\"a\",\"title\":\"Build yakin\",\"model\":\"sonnet\",\"effort\":\"low\",\"started\":5}"))
          (with-temp-file (expand-file-name "running/b.json" dir) (insert "broken"))
          (with-temp-file (expand-file-name "inbox/c.md" dir)
            (insert "title: Port views\nmodel: opus\neffort: high\n\nbrief\n"))
          (let* ((jobs (neomoon-work-runner-jobs))
                 (out (neomoon-work-assemble neomoon-work-test-groups (list :runner jobs)))
                 (runner (cl-find 'runner out :key (lambda (g) (plist-get g :id)))))
            (should (equal (mapcar (lambda (j) (plist-get j :state)) jobs) '(running bad queued)))
            (should (equal (plist-get (car jobs) :type) "sonnet/low"))
            (should (equal (mapcar (lambda (a) (plist-get a :title)) (plist-get runner :agents))
                           '("Build yakin" "b")))
            (should (equal (mapcar (lambda (q) (plist-get q :title)) (plist-get runner :queued))
                           '("Port views")))))
      (delete-directory dir t))))

(ert-deftest neomoon-work-runner-group-from-the-groups ()
  "A group with the key runner takes the jobs; no extra Runner group then."
  (let ((out (neomoon-work-assemble '((:id ops :name "Ops" :keys ("runner")))
                                  (list :runner (list (list :state 'queued :title "q" :keys '("runner")))))))
    (should (equal (mapcar (lambda (g) (plist-get g :id)) out) '(ops other)))
    (should (equal (plist-get (car (plist-get (car out) :queued)) :title) "q"))))

(ert-deftest neomoon-work-read-file-error ()
  (should (string-match-p "nowhere" (plist-get (neomoon-work-read-file "/nowhere/x" #'ignore) :error))))

(ert-deftest neomoon-work-agent-rows-carry-the-board-task ()
  "An agent row names its state, type and age, and RET, x, t, i act on its task."
  (let* ((task (list :kind 'job :running t :desc "build" :type "job" :started 100))
         (g (list :id 'a :name "A" :open 0 :done 0
                  :agents (list (list :title "build" :started 100 :type "job" :task task
                                      :state 'running :attention 'stopped))))
         (width 400))
    (with-temp-buffer
      (neomoon-work--print (list g width 200.0))
      (goto-char (point-min))
      (search-forward "build")
      (should (eq task (get-text-property (point) 'claude-board-task)))
      (should (string-match-p "stopped · job · 1m" (buffer-string)))
      (dolist (key '("x" "t" "i" "f"))
        (should (commandp (lookup-key neomoon-work-mode-map key)))))))

(ert-deftest neomoon-work-agents-list-mains-and-tasks ()
  (require 'claude-board)
  (cl-letf (((symbol-function 'claude-board--mains) (lambda () (list (list :kind 'main :running t :desc "Manager"))))
            ((symbol-function 'claude-board--tasks) (lambda () (list (list :kind 'job :running t :desc "j"))))
            ((symbol-function 'claude-board--read-requests) #'ignore)
            ((symbol-function 'claude-board--background-status) #'ignore)
            ((symbol-function 'claude-board--attention) #'ignore))
    (should (equal '("Manager" "j") (mapcar (lambda (a) (plist-get a :title)) (neomoon-work-agents))))))

(ert-deftest neomoon-work-ended-agents-fold-out-of-running ()
  "Finished agents leave the running list and are not shown at all."
  (let* ((g (car (neomoon-work-assemble
                  '((:id a :name "A" :keys ("a")))
                  (list :agents (list (list :title "live" :state 'running :keys '("a"))
                                      (list :title "old1" :state 'done :keys '("a"))
                                      (list :title "old2" :state 'stopped :keys '("a")))))))
         (neomoon-work--folds nil))
    (should (equal '("live") (mapcar (lambda (a) (plist-get a :title)) (plist-get g :agents))))
    (should (= 2 (length (plist-get g :ended))))
    (with-temp-buffer
      (neomoon-work--print (list g 800 200.0))
      (should (string-match-p "1 running" (buffer-string)))
      (should-not (string-match-p "done today" (buffer-string)))
      (should-not (string-match-p "old1" (buffer-string))))))

(defun neomoon-work-test-group ()
  (list :id 'g :name "G" :open 1 :done 2
        :agents (list (list :title "build" :started 100 :type "job" :state 'running))
        :queued (list (list :state 'todo :title "later one") (list :state 'wait :title "later two"))
        :milestones (list (list :name "M0 Try" :state 'done) (list :name "M1 Core" :state 'doing))
        :commits (list (list :ts 150 :subject "a commit" :repo "r"))))

(ert-deftest neomoon-work-summary-by-default ()
  "A running group shows its agents and a queue count; the queue's items stay folded."
  (let ((neomoon-work--folds nil))
    (with-temp-buffer
      (neomoon-work--print (list (neomoon-work-test-group) 800 200.0))
      (let ((text (buffer-string)))
        (should (string-match-p "G   1 running · 2 queued · 2/3 done" text))
        (should (string-match-p "  2 queued  → agenda" text))
        (should-not (string-match-p "later one" text))
        ;; milestone chips are spaced apart, never run together
        (should (string-match-p "✓ M0 Try  +▸ M1 Core" text))
        (should (string-match-p "a commit" text))))))

(ert-deftest neomoon-work-folds-persist-and-toggle ()
  (let ((neomoon-work--folds nil) (g (neomoon-work-test-group)))
    (plist-put g :agents nil)
    (with-temp-buffer
      (neomoon-work--print (list g 800 200.0))
      ;; a group with nothing running is one line
      (should (= 1 (count-lines (point-min) (point-max))))))
  (dolist (key '("TAB" "<backtab>"))
    (should (commandp (lookup-key neomoon-work-mode-map (kbd key))))))

(ert-deftest neomoon-work-fold-closes-after-opening ()
  "Closing an opened section redraws it: the signature is not shared with the folds."
  (let* ((neomoon-work--folds nil) (g (neomoon-work-test-group))
         (render (lambda () (neomoon-view-draw (list (list 'g (list (neomoon-work--group-folds g))
                                                          (list g 800 200.0)))
                                              #'neomoon-work--print))))
    (cl-letf (((symbol-function 'neomoon-work--groups-now) (lambda () (list g)))
              ((symbol-function 'neomoon-work-draw) (lambda (&rest _) (funcall render))))
      (with-temp-buffer
        (funcall render)
        (goto-char (point-min)) (search-forward (concat neomoon-fold-open-glyph " G"))
        (neomoon-work-toggle)
        (should (string-match-p (concat neomoon-fold-closed-glyph " G") (buffer-string)))
        (neomoon-work-toggle)
        (should (string-match-p (concat neomoon-fold-open-glyph " G") (buffer-string)))))))

(ert-deftest neomoon-work-test-doing-text ()
  (should (equal (neomoon-work-doing-text "Edit: /home/u/x/neomoon-work.el") "Edit neomoon-work.el"))
  (should (equal (neomoon-work-doing-text "Bash: nix build .#x") "Bash: nix build .#x"))
  (should (equal (neomoon-work-doing-text "TodoWrite") "TodoWrite"))
  (should-not (neomoon-work-doing-text nil)))

(ert-deftest neomoon-work-test-doing-cached-by-size ()
  (let ((file (make-temp-file "work-doing" nil ".jsonl"))
        (neomoon-work--doing nil))
    (unwind-protect
        (progn
          (with-temp-file file
            (insert "{\"message\":{\"content\":[{\"type\":\"tool_use\",\"id\":\"a\",\"name\":\"Edit\",\"input\":{\"file_path\":\"/x/a.el\"}}]}}\n"))
          (should (equal (neomoon-work-doing file) "Edit a.el"))
          (setcdr (cdr (assoc file neomoon-work--doing)) "cached")
          (should (equal (neomoon-work-doing file) "cached")))
      (delete-file file))))

(ert-deftest neomoon-work-test-ms-tally-matches-chips ()
  (let ((ms '((:name "a" :state done) (:name "b" :state doing) (:name "c" :state todo)
              (:name "d" :state "done") (:name "e" :state doing) (:name "f" :state doing))))
    (should (equal (neomoon-work--ms-tally ms) "2 ✓ · 3 ▸ · 1 ·"))
    (should (equal (cadr (car (neomoon-work--bar-rows (list :milestones ms :open 0 :done 0)))) 2))))

(ert-deftest neomoon-work-parse-errors-newest-first ()
  (with-temp-buffer
    (insert "{\"seen\": {\"a\": {\"id\": \"aaaaaa\", \"source\": \"journal\", \"line\": \"boom\", \"count\": 1, \"last\": 29340},"
            " \"b\": {\"id\": \"bbbbbb\", \"source\": \"service\", \"line\": \"svc exited 1\", \"count\": 3, \"last\": 29970},"
            " \"q\": {\"id\": \"cccccc\", \"source\": \"emacs\", \"line\": \"quiet\", \"count\": 1, \"last\": 1}}}")
    (goto-char (point-min))
    (let ((rows (neomoon-work-parse-errors 30000)))
      (should (equal (mapcar (lambda (r) (plist-get r :text)) rows)
                     (list "bbbbbb <1m service: svc exited 1 (×3)"
                           (format "aaaaaa %s journal: boom" (neomoon-work--age 660))
                           (format "cccccc %s emacs: quiet" (neomoon-work--age 29999)))))
      ;; the third is unseen for 8 h: still open until a day has passed
      (should (equal (mapcar (lambda (r) (plist-get r :resolved)) rows) '(nil nil nil))))))

(ert-deftest neomoon-work-parse-errors-unseen-a-day-is-resolved ()
  (with-temp-buffer
    (insert "{\"seen\": {\"a\": {\"id\": \"aaaaaa\", \"source\": \"emacs\", \"line\": \"x\", \"count\": 1, \"last\": 1},"
            " \"b\": {\"id\": \"bbbbbb\", \"source\": \"emacs\", \"line\": \"y\", \"count\": 1, \"last\": 99990}}}")
    (goto-char (point-min))
    (should (equal (mapcar (lambda (r) (plist-get r :resolved)) (neomoon-work-parse-errors 100000))
                   '(nil t)))))

(ert-deftest neomoon-work-parse-errors-flags-warnings ()
  (with-temp-buffer
    (insert "{\"seen\": {\"a\": {\"id\": \"aaaaaa\", \"source\": \"emacs\", \"line\": \"w\", \"count\": 1, \"last\": 29990, \"warning\": true},"
            " \"b\": {\"id\": \"bbbbbb\", \"source\": \"emacs\", \"line\": \"e\", \"count\": 1, \"last\": 29990, \"warning\": false}}}")
    (goto-char (point-min))
    (should (equal (sort (mapcar (lambda (r) (plist-get r :warning)) (neomoon-work-parse-errors 30000))
                         (lambda (a _) (null a)))
                   '(nil t)))))

(defun neomoon-work-test--rows ()
  (list (list :text "open one" :resolved nil :warning nil)
        (list :text "old one" :resolved t :warning nil)
        (list :text "warn one" :resolved nil :warning t)))

(ert-deftest neomoon-work-errors-group-hides-resolved-and-warnings ()
  (let ((g (neomoon-work-errors-group (neomoon-work-test--rows) nil nil)))
    (should (equal (plist-get g :errors) '("open one")))
    (should (equal (plist-get g :name) "Errors (1 open · 1 resolved · 1 warning hidden)"))))

(ert-deftest neomoon-work-errors-group-shows-on-toggle ()
  (let ((g (neomoon-work-errors-group (neomoon-work-test--rows) t t)))
    (should (equal (mapcar #'substring-no-properties (plist-get g :errors))
                   '("open one" "old one" "warn one")))
    (should (eq 'shadow (get-text-property 0 'face (nth 1 (plist-get g :errors)))))
    (should (equal (plist-get g :name) "Errors (2 open · 1 resolved · 0 warnings hidden)")))
  (should-not (neomoon-work-errors-group nil nil nil)))

(ert-deftest neomoon-work-parse-errors-follow-the-state-field ()
  (with-temp-buffer
    (insert "{\"seen\": {"
            "\"a\": {\"id\": \"aaaaaa\", \"source\": \"emacs\", \"line\": \"gone\", \"count\": 1, \"last\": 29990,"
            " \"state\": \"resolved\", \"history\": [[\"tracked\", 1, \"first seen\"], [\"resolved\", 2, \"abc1234 changed x.el, quiet 12 min\"]]},"
            "\"b\": {\"id\": \"bbbbbb\", \"source\": \"emacs\", \"line\": \"maybe\", \"count\": 1, \"last\": 29990,"
            " \"state\": \"fixing\", \"history\": [[\"fixing\", 3, \"fixed? abc1234 changed y.el\"]]},"
            "\"c\": {\"id\": \"cccccc\", \"source\": \"emacs\", \"line\": \"open\", \"count\": 1, \"last\": 29990,"
            " \"state\": \"tracked\", \"history\": [[\"tracked\", 1, \"first seen\"]]}}}")
    (goto-char (point-min))
    (let ((rows (sort (neomoon-work-parse-errors 30000)
                      :key (lambda (r) (plist-get r :text)))))
      (should (equal (mapcar (lambda (r) (plist-get r :resolved)) rows) '(t nil nil)))
      (should (string-match-p "fixed\\? .*maybe" (plist-get (nth 1 rows) :text)))
      (should (equal (plist-get (car rows) :help) "resolved: abc1234 changed x.el, quiet 12 min")))))

(ert-deftest neomoon-work-parse-errors-marks-a-workaround ()
  (with-temp-buffer
    (insert "{\"seen\": {\"w\": {\"id\": \"wwwwww\", \"source\": \"emacs\", \"line\": \"patched\", \"count\": 1,"
            " \"last\": 1, \"state\": \"workaround\","
            " \"history\": [[\"workaround\", 5, \"reloaded f.el by hand\"]]}}}")
    (goto-char (point-min))
    (let ((r (car (neomoon-work-parse-errors 999999))))   ; unseen for ages, still open
      (should-not (plist-get r :resolved))
      (should (string-match-p "^wwwwww .*⚒ workaround: .*patched" (plist-get r :text)))
      (should (equal (plist-get r :help) "workaround: reloaded f.el by hand")))))

(ert-deftest neomoon-work-errors-group-shows-five-newest-and-a-more-line ()
  (let* ((rows (mapcar (lambda (n) (list :text (format "e%d" n) :resolved nil :warning nil
                                         :help (format "tracked: h%d" n)))
                       (number-sequence 1 7)))
         (g (neomoon-work-errors-group rows nil nil))
         (lines (plist-get g :errors)))
    (should (equal (mapcar #'substring-no-properties lines)
                   '("e1" "e2" "e3" "e4" "e5" "2 more ▸")))
    (should (equal (get-text-property 0 'help-echo (car lines)) "tracked: h1"))
    (let ((neomoon-work-errors-expanded t))
      (should (= 7 (length (plist-get (neomoon-work-errors-group rows nil nil) :errors)))))
    (should (= 2 (length (plist-get (neomoon-work-errors-group (seq-take rows 2) nil nil) :errors))))))

(ert-deftest neomoon-work-error-rows-are-repair-items ()
  (let ((line (car (plist-get (neomoon-work-errors-group
                               (list (list :text "abc123 boom" :id "abc123")) nil nil)
                              :errors))))
    (should (equal (get-text-property 0 'neomoon-repair-id line) "abc123"))
    (should (eq (lookup-key (get-text-property 0 'keymap line) [mouse-3]) #'neomoon-repair-context-menu))
    (should (eq (lookup-key neomoon-work-mode-map "c") #'neomoon-repair-context))))

(ert-deftest neomoon-work-errors-toggle-keys ()
  (should (eq (lookup-key neomoon-work-mode-map "w") #'neomoon-work-toggle-warnings))
  (should (eq (lookup-key neomoon-work-mode-map "r") #'neomoon-work-toggle-resolved)))

(ert-deftest neomoon-work-errors-resolve-window-is-errwatchs ()
  (should (eq (default-value 'claude-errwatch-resolve-hours) 24))
  (should (claude-errwatch-expired-p 0 (* 25 3600)))
  (should-not (claude-errwatch-expired-p 0 (* 23 3600))))

(ert-deftest neomoon-work-parse-errors-resolved-and-reopened ()
  (with-temp-buffer
    (insert "{\"seen\": {\"a\": {\"id\": \"aaaaaa\", \"source\": \"emacs\", \"line\": \"fixed\", \"count\": 2, \"last\": 10000},"
            " \"b\": {\"id\": \"bbbbbb\", \"source\": \"emacs\", \"line\": \"back\", \"count\": 1, \"last\": 10000}},"
            " \"resolved\": {\"aaaaaa\": {\"commit\": \"abc1234\", \"at\": 9900},"
            " \"bbbbbb\": {\"commit\": \"def5678\", \"at\": 9000}}}")
    (goto-char (point-min))
    (should (equal (sort (mapcar (lambda (r) (list (plist-get r :text) (plist-get r :resolved)))
                                 (neomoon-work-parse-errors 10030))
                         (lambda (a b) (string< (car a) (car b))))
                   '(("aaaaaa <1m emacs: fixed (×2)" t)
                     ("bbbbbb <1m emacs: back (reopened, resolved by def5678)" nil))))))

(ert-deftest neomoon-work-arrow-shares-one-face ()
  (should (eq (get-text-property 0 'face (neomoon-work-arrow t)) 'neomoon-work-fold-arrow))
  (should (eq (get-text-property 0 'face (neomoon-work-arrow nil)) 'neomoon-work-fold-arrow))
  (should-not (eq (lookup-key neomoon-work-mode-map [double-mouse-1]) #'neomoon-work-click))
  ;; The glyph is a hold button: it carries the fold's keymap, not the page's.
  (should (eq (get-text-property 0 'keymap (neomoon-work-arrow t)) neomoon-fold-glyph-map))
  (should (eq (lookup-key neomoon-fold-glyph-map [down-mouse-1]) #'neomoon-fold-hold))
  (should-not (lookup-key neomoon-fold-glyph-map [double-mouse-1]))
  (should (functionp (get-text-property 0 'neomoon-fold-command (neomoon-work-arrow t)))))

(ert-deftest neomoon-work-fold-line-carries-click-keymap ()
  (with-temp-buffer
    (neomoon-work--fold-line '(x 1) t "head")
    ;; The glyph keeps the hold keymap; the rest of the line carries the page's.
    (should (eq (get-text-property 1 'keymap) neomoon-fold-glyph-map))
    (dolist (pos '(2 3 6))
      (should (eq (get-text-property pos 'keymap) neomoon-work-fold-map)))))

(ert-deftest neomoon-work-fold-heading-precedes-body ()
  "An open fold shows its heading first, then its body; a closed one no body."
  (dolist (open '(t nil))
    (with-temp-buffer
      (neomoon-work--fold '(x 1) open "head" nil (lambda () (insert "BODY\n")))
      (should (string-prefix-p (if open
                                (concat neomoon-fold-open-glyph " head\nBODY\n")
                              (concat neomoon-fold-closed-glyph " head\n")) (buffer-string)))))
  (let ((neomoon-work--folds (list (cons (list 'timeline 'g) t))))
    (with-temp-buffer
      (neomoon-work--print (list (neomoon-work-test-group) 800 200.0))
      (let ((text (buffer-string)))
        (should (string-match "milestone notes" text))
        (should-not (string-match-p "M0 Try.*\n.*milestone notes" (substring text 0 (match-beginning 0))))))))

(ert-deftest neomoon-work-click-toggles-section-line ()
  (with-temp-buffer
    (insert (propertize "x\n" 'neomoon-work-fold '(group a)) "plain\n")
    (let ((n 0) (at 1))
      (cl-letf (((symbol-function 'mouse-set-point) (lambda (_) (goto-char at)))
                ((symbol-function 'neomoon-work-toggle) (lambda () (setq n (1+ n)))))
        (neomoon-work-click nil)
        (should (= n 1))
        (setq at 3)
        (neomoon-work-click nil)
        (should (= n 1))))))

(ert-deftest neomoon-work-bars-scene-in-neomacs ()
  "Where scenes are shader surfaces the bars are scene widgets, no SVG image."
  (let ((g '(:rows (("Build" 2 4 doing) ("Ship" 1 1 done)))) inserted)
    (cl-letf (((symbol-function 'widgetry-scene-backend-for) (lambda (&rest _) 'gpu))
              ((symbol-function 'widgetry-scene-insert)
               (lambda (nodes &optional indent) (setq inserted (list (length nodes) indent))))
              ((symbol-function 'neomoon-work--bars-image) (lambda (&rest _) (error "SVG drawn"))))
      (with-temp-buffer (neomoon-work--bars g 60)))
    (should (equal inserted '(2 "  ")))))

(ert-deftest neomoon-work-bars-scene-parse-error-is-reported ()
  "A scene that does not parse falls back to the text bars and goes to the error watch."
  (let ((g '(:rows (("Build" 2 4 doing)))) noted
        (process-environment (cons (concat "HOME=" (make-temp-file "h" t)) process-environment)))
    (cl-letf (((symbol-function 'widgetry-scene-backend-for) (lambda (&rest _) 'gpu))
              ((symbol-function 'widgetry-scene-parse) (lambda (&rest _) (error "bad scene")))
              ((symbol-function 'claude-errwatch-record) (lambda (&rest a) (push a noted))))
      (with-temp-buffer (neomoon-work--bars g 60)))
    (should (= 1 (length noted)))))

(ert-deftest neomoon-work-timeline-surfaces-in-neomacs ()
  "In Neomacs each timeline row is a shader surface before its label, and a
redraw that deletes the rows destroys their surfaces."
  (let ((ms '((:name "M1" :start "2026-12-01" :end "2026-12-05" :state doing)))
        (next 0) destroyed)
    (cl-letf (((symbol-function 'display-images-p) #'always)
              ((symbol-function 'widgetry-scene-backend-for) (lambda (&rest _) 'gpu))
              ((symbol-function 'neomoon-progress-timeline-svg) (lambda (&rest _) (error "SVG drawn")))
              ((symbol-function 'neomoon-progress-timeline--surface)
               (lambda (&rest _) `(surface :id ,(cl-incf next) :width 10 :height 10)))
              ((symbol-function 'neomacs-surface-destroy) (lambda (s) (push s destroyed))))
      (with-temp-buffer
        (neomoon-work--timeline ms 900)
        (should (= (length neomoon-work--timeline-overlays) 2))
        (should (string-match-p "M1" (buffer-string)))
        (erase-buffer)
        (neomoon-work--timeline ms 900)
        (should (equal (sort destroyed #'<) '(1 2)))
        (should (= (length neomoon-work--timeline-overlays) 2))))))
