;;; claude-board-peek-test.el --- ERT for TAB on a board row: the peek under it -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -l tests/el/claude-board-peek-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'cl-lib)
(require 'claude-board)
(require 'claude-agent-info)
(require 'evil)

(defun claude-board-test--rows (task other)
  "Insert two tagged rows for TASK and OTHER; point on the first."
  (insert (propertize "row one\n" 'claude-board-task task)
          (propertize "row two\n" 'claude-board-task other))
  (goto-char (point-min)))

(defun claude-board-test--peeks ()
  (seq-filter (lambda (o) (overlay-get o 'claude-board-peek)) (overlays-in (point-min) (point-max))))

(ert-deftest claude-board-peek-toggles-showing-and-folding ()
  (let ((a (list :id "aaaaaaaa1" :transcript "/x/a.jsonl"))
        (b (list :id "bbbbbbbb2" :transcript "/x/b.jsonl")))
    (cl-letf (((symbol-function 'claude-agent-info-peek)
               (lambda (file &rest _)
                 (list :text "First line of the last output. It goes on for a while so that it wraps."
                       :tools (list (concat "Read: " file) "Edit: f.el" "Bash: ls"))))
              ;; the draw reads the cache, never the file
              ((symbol-function 'claude-agent-info-peek-cached)
               (lambda (file) (claude-agent-info-peek file)))
              ((symbol-function 'claude-board--chars) (lambda () 40)))
      (with-temp-buffer
        (claude-board-test--rows a b)
        (cl-letf (((symbol-function 'claude-board--task-at-point) (lambda () a)))
          (claude-board-toggle-peek)
          (let* ((peeks (claude-board-test--peeks))
                 (string (overlay-get (car peeks) 'before-string))
                 (text (substring-no-properties string)))
            (should (= 1 (length peeks)))
            ;; under the first row, not the second
            (should (= (overlay-start (car peeks)) (line-end-position)))
            (should (string-match-p "First line of the last" text))
            ;; wrapped to the window, a few lines
            (should (> (length (split-string text "\n" t)) 4))
            (dolist (line (split-string text "\n" t)) (should (<= (string-width line) 40)))
            (should (eq 'shadow (get-text-property 5 'face string)))
            ;; the last three tool calls
            (should (string-match-p "Read: /x/a.jsonl" text))
            (should (string-match-p "Edit: f.el" text))
            (should (string-match-p "Bash: ls" text)))
          ;; another row opens its own; the first stays
          (cl-letf (((symbol-function 'claude-board--task-at-point) (lambda () b)))
            (forward-line 1)
            (claude-board-toggle-peek)
            (should (= 2 (length (claude-board-test--peeks)))))
          ;; TAB on the first row folds it again, the second stays
          (goto-char (point-min))
          (claude-board-toggle-peek)
          (should (= 1 (length (claude-board-test--peeks))))
          ;; a redraw (the buffer erased and written again) brings the open peek back
          (let ((inhibit-read-only t)) (erase-buffer) (claude-board-test--rows a b))
          (claude-board--peek-apply)
          (should (= 1 (length (claude-board-test--peeks)))))))))

(ert-deftest claude-agent-info-peek-reads-the-cache-not-the-file ()
  "The peek is the last output and the last three tool calls, read once while the
file is as it was."
  (let ((file (make-temp-file "peek" nil ".jsonl")) (reads 0)
        (claude-agent-info--incr (make-hash-table :test #'equal)))
    (unwind-protect
        (progn
          (with-temp-file file
            (dolist (n '("one" "two" "three" "four"))
              (insert (format "{\"type\":\"assistant\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"tool_use\",\"id\":\"%s\",\"name\":\"Read\",\"input\":{\"file_path\":\"/%s\"}}]}}\n" n n)))
            (insert "{\"type\":\"assistant\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"All done here.\"}]}}\n"))
          (let ((orig (symbol-function 'claude-agent-info--records)))
            (cl-letf (((symbol-function 'claude-agent-info--records)
                       (lambda (&rest args) (cl-incf reads) (apply orig args))))
              (let ((peek (claude-agent-info-peek file)))
                (should (equal "All done here." (plist-get peek :text)))
                (should (= 3 (length (plist-get peek :tools))))
                (should (string-match-p "four" (car (last (plist-get peek :tools)))))
                (should-not (string-match-p "one" (string-join (plist-get peek :tools) " "))))
              (claude-agent-info-peek file)
              (claude-agent-info-peek file)
              (should (= 1 reads)))))
      (delete-file file))))

(ert-deftest claude-board-tab-is-bound-and-in-the-menu ()
  (should (eq 'claude-board-toggle-peek (lookup-key claude-board-mode-map (kbd "TAB"))))
  (should (eq 'claude-board-toggle-peek (lookup-key claude-board-row-map (kbd "TAB"))))
  (should (eq 'claude-board-toggle-peek
              (lookup-key (evil-get-auxiliary-keymap claude-board-mode-map 'normal) (kbd "TAB"))))
  (should (string-match-p "claude-board-toggle-peek"
                          (format "%S" (get 'neomoon-menu-board 'transient--layout)))))

(provide 'claude-board-peek-test)
;;; claude-board-peek-test.el ends here
