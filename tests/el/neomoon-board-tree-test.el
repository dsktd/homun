;;; neomoon-board-tree-test.el --- ERT for the board's tree model -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -l tests/el/neomoon-board-tree-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'neomoon-board-tree)
(require 'claude-tasks)

(defconst neomoon-board-tree-test--dir
  (expand-file-name "../fixtures/board-tree/proj/"
                    (file-name-directory (or load-file-name buffer-file-name))))

(defun neomoon-board-tree-test--tasks ()
  "The fixture session's main row and its four subagents, read from their files."
  (cons (list :kind 'main :role 'manager :desc "🧮 Tally" :running t
              :transcript (concat neomoon-board-tree-test--dir "s1.jsonl"))
        (mapcar (lambda (id) (claude-tasks--subagent
                              (format "%ss1/subagents/agent-%s.meta.json" neomoon-board-tree-test--dir id)))
                '("a1" "a2" "a3" "a4"))))

(defun neomoon-board-tree-test--descs (rows)
  "The :desc of each of ROWS after two dots a level of its :depth."
  (mapcar (lambda (row) (concat (apply #'concat (make-list (or (plist-get row :depth) 0) ".."))
                                (plist-get row :desc)))
          rows))

(ert-deftest neomoon-board-tree-reads-the-parent-agent ()
  (let ((a2 (nth 2 (neomoon-board-tree-test--tasks))))
    (should (equal "a1" (plist-get a2 :parent-agent)))
    (should (plist-get a2 :running))
    (should-not (plist-get (nth 3 (neomoon-board-tree-test--tasks)) :running))))

(ert-deftest neomoon-board-tree-container-session-agents-and-done ()
  (should (equal '("claude-manager" "🧮 Tally" "..lead" "....helper" "..2 done ›")
                 (neomoon-board-tree-test--descs
                  (neomoon-board-tree-rows (neomoon-board-tree (neomoon-board-tree-test--tasks)))))))

(ert-deftest neomoon-board-tree-open-done-lists-the-finished-oldest-first ()
  (let* ((tasks (neomoon-board-tree-test--tasks))
         (rows (neomoon-board-tree-rows (neomoon-board-tree tasks)
                                        (list (concat neomoon-board-tree-test--dir "s1.jsonl")))))
    (should (equal '("claude-manager" "🧮 Tally" "..lead" "....helper" "..2 done ⌄"
                     "....research two" "....review one")
                   (neomoon-board-tree-test--descs rows)))
    (should (equal "🧮" (plist-get (nth 2 rows) :emoji)))
    (should (eq 'done (plist-get (nth 4 rows) :kind)))
    (should (= 2 (plist-get (nth 4 rows) :count)))))

(ert-deftest neomoon-board-tree-running-first-and-orphans-under-other ()
  (let ((rows (neomoon-board-tree-rows
               (neomoon-board-tree
                (list (list :kind 'main :role 'mechanic :desc "Bolt" :running t :transcript "/m/b.jsonl")
                      (list :kind 'subagent :id "x" :desc "old done" :started 1 :transcript "/m/b/subagents/agent-x.jsonl")
                      (list :kind 'subagent :id "y" :desc "new running" :started 2 :running t
                            :transcript "/m/b/subagents/agent-y.jsonl")
                      (list :kind 'job :desc "build" :running t))))))
    (should (equal '("claude-mechanic" "Bolt" "..new running" "..1 done ›" "other" "..build")
                   (neomoon-board-tree-test--descs rows)))))

(ert-deftest neomoon-board-tree-finished-parent-of-a-running-agent-stays-up ()
  (let ((rows (neomoon-board-tree-rows
               (neomoon-board-tree
                (list (list :kind 'main :desc "T" :running t :transcript "/p/s.jsonl")
                      (list :kind 'subagent :id "p" :desc "parent" :transcript "/p/s/subagents/agent-p.jsonl")
                      (list :kind 'subagent :id "k" :desc "kid" :parent-agent "p" :running t
                            :transcript "/p/s/subagents/agent-k.jsonl"))))))
    (should (equal '("other" "T" "..parent" "....kid") (neomoon-board-tree-test--descs rows)))))

(ert-deftest neomoon-board-tree-container-takes-the-role-name ()
  "The container line shows the role's display name, else the container's."
  (let ((neomoon-board-tree-containers '((alpha . "box-a") (beta . "box-b"))))
    (should (equal '("Ann" "box-b")
                   (mapcar (lambda (node) (plist-get (plist-get node :task) :desc))
                           (neomoon-board-tree
                            (list (list :kind 'main :role 'alpha :name "Ann" :transcript "/a/s.jsonl")
                                  (list :kind 'main :role 'beta :transcript "/b/s.jsonl"))))))))

;;; neomoon-board-tree-test.el ends here
