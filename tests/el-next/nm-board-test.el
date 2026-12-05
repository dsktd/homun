;;; nm-board-test.el --- the board's rows, focus and pin, on the fixtures -*- lexical-binding: t -*-

(require 'ert)
(require 'nm-source)
(require 'nm-board)
(require 'nm-region)
(require 'nm-test-util)

(defconst nm-board-test--dir
  (expand-file-name "fixtures/board/" (file-name-directory (or load-file-name buffer-file-name))))

(defmacro nm-board-test--with (&rest body)
  "Run BODY on a fresh replica with the board fixtures and the roles manager and mechanic."
  `(let ((nm-root (concat nm-board-test--dir "root")) (nm-state--docs (make-hash-table :test #'equal))
         (nm-state--dirty nil) (nm-state--subs nil) (nm-view--live nil) (nm-region--defaults nil)
         (nm-board-roles '("manager" "mechanic")))
     (dolist (kv (nm-test-json (concat nm-board-test--dir "state.json")))
       (nm-state-load (symbol-name (car kv)) (cdr kv)))
     (dolist (s '("tasks" "queue" "usage")) (nm-source-read s))
     (unwind-protect (progn ,@body)
       (mapc #'kill-buffer (seq-filter (lambda (b) (string-prefix-p "*nm:" (buffer-name b))) (buffer-list))))))

(defun nm-board-test--labels ()
  "The label and kind of every row."
  (mapcar (lambda (r) (cons (string-trim (plist-get r :label)) (plist-get r :kind))) (nm-board-rows)))

(ert-deftest nm-board-lists-the-tree-in-order ()
  (nm-board-test--with
   (should (equal (nm-board-test--labels)
                  '(("manager" . container) ("manager" . main)
                    ("neomoon-next step 5: sources + board" . agent) ("neomoon-next step 4: input" . agent)
                    ("Behaviour agent · no pick yet, 0/6 an hour, next 09:47" . cmd)
                    ("2 done" . done)
                    ("mechanic" . container) ("mechanic" . main)
                    ("other" . container) ("Audit the docs" . agent)
                    ("QUEUED (3)" . divider) ("#102 Fix the retry loop" . queued)
                    ("#101 Port the examples page" . queued) ("#104 Unordered entry" . queued))))))

(ert-deftest nm-board-reads-the-owners-task-map-like-the-list ()
  ;; a device follows the `tasks' document, {tasks: {id: record}}, not the files
  (nm-board-test--with
   (let ((labels (nm-board-test--labels)))
     (nm-state-load "tasks" `((tasks . ,(mapcar (lambda (tk) (cons (intern (alist-get 'id tk)) tk))
                                                (reverse (nm-get "tasks"))))))
     (should (equal (nm-board-test--labels) labels)))))

(ert-deftest nm-board-cells-are-the-old-boards-columns ()
  (nm-board-test--with
   (let ((main (nth 1 (nm-board-rows))) (agent (nth 2 (nm-board-rows))))
     (should (= 10 (length (nm-board-cells main))))
     (should (equal (nth 2 (nm-board-cells main)) "opus 5.5"))
     (should (equal (nth 4 (nm-board-cells main)) "36%"))
     (should (equal (nth 8 (nm-board-cells main)) "● main"))
     (should (equal (nth 1 (nm-board-cells agent)) "implementer"))
     (should (equal (nth 2 (nm-board-cells agent)) "sonnet 5.5"))
     (should (equal (nth 9 (nm-board-cells agent)) "text"))
     (should (equal (nth 9 (nm-board-cells (nth 3 (nm-board-rows)))) "edit")))))

(ert-deftest nm-board-done-row-opens-and-shows-the-finished ()
  (nm-board-test--with
   (nm-ui-set "folds" '((done/manager . t)))
   (let ((labels (mapcar #'car (nm-board-test--labels))))
     (should (member "Audit stage 2" labels))
     (should (member "neomacs build 60b5bd8" labels)))))

(ert-deftest nm-board-a-subagent-nests-under-the-agent-that-started-it ()
  (nm-board-test--with
   (let ((doc (nm-get "session/manager")))
     (nm-state-load "session/manager"
                    `(,@(assq-delete-all 'agents (copy-sequence doc))
                      (agents ,@(nm-get "session/manager" 'agents)
                              ((id . "toolu_d") (parent_block . "a1:0") (type . "explorer") (state . "running") (task_id . ""))))))
   (should (equal (mapcar (lambda (r) (plist-get r :depth)) (seq-filter (lambda (r) (eq (plist-get r :kind) 'agent)) (nm-board-rows)))
                  '(2 3 2 1)))))

(ert-deftest nm-board-focus-pin-and-follow ()
  (nm-board-test--with
   (save-window-excursion
     (nm-region-apply 'wide)
     (nm-board-start '("manager" "mechanic"))
     (nm-region-update)
     (let ((main (lambda () (buffer-name (window-buffer (nm-region-window 'main))))))
       (should (equal (funcall main) "*nm:transcript manager*"))
       (nm-board-focus "manager" "toolu_a")
       (should (equal (funcall main) "*nm:detail manager/toolu_a*"))
       (nm-board-pin)
       (should (nm-get "ui/focus" 'pinned))
       (nm-board-focus "mechanic")
       (should (equal (funcall main) "*nm:detail manager/toolu_a*"))
       (nm-board-pin)
       (nm-board-focus "mechanic")
       (should (equal (funcall main) "*nm:transcript mechanic*"))))))

(ert-deftest nm-board-select-on-a-row-focuses-it ()
  (nm-board-test--with
   (with-current-buffer (nm-view-open 'board)
     (goto-char (point-min))
     (while (not (equal (nm-view-key-at) "manager/toolu_b")) (forward-line 1))
     (nm-board-select)
     (should (equal (nm-get "ui/focus" 'id) "toolu_b"))
     (nm-view-render)
     (goto-char (point-min))
     (while (not (equal (nm-view-key-at) "manager/toolu_b")) (forward-line 1))
     (should (equal (buffer-substring (line-beginning-position) (1+ (line-beginning-position))) "▶"))
     (goto-char (point-min))
     (while (not (equal (nm-view-key-at) "done/manager")) (forward-line 1))
     (nm-board-select)
     (should (alist-get 'done/manager (nm-get "ui/folds"))))))

(ert-deftest nm-board-narrow-rows-are-two-lines-and-a-tap-brings-the-detail-forward ()
  (nm-board-test--with
   (save-window-excursion
     (nm-state-load "tasks" (append (nm-get "tasks")
                                    '(((id . "tr1") (kind . "cmd") (title . "t") (state . "running")
                                       (where . "manager") (train . "Now")))))
     (nm-board-start '("manager"))
     (nm-region-apply 'wide)
     (let ((text (with-current-buffer (nm-view-open 'board)
                   (nm-view-render) (substring-no-properties (buffer-string)))))
       (should (string-match-p "^ TRAINS\n Now  1 running, 0 of 1 done" text))
       (should-not (string-match-p "\n   ●" text)))
     (nm-region-apply 'narrow)
     (nm-region-show 'work)
     (with-current-buffer (window-buffer (nm-region-window 'work))
       (should (string-match-p "\n   ● implementer" (substring-no-properties (buffer-string))))
       (goto-char (point-min))
       (while (not (equal (nm-view-key-at) "manager/toolu_b")) (forward-line 1))
       ;; moving does not leave the list; RET or a tap opens the detail's tab
       (nm-board-select)
       (should (nm-region-window 'work))
       (nm-board-select nil t))
     (should (equal (buffer-name (window-buffer (nm-region-window 'main))) "*nm:detail manager/toolu_b*")))))

(provide 'nm-board-test)
;;; nm-board-test.el ends here
