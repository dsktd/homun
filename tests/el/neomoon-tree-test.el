;;; neomoon-tree-test.el --- ERT for the Tree page -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -L container/emacs/widgetry -l tests/el/neomoon-tree-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'neomoon-tree)

(defun neomoon-tree-test--node (id kind parent &rest more)
  (append more (list :id id :kind kind :parent parent :title (upcase id) :deps nil :commits nil)))

(defconst neomoon-tree-test--nodes
  (list (neomoon-tree-test--node "root" "root" nil)
        (neomoon-tree-test--node "s" "stream" "root")
        (neomoon-tree-test--node "a" "task" "s" :state "landed" :owner "ag1" :commits '("abcdef123456"))
        (neomoon-tree-test--node "b" "task" "s" :state "open" :deps '("a"))
        (neomoon-tree-test--node "c" "task" "root" :state "open" :deps '("s"))))

(ert-deftest neomoon-tree-states-derive ()
  (let ((s (neomoon-tree-states neomoon-tree-test--nodes)))
    (should (equal (mapcar (lambda (id) (gethash id s)) '("root" "s" "a" "b" "c"))
                   '(ready ready landed ready blocked)))))

(ert-deftest neomoon-tree-stream-lands-with-children ()
  (let* ((nodes (append (butlast neomoon-tree-test--nodes 2)
                        (list (neomoon-tree-test--node "b" "task" "s" :state "dropped")
                              (car (last neomoon-tree-test--nodes)))))
         (s (neomoon-tree-states nodes)))
    (should (eq (gethash "s" s) 'landed))
    (should (eq (gethash "c" s) 'ready))))

(defconst neomoon-tree-test--json
  "{\"run\":\"r\",\"nodes\":[
 {\"id\":\"root\",\"kind\":\"root\",\"parent\":null,\"title\":\"ROOT\",\"deps\":[],\"commits\":[]},
 {\"id\":\"s\",\"kind\":\"stream\",\"parent\":\"root\",\"title\":\"S\",\"deps\":[],\"commits\":[]},
 {\"id\":\"a\",\"kind\":\"task\",\"parent\":\"s\",\"title\":\"A\",\"state\":\"landed\",\"owner\":\"ag1\",\"deps\":[],\"commits\":[\"abcdef123456\"]},
 {\"id\":\"b\",\"kind\":\"task\",\"parent\":\"s\",\"title\":\"B\",\"state\":\"open\",\"deps\":[\"a\"],\"commits\":[]},
 {\"id\":\"c\",\"kind\":\"task\",\"parent\":\"root\",\"title\":\"C\",\"state\":\"open\",\"deps\":[\"s\"],\"commits\":[]}]}"
  "`neomoon-tree-test--nodes' as bin/homun-tree writes them.")

(defmacro neomoon-tree-test--page (&rest body)
  `(let* ((dir (make-temp-file "neomoon-tree" t))
          (neomoon-tree-dir dir) (neomoon-tree--runs nil) (neomoon-tree--folds nil))
     (unwind-protect
         (cl-letf (((symbol-function 'neomoon-tree--owners) (lambda () (make-hash-table :test #'equal))))
           (with-temp-file (expand-file-name "r.json" dir)
             (insert neomoon-tree-test--json))
           (with-current-buffer (neomoon-tree-page) ,@body))
       (when (get-buffer neomoon-tree-buffer) (kill-buffer neomoon-tree-buffer))
       (delete-directory dir t))))

(ert-deftest neomoon-tree-page-draws-and-folds ()
  (neomoon-tree-test--page
    (let ((text (buffer-string)))
      (should (string-match-p "✓ A.*abcdef12" text))
      (should (string-match-p "○ B.*⇠ a" text))
      (should (string-match-p "◌ C.*⇠ s" text)))
    (goto-char (point-min))
    (search-forward "S")
    (neomoon-tree-toggle)
    (should-not (string-match-p "✓ A" (buffer-string)))
    (should (string-match-p "◌ C" (buffer-string)))))

(ert-deftest neomoon-tree-page-shows-repo-and-branch ()
  "A node with its own repo or branch says so; a launcher-main node does not."
  (neomoon-tree-test--page
    (with-temp-file (expand-file-name "r.json" neomoon-tree-dir)
      (insert (string-replace "\"title\":\"B\"" "\"title\":\"B\",\"repo\":\"/w/evtc/main\",\"branch\":\"feat\""
                              (string-replace "\"title\":\"C\"" "\"title\":\"C\",\"branch\":\"wip\""
                                              neomoon-tree-test--json))))
    (setq neomoon-tree--runs nil)
    (neomoon-tree--read)
    (neomoon-tree-draw)
    (let ((text (buffer-string)))
      (should (string-match-p "○ B.*evtc/main feat · ⇠ a" text))
      (should (string-match-p "◌ C.*wip · ⇠ s" text))
      (should-not (string-match-p "✓ A.*\\(evtc\\|main\\)" text)))))

(ert-deftest neomoon-tree-page-redraws-only-changed ()
  (neomoon-tree-test--page
    (goto-char (point-min))
    (search-forward "✓ A")
    (let ((inhibit-read-only t))
      (put-text-property (line-beginning-position) (line-end-position) 'neomoon-tree-test-mark t))
    (with-temp-file (expand-file-name "r.json" neomoon-tree-dir)
      (insert (string-replace "\"title\":\"C\"" "\"title\":\"CC\"" neomoon-tree-test--json)))
    (neomoon-tree--read)
    (setq neomoon-tree--runs nil)
    (neomoon-tree--read)
    (neomoon-tree-draw)
    (should (string-match-p "CC" (buffer-string)))
    (goto-char (point-min))
    (search-forward "✓ A")
    (should (get-text-property (point) 'neomoon-tree-test-mark))))

(ert-deftest neomoon-tree-ticks-only-while-shown ()
  "The page's 1 s timer runs while a window shows the page, ends by itself once
none does, starts again when one shows it, and ends with the buffer."
  (let ((before (copy-sequence timer-list)))
    ;; The scheduler skips a tick while the user is busy; a redisplay here counts as input.
    (cl-letf (((symbol-function 'neomoon-sched-user-busy-p) #'ignore))
    (cl-flet ((ticking ()
                (seq-filter (lambda (tm) (and (equal (timer--repeat-delay tm) 1) (not (memq tm before))))
                            timer-list)))
      (neomoon-tree-test--page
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
      (should-not (ticking))))))

(ert-deftest neomoon-tree-open-without-agent ()
  (neomoon-tree-test--page
    (goto-char (point-min))
    (search-forward "○ B")
    (should-error (neomoon-tree-open) :type 'user-error)))
