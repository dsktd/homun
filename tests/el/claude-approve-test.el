;;; claude-approve-test.el --- ERT for claude-approve.el -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -L container/emacs/widgetry -l tests/el/claude-approve-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'claude-approve)
(defvar claude-events--items)
(neomoon-sched-cancel 'approve-look)

(ert-deftest claude-approve-ignores-a-request-past-its-window ()
  (should-not (claude-approve--stale-p '((since . 1000) (timeout . 60)) 1060))
  (should (claude-approve--stale-p '((since . 1000) (timeout . 60)) 1061))
  ;; A request from an older hook names no window: the default applies
  (should-not (claude-approve--stale-p '((since . 1000)) 1060))
  (should (claude-approve--stale-p '((since . 1000)) 1061))
  (let* ((claude-approve-dir (file-name-as-directory (make-temp-file "approve" t)))
         (dir (expand-file-name "requests/" claude-approve-dir)))
    (unwind-protect
        (progn
          (make-directory dir t)
          (with-temp-file (expand-file-name "1-1.json" dir)
            (insert (format "{\"id\":\"1-1\",\"tool\":\"Bash\",\"since\":%d,\"timeout\":60}"
                            (floor (float-time)))))
          (with-temp-file (expand-file-name "2-2.json" dir)
            (insert "{\"id\":\"2-2\",\"tool\":\"Bash\",\"since\":1000,\"timeout\":60}"))
          (should (equal (mapcar (lambda (r) (alist-get 'id r)) (claude-approve--requests))
                         '("1-1"))))
      (delete-directory claude-approve-dir t))))

(ert-deftest claude-approve-answered-request-leaves-the-card ()
  (let* ((claude-approve-dir (file-name-as-directory (make-temp-file "approve" t)))
         (req (expand-file-name "requests/" claude-approve-dir))
         (ans (expand-file-name "answers/" claude-approve-dir)))
    (unwind-protect
        (progn
          (make-directory req t)
          (make-directory ans t)
          (with-temp-file (expand-file-name "1-1.json" req)
            (insert (format "{\"id\":\"1-1\",\"tool\":\"Bash\",\"since\":%d,\"timeout\":300}"
                            (floor (float-time)))))
          (should (claude-approve--requests))
          (with-temp-file (expand-file-name "1-1" ans) (insert "allow"))
          (should-not (claude-approve--requests))
          ;; The answer stays for the hook while its request file exists
          (claude-approve--cleanup nil)
          (should (file-exists-p (expand-file-name "1-1" ans)))
          (delete-file (expand-file-name "1-1.json" req))
          (claude-approve--cleanup nil)
          (should-not (file-exists-p (expand-file-name "1-1" ans))))
      (delete-directory claude-approve-dir t))))

(ert-deftest claude-isolation-services-dir-is-scratch ()
  "Guard: under tests/el/run.sh no test can touch the real ~/claude/.services."
  (should (string-prefix-p "/var/tmp/homun-test-home-" (expand-file-name "~/claude/.services/"))))

(ert-deftest claude-approve-agent-names-who-asks ()
  (should (equal (claude-approve--agent '((tool . "Bash") (agent . :null))) "main"))
  (should (equal (claude-approve--agent '((agent_name . "implementer"))) "implementer"))
  (should (equal (claude-approve--agent '((agent . ((id . "a1") (type . "builder"))))) "builder"))
  (should (equal (claude-approve--agent '((agent . "helper"))) "helper")))

(ert-deftest claude-approve-agent-uses-description ()
  (let ((claude-approve--descriptions (make-hash-table :test #'equal)))
    (cl-letf (((symbol-function 'claude-agent--subagent)
               (lambda (id) (and (equal id "a1") '(:description "fix login")))))
      (should (equal (claude-approve--agent
                      '((agent_name . "general-purpose") (agent . ((id . "a1") (type . "general-purpose")))))
                     "fix login"))
      (should (equal (claude-approve--agent
                      '((agent_name . "general-purpose") (agent . ((id . "zz") (type . "general-purpose")))))
                     "general-purpose")))))

(ert-deftest claude-approve-terminal-wait-reads-the-newest-events ()
  (let ((prompt '(:event "Notification" :kind "permission_prompt"))
        (tool '(:event "PostToolUse" :kind ""))
        (pre '(:event "PreToolUse" :kind "")))
    ;; Newest first
    (let ((claude-events--items (list prompt pre tool)))
      (should (claude-approve--terminal-wait)))
    (let ((claude-events--items (list tool prompt pre)))
      (should-not (claude-approve--terminal-wait)))
    (let ((claude-events--items (list pre)))
      (should-not (claude-approve--terminal-wait)))))

(defmacro claude-approve-test--with (&rest body)
  "BODY with a scratch approve spool, Stage and queue state; the spool has request
1-1 (a Bash command), and the card guard is off."
  `(let* ((claude-approve-dir (file-name-as-directory (make-temp-file "approve" t)))
          (neomoon-stage-dir (file-name-as-directory (make-temp-file "stage" t)))
          (neomoon-stage-scenes (make-hash-table :test #'equal))
          (neomoon-stage-actions (make-hash-table :test #'equal))
          (claude-approve-answer-function nil) (claude-approve-guard 0)
          (claude-approve--pending nil) (claude-approve--open nil) (claude-approve--waiting nil)
          (claude-approve--shown (make-hash-table :test 'equal))
          (claude-approve--previews (make-hash-table :test 'equal))
          (claude-approve--selection (widgetry-selection-create nil #'ignore)))
     (cl-letf (((symbol-function 'neomoon-stage-display) #'ignore)
               ((symbol-function 'neomoon-stage-render) #'ignore)
               ((symbol-function 'claude-approve--look-in) #'ignore))
       (make-directory (expand-file-name "requests/" claude-approve-dir) t)
       (claude-approve-test--request "1-1" "ls -l" "read-only")
       (unwind-protect (progn ,@body)
         (delete-directory claude-approve-dir t)
         (delete-directory neomoon-stage-dir t)))))

(defun claude-approve-test--request (id command &optional risk since)
  (with-temp-file (expand-file-name (format "requests/%s.json" id) claude-approve-dir)
    (insert (json-serialize `(:id ,id :tool "Bash" :summary ,command :input (:command ,command)
                                  :since ,(or since (floor (float-time))) :timeout 300
                                  ,@(when risk (list :risk risk)))))))

(defun claude-approve-test--answer (id)
  (let ((file (expand-file-name (concat "answers/" id) claude-approve-dir)))
    (and (file-exists-p file)
         (with-temp-buffer
           ;; The answers are UTF-8 whatever the locale of the Emacs reading them
           (let ((coding-system-for-read 'utf-8)) (insert-file-contents file))
           (buffer-string)))))

(defun claude-approve-test--node (id)
  (car (neomoon-stage--find (neomoon-stage-scene-root (gethash "approve" neomoon-stage-scenes)) id)))

(ert-deftest claude-approve-scene-is-a-valid-record ()
  (let* ((claude-approve--open '("2-2"))
         (edit '((id . "2-2") (tool . "Edit")
                 (input . ((file_path . "a.el") (old_string . "x\ny") (new_string . "z")))))
         (bash '((id . "1-1") (tool . "Bash") (summary . "ls\n-l")))
         (root (claude-approve-scene (list bash edit) 0)))
    (should (neomoon-stage-validate root))
    (should (equal (alist-get 'diff (car (neomoon-stage--find root "diff-2-2"))) "a.el\n-x\n-y\n+z\n"))
    (should-not (neomoon-stage--find root "diff-1-1"))
    (should (equal (mapcar (lambda (r) (alist-get 'id r)) (alist-get 'requests root)) '("1-1" "2-2")))))

(ert-deftest claude-approve-new-card-opens-and-a-press-folds-it ()
  (claude-approve-test--with
   (claude-approve--draw-1)
   (should (equal claude-approve--open '("1-1")))
   (should (claude-approve-test--node "where-1-1"))
   (funcall (gethash "approve-1-1-open" neomoon-stage-actions))
   (should-not claude-approve--open)
   (claude-approve--redraw)
   (should-not (claude-approve-test--node "where-1-1"))
   ;; It stays folded over the next looks at the spool, and a second request that
   ;; arrives opens its own card only
   (claude-approve--draw-1)
   (should-not (claude-approve-test--node "where-1-1"))
   (claude-approve-test--request "2-2" "make")
   (claude-approve--draw-1)
   (should (claude-approve-test--node "where-2-2"))
   (should-not (claude-approve-test--node "where-1-1"))
   ;; A second press opens it again
   (funcall (gethash "approve-1-1-open" neomoon-stage-actions))
   (claude-approve--redraw)
   (should (claude-approve-test--node "where-1-1"))))

(ert-deftest claude-approve-card-deny-answers-deny-for-that-request-only ()
  (claude-approve-test--with
   (claude-approve-test--request "2-2" "make" "writes")
   (claude-approve--draw-1)
   (funcall (gethash "approve-2-2-deny" neomoon-stage-actions))
   (should (equal (claude-approve-test--answer "2-2") "deny"))
   (should-not (claude-approve-test--answer "1-1"))
   ;; The other card stays, the answered one's buttons are gone
   (should (claude-approve-test--node "approve-1-1-deny"))
   (should-not (claude-approve-test--node "approve-2-2-deny"))
   (should-not (gethash "approve-2-2-deny" neomoon-stage-actions))
   (should (equal (mapcar (lambda (row) (list (alist-get 'id row) (alist-get 'answer row)))
                          (claude-approve-test--journal))
                  '(("2-2" "deny"))))))

(defun claude-approve-test--ask (id questions)
  "Write the AskUserQuestion request ID with QUESTIONS, a vector of plists."
  (with-temp-file (expand-file-name (format "requests/%s.json" id) claude-approve-dir)
    (insert (json-serialize `(:id ,id :tool "AskUserQuestion" :summary "asks"
                                  :input (:questions ,questions)
                                  :since ,(floor (float-time)) :timeout 300)))))

(ert-deftest claude-approve-question-card-sends-the-picked-answers ()
  (claude-approve-test--with
   (let ((claude-approve--picks (make-hash-table :test 'equal))
         (colour '(:question "Colour?" :options [(:label "Red") (:label "Blue")]))
         (size '(:question "Size?" :multiSelect t :options [(:label "S") (:label "L")])))
     ;; One single-choice question: the pick is the answer, sent at once
     (claude-approve-test--ask "2-2" (vector colour))
     (claude-approve-test--ask "3-3" (vector colour size))
     (claude-approve--draw-1)
     (should-not (gethash "approve-2-2-allow" neomoon-stage-actions)) ; no bare allow on a question
     (funcall (gethash "approve-2-2-q0-1" neomoon-stage-actions))
     (should (equal (json-parse-string (claude-approve-test--answer "2-2") :object-type 'alist)
                    '((behavior . "allow") (updatedInput . ((answers . ((Colour? . "Blue"))))))))
     ;; Two questions: Send refuses until both are answered; a multi-select adds up
     (funcall (gethash "approve-3-3-q0-0" neomoon-stage-actions))
     (should-not (claude-approve-test--answer "3-3"))
     (should-error (funcall (gethash "approve-3-3-send" neomoon-stage-actions)) :type 'user-error)
     (should-not (claude-approve-test--answer "3-3"))
     (funcall (gethash "approve-3-3-q1-0" neomoon-stage-actions))
     (funcall (gethash "approve-3-3-q1-1" neomoon-stage-actions))
     (funcall (gethash "approve-3-3-q0-1" neomoon-stage-actions)) ; changed his mind
     (should-not (claude-approve-test--answer "3-3"))
     (funcall (gethash "approve-3-3-send" neomoon-stage-actions))
     (should (equal (alist-get 'answers
                               (alist-get 'updatedInput
                                          (json-parse-string (claude-approve-test--answer "3-3")
                                                             :object-type 'alist)))
                    '((Colour? . "Blue") (Size? . "S, L"))))
     ;; The plain request was not answered by any of it
     (should-not (claude-approve-test--answer "1-1")))))

(ert-deftest claude-approve-refuses-a-malformed-answer ()
  (claude-approve-test--with
   (should-error (claude-approve-answer "1-1" "maybe"))
   (should-error (claude-approve-answer "../1-1" "allow"))
   (should-error (claude-approve-answer "1-1" "{\"behavior\":\"ask\"}"))
   (should-not (file-exists-p (expand-file-name "answers/" claude-approve-dir)))))

(ert-deftest claude-approve-card-answers-once-and-goes ()
  (claude-approve-test--with
   (claude-approve--draw-1)
   (should (equal (neomoon-stage-scene-lifetime (gethash "approve" neomoon-stage-scenes)) "system"))
   (should (claude-approve-test--node "approve-1-1-deny"))
   (funcall (gethash "approve-1-1-deny" neomoon-stage-actions))
   (should (equal (claude-approve-test--answer "1-1") "deny"))
   ;; The card left with the answer, and the journal has one line
   (should-not (gethash "approve" neomoon-stage-scenes))
   (should-not (gethash "approve-1-1-deny" neomoon-stage-actions))
   (should (= 1 (length (with-temp-buffer
                          (insert-file-contents (expand-file-name "journal.jsonl" claude-approve-dir))
                          (split-string (buffer-string) "\n" t)))))))

(ert-deftest claude-approve-new-card-ignores-presses ()
  (claude-approve-test--with
   (let ((claude-approve-guard 10))
     (claude-approve--draw-1)
     (should-not (claude-approve-test--node "approve-1-1-deny"))
     (should (claude-approve-test--node "wait-1-1"))
     (funcall (gethash "approve-1-1-deny" neomoon-stage-actions))
     (should-not (claude-approve-test--answer "1-1"))
     ;; The guard is per request: a redraw keeps the first-shown time
     (puthash "1-1" (- (float-time) 11) claude-approve--shown)
     (claude-approve--draw-1)
     (should (claude-approve-test--node "approve-1-1-deny"))
     (funcall (gethash "approve-1-1-deny" neomoon-stage-actions))
     (should (equal (claude-approve-test--answer "1-1") "deny")))))

(ert-deftest claude-approve-never-allows ()
  "Any agent can write answers/: Neomoon offers no Allow and writes none (step 0)."
  (claude-approve-test--with
   (claude-approve-test--request "2-2" "rm -rf x" "destructive")
   (claude-approve--draw-1)
   (should (claude-approve-test--node "term-1-1"))
   (funcall (gethash "approve-1-1-tick" neomoon-stage-actions) t)
   (claude-approve--redraw)
   (should (claude-approve-test--node "approve-sel-deny"))
   (should-not (seq-filter (lambda (k) (string-suffix-p "allow" k)) (hash-table-keys neomoon-stage-actions)))
   (should-not (claude-approve-test--node "approve-sel-allow"))
   (should-error (claude-approve-answer "1-1" "allow") :type 'user-error)
   (should-not (claude-approve-test--answer "1-1"))))

(ert-deftest claude-approve-card-exists-iff-pending ()
  "#253: a card answered elsewhere, expired or gone leaves at the next look."
  (claude-approve-test--with
   (claude-approve-test--request "2-2" "make")
   (claude-approve-test--request "3-3" "make")
   (claude-approve--draw-1)
   (should (claude-approve-test--node "line-3-3"))
   (delete-file (expand-file-name "requests/1-1.json" claude-approve-dir))
   (make-directory (expand-file-name "answers/" claude-approve-dir) t)
   (write-region "deny" nil (expand-file-name "answers/2-2" claude-approve-dir))
   (claude-approve-test--request "3-3" "make" nil 1000)
   (claude-approve--draw-1)
   (should-not (gethash "approve" neomoon-stage-scenes))
   (should-not (seq-filter (lambda (k) (string-prefix-p "approve-" k)) (hash-table-keys neomoon-stage-actions)))
   (should (zerop (hash-table-count claude-approve--shown)))))

(ert-deftest claude-approve-ticker-lists-auto-allows ()
  (claude-approve-test--with
   (write-region (concat (json-serialize `(:time ,(format-time-string "%FT%TZ" nil t) :id "9-9" :answer "allow"
                                          :via "auto" :summary "git log" :agent "main"))
                         "\n"
                         (json-serialize '(:time "2020-01-01T00:00:00Z" :id "8-8" :answer "allow"
                                           :via "auto" :summary "old" :agent "main"))
                         "\n")
                 nil (expand-file-name "journal.jsonl" claude-approve-dir))
   (should (equal (claude-approve--ticker-text) "auto: main git log"))
   (claude-approve--draw-1)
   (should (equal (alist-get 'text (claude-approve-test--node "ticker")) "auto: main git log"))))

(ert-deftest claude-approve-remote-answer-is-routed-not-written ()
  (claude-approve-test--with
   (let ((sent nil))
     (setq claude-approve-answer-function (lambda (id v) (push (list id v) sent)))
     (claude-approve-answer "1-1" "deny")
     (should (equal sent '(("1-1" "deny"))))
     (should-not (file-exists-p (expand-file-name "answers/1-1" claude-approve-dir)))
     (should-not (file-exists-p (expand-file-name "journal.jsonl" claude-approve-dir))))))


(ert-deftest claude-approve-code-is-formatted-and-fontified ()
  (let* ((cmd "echo 'a && b' && ls -l | wc -l; true")
         (sh `((id . "x") (tool . "Bash") (summary . ,cmd) (input . ((command . ,cmd)))))
         (el `((id . "y") (tool . "eval") (input . ((code . "(let ((a 1)) (message \"%s\" a) (when a (list a a a a a a a a a a a a a a a a a a a a)))")))))
         (before (copy-tree sh)) (shown (claude-approve--code-text sh))
         (shown-el (claude-approve--code-text el)))
    (should (equal sh before))
    (should (equal (string-replace "\n  " " " shown) cmd))
    (should (string-match-p "&&\n  ls" shown))
    (should (text-property-not-all 0 (length shown) 'face nil shown))
    (should (string-match-p "\n" (string-trim shown-el)))
    (should (text-property-not-all 0 (length shown-el) 'face nil shown-el))
    (let ((claude-approve--open '("x")))
      (should (equal (alist-get 'text (car (neomoon-stage--find (claude-approve-scene (list sh) 0) "code-x")))
                     shown)))))

(ert-deftest claude-approve-narrow-card-wraps-and-stacks-its-buttons ()
  (let* ((cmd (make-string 120 ?x))
         (req `((id . "n") (tool . "Bash") (summary . ,cmd) (since . 0) (input . ((command . ,cmd)))))
         (claude-approve-narrow-chars most-positive-fixnum)
         (claude-approve-guard 0))
    (puthash "n" 0 claude-approve--shown)
    (let* ((nodes (claude-approve--card req (float-time)))
           (line (alist-get 'text (seq-find (lambda (n) (equal (alist-get 'id n) "line-n")) nodes))))
      (should (> (length (split-string line "\n")) 1))
      (dolist (l (split-string line "\n")) (should (<= (string-width l) (- (frame-width) 2))))
      ;; the buttons are nodes of their own, not children of the head row
      (should (seq-find (lambda (n) (equal (alist-get 'kind n) "button")) nodes)))))

(ert-deftest claude-approve-takes-a-window-once ()
  "A new request displays the scene once; redraws and the request leaving never do, nor poll."
  (claude-approve-test--with
   (let ((shown 0) (flashed 0))
     (cl-letf (((symbol-function 'neomoon-stage-display) (lambda (&rest _) (cl-incf shown)))
               ((symbol-function 'display-graphic-p) (lambda (&rest _) t))
               ((symbol-function 'claude-approve--flash) (lambda () (cl-incf flashed)))
               ((symbol-function 'claude-approve--look-in) (lambda (&rest _) (error "polled")))
               ((symbol-function 'file-notify-valid-p) (lambda (&rest _) t)))
       (claude-approve--draw-1)
       (should (= shown 1))
       (should (= flashed 1))
       (claude-approve--draw-1)           ; the same request again: no second grab or flash
       (should (= shown 1))
       (should (= flashed 1))
       (delete-file (expand-file-name "requests/1-1.json" claude-approve-dir))
       (let ((claude-events--items nil)) (claude-approve--draw-1))
       (should (= shown 1))))))

(ert-deftest claude-approve-orphaned-request-file-is-removed ()
  (claude-approve-test--with
   (claude-approve-test--request "9-9" "make" nil 1000)
   (should-not (member "9-9" (mapcar (lambda (r) (alist-get 'id r)) (claude-approve--requests))))
   (should-not (file-exists-p (expand-file-name "requests/9-9.json" claude-approve-dir)))))

(ert-deftest claude-approve-auto-deny-marker-follows-the-setting ()
  (claude-approve-test--with
   (let ((marker (expand-file-name "answers/auto-deny" claude-approve-dir)))
     (unwind-protect
         (progn (claude-approve-set-auto-deny t)
                (should (file-exists-p marker))
                (should (claude-approve-auto-deny-on-p))
                (claude-approve-set-auto-deny nil)
                (should-not (file-exists-p marker)))
       (setq claude-approve-auto-deny nil)))))

(ert-deftest claude-approve-cooldown-settings-write-the-hook-file ()
  (claude-approve-test--with
   (let ((file (expand-file-name "answers/cooldown.json" claude-approve-dir))
         (old claude-approve-cooldown-burst))
     (unwind-protect
         (progn (customize-set-variable 'claude-approve-cooldown-burst 5)
                (let ((json (json-parse-string (with-temp-buffer (insert-file-contents file)
                                                                 (buffer-string))
                                               :object-type 'alist)))
                  (should (equal (alist-get 'burst json) 5))
                  (should (eq (alist-get 'enabled json) t))
                  (should (equal (alist-get 'emacs json) 1))))
       (customize-set-variable 'claude-approve-cooldown-burst old)))))

(defun claude-approve-test--fresh-load (dir)
  "Load claude-approve.el in a fresh batch Emacs whose spool DIR has a read-only answers/
\(root ignores file modes, so writes there are made to fail as a read-only mount does).
Answers (EXIT . OUTPUT)."
  (let ((form `(progn
                 (setq load-path ',load-path)
                 (defvar claude-approve-dir ,dir)
                 (dolist (f '(write-region delete-file))
                   (advice-add f :before
                               (lambda (&rest args)
                                 (let ((file (if (eq f 'write-region) (nth 2 args) (car args))))
                                   (when (and (stringp file)
                                              (string-prefix-p ,(expand-file-name "answers/" dir)
                                                               (expand-file-name file)))
                                     (signal 'file-error (list "Read-only file system" file)))))))
                 (load "claude-approve" nil t))))
    (with-temp-buffer
      (cons (call-process (expand-file-name invocation-name invocation-directory) nil t nil
                          "-Q" "--batch" "--eval" (prin1-to-string form))
            (buffer-string)))))

(ert-deftest claude-approve-loading-writes-no-state ()
  "Outside the editor container answers/ is read-only: loading the file there must neither
fail nor change a marker, whichever of them exist."
  (dolist (markers '(() ("auto-deny") ("quiet") ("auto-deny" "quiet")))
    (let* ((dir (file-name-as-directory (make-temp-file "approve" t)))
           (answers (expand-file-name "answers/" dir)))
      (unwind-protect
          (progn
            (make-directory answers t)
            (dolist (m markers) (write-region "" nil (expand-file-name m answers) nil 'silent))
            (pcase-let ((`(,exit . ,output) (claude-approve-test--fresh-load dir)))
              (ert-info ((format "markers %S: %s" markers output))
                (should (equal exit 0))
                (should (equal (directory-files answers nil "\\`[^.]") markers)))))
        (delete-directory dir t)))))

(ert-deftest claude-approve-setting-survives-a-read-only-spool ()
  "A change of the setting where answers/ cannot be written does not signal, and the
setting reads as what the marker says."
  (claude-approve-test--with
   (let ((write (symbol-function 'write-region))
         (answers (expand-file-name "answers/" claude-approve-dir)))
     (cl-letf (((symbol-function 'write-region)
                (lambda (start end file &rest more)
                  (if (string-prefix-p answers (expand-file-name file))
                      (signal 'file-error (list "Read-only file system" file))
                    (apply write start end file more)))))
       (unwind-protect
           (progn (claude-approve-set-auto-deny t)
                  (should-not (claude-approve-auto-deny-on-p))
                  (should-not claude-approve-auto-deny))
         (setq claude-approve-auto-deny nil))))))

(defmacro claude-approve-test--switched-on (&rest body)
  "BODY in a scratch spool where auto-deny was just switched on over the drawn, pending
request 1-1; `deadline' is when that request is denied.  Auto-deny is off afterwards."
  `(claude-approve-test--with
    (claude-approve--draw-1)
    (unwind-protect
        (progn (claude-approve-set-auto-deny t)
               (let ((deadline (car claude-approve--doomed)))
                 (ignore deadline)
                 ,@body))
      (claude-approve-set-auto-deny nil))))

(defun claude-approve-test--journal ()
  "The journal's rows, oldest first."
  (let ((file (expand-file-name "journal.jsonl" claude-approve-dir)))
    (when (file-exists-p file)
      (with-temp-buffer
        (insert-file-contents file)
        (mapcar (lambda (line) (json-parse-string line :object-type 'alist))
                (split-string (buffer-string) "\n" t))))))

(ert-deftest claude-approve-auto-deny-denies-what-was-pending-after-the-grace ()
  (claude-approve-test--switched-on
   (should (< 14 (- deadline (float-time)) 15.01))
   ;; The card counts down
   (should (string-match-p "auto-deny in 1[45]s"
                           (alist-get 'text (claude-approve-test--node "doom-1-1"))))
   ;; A request that arrives after the switch is the hook's to deny, not this countdown's
   (claude-approve-test--request "2-2" "make" "writes")
   (claude-approve--doom-tick (- deadline 0.5))
   (should-not (claude-approve-test--answer "1-1"))
   (should (claude-approve-test--node "doom-1-1"))
   (claude-approve--doom-tick deadline)
   (should (equal (claude-approve-test--answer "1-1")
                  (decode-coding-string
                   (claude-approve-deny-with (claude-approve--auto-deny-answer-text)) 'utf-8)))
   ;; The marker's reason (here the default one), not the constant, is what the agent is told
   (should (string-prefix-p "Auto-denied: " (claude-approve--auto-deny-answer-text)))
   (should-not (claude-approve-test--answer "2-2"))
   (let ((rows (claude-approve-test--journal)))
     (should (= 1 (length rows)))
     (should (equal (mapcar (lambda (k) (alist-get k (car rows))) '(id answer via summary))
                    '("1-1" "deny" "auto" "ls -l"))))
   ;; Once: nothing is left counting
   (should-not claude-approve--doomed)
   (should-not (claude-approve-test--node "doom-2-2"))))

(ert-deftest claude-approve-auto-deny-keeps-an-answer-given-in-time ()
  (claude-approve-test--switched-on
   (funcall (gethash "approve-1-1-deny" neomoon-stage-actions))
   (claude-approve--doom-tick deadline)
   (should (equal (claude-approve-test--answer "1-1") "deny"))
   (should (equal (mapcar (lambda (row) (alist-get 'via row)) (claude-approve-test--journal))
                  '("neomoon-desktop")))))

(ert-deftest claude-approve-auto-deny-switched-off-in-time-denies-nothing ()
  (claude-approve-test--switched-on
   (claude-approve-set-auto-deny nil)
   (should-not claude-approve--doomed)
   (should-not (claude-approve-test--node "doom-1-1"))
   (claude-approve--doom-tick deadline)
   (should-not (claude-approve-test--answer "1-1"))
   (should-not (claude-approve-test--journal))
   ;; The card is still there to answer
   (should (claude-approve-test--node "approve-1-1-deny"))))

(ert-deftest claude-approve-auto-deny-with-nothing-pending-counts-nothing ()
  (claude-approve-test--with
   (delete-file (expand-file-name "requests/1-1.json" claude-approve-dir))
   (unwind-protect
       (progn (claude-approve-set-auto-deny t)
              (should-not claude-approve--doomed))
     (claude-approve-set-auto-deny nil))))

(ert-deftest claude-approve-journal-keeps-the-summary ()
  (claude-approve-test--with
   (let ((claude-approve--pending '(((id . "7-7") (summary . "ls -la")))))
     (claude-approve--journal "7-7" "allow")
     (should (string-match-p "\"summary\":\"ls -la\""
                             (with-temp-buffer
                               (insert-file-contents (expand-file-name "journal.jsonl" claude-approve-dir))
                               (buffer-string)))))))

;;; The card says what is true for the request's role

(defmacro claude-approve-test--with-mode (mode &rest body)
  "Run BODY with every role's session-mode file holding MODE (nil: no file)."
  (declare (indent 1))
  `(let ((dir (make-temp-file "svc" t)))
     (unwind-protect
         (cl-letf (((symbol-function 'neomoon-service-file)
                    (lambda (rel) (expand-file-name (replace-regexp-in-string "/" "-" rel) dir))))
           (when ,mode
             (dolist (role '("manager" "mech"))
               (with-temp-file (expand-file-name (format "%s-session-mode" role) dir)
                 (insert ,mode "\n"))))
           ,@body)
       (delete-directory dir t))))

(ert-deftest neomoon-approve-allow-text-follows-the-role-mode ()
  (claude-approve-test--with-mode "terminal"
    (should (equal (neomoon-approve-allow-text '((id . "1-1"))) "allow in the terminal")))
  (claude-approve-test--with-mode nil
    (should (equal (neomoon-approve-allow-text '((id . "1-1"))) "allow in the terminal")))
  (claude-approve-test--with-mode "headless"
    (let ((text (neomoon-approve-allow-text '((id . "1-1")))))
      (should-not (string-match-p "allow in the terminal" text))
      (should (string-match-p "neom role mode manager terminal" text)))
    (should (string-match-p "neom role mode mech terminal"
                            (neomoon-approve-allow-text '((id . "1-1") (role . "mech"))))))
  (claude-approve-test--with-mode "headless"
    (should (string-match-p "host popup (neom sign)"
                            (neomoon-approve-allow-text '((id . "1-1") (ask . "a9")))))))

(ert-deftest claude-approve-the-card-text-is-the-allow-text ()
  (claude-approve-test--with-mode "headless"
    (cl-letf (((symbol-function 'claude-approve-armed-p) (lambda (&rest _) t)))
      (let ((request '((id . "1-1") (tool . "Bash") (input . ((command . "ls"))))))
        (dolist (card (list (claude-approve--card-wide request 0) (claude-approve--card-narrow request 0)))
          (let ((text (prin1-to-string card)))
            (should-not (string-match-p "allow in the terminal" text))
            (should (string-match-p "neom role mode manager terminal" text))
            (should (string-match-p "Deny" text))))))))

(ert-deftest claude-approve-a-refused-allow-shows-on-the-card ()
  (claude-approve-test--with-mode "headless"
    (let ((claude-approve--pending (list '((id . "1-1") (tool . "Bash") (summary . "ls") (input . ((command . "ls"))))))
          (neomoon-approve--refused (make-hash-table :test 'equal)))
      (cl-letf (((symbol-function 'claude-approve--redraw) #'ignore)
                ((symbol-function 'claude-approve-armed-p) (lambda (&rest _) t)))
        (should-error (claude-approve-answer "1-1" "allow") :type 'user-error)
        (should (string-match-p "Cannot allow here" (gethash "1-1" neomoon-approve--refused)))
        (should (string-match-p "Cannot allow here"
                                (prin1-to-string (claude-approve--card-wide (car claude-approve--pending) 0))))))))

(provide 'claude-approve-test)
;;; claude-approve-test.el ends here
