;;; claude-board-queue-test.el --- ERT: the board's work queue sections and keys -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -L container/emacs/widgetry -l tests/el/claude-board-queue-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'claude-board-queue)

(defun claude-board-queue-test--entry (id state &optional order repo closed)
  (list :id id :state state :order (or order :null) :repo (or repo "r") :title (format "T%d" id)
        :closed (or closed :null)))

(ert-deftest claude-board-queue-sections-order-and-group ()
  (let* ((today (format-time-string "[%Y-%m-%d %a]"))
         (sections (claude-board-queue-sections
                    (list (claude-board-queue-test--entry 1 "NEXT" 2)
                          (claude-board-queue-test--entry 2 "NEXT" 1)
                          (claude-board-queue-test--entry 6 "DONE" nil nil today)
                          (claude-board-queue-test--entry 7 "DONE" nil nil "[2020-01-01 Wed]")))))
    (should (equal '(2 1) (mapcar (lambda (e) (plist-get e :id)) (alist-get 'next sections))))
    (should-not (assq 'done sections))))

(ert-deftest claude-board-queue-insert-has-no-done-today ()
  (let ((entries (list (claude-board-queue-test--entry 1 "NEXT" 1)
                       (claude-board-queue-test--entry 6 "DONE" nil nil (format-time-string "[%Y-%m-%d %a]")))))
    (let ((claude-board-queue--open '(done)))
      (with-temp-buffer
        (claude-board-queue-insert entries)
        (should-not (string-match-p "DONE TODAY\\|T6" (buffer-string)))))))

(ert-deftest claude-board-queue-next-entries-are-greyed-agent-rows ()
  (let* ((claude-board-queue--entries
          (list (append (claude-board-queue-test--entry 1 "NEXT" 2) (list :agent "researcher"))
                (append (claude-board-queue-test--entry 2 "NEXT" 1) (list :go t :model "claude-opus-5-5"))
                (claude-board-queue-test--entry 3 "TODO")))
         (rows (claude-board-queue-rows)))
    (should (eq 'container (plist-get (car rows) :kind)))
    (should (equal "QUEUED (2)" (plist-get (car rows) :desc)))
    (should (equal '(2 1) (mapcar (lambda (r) (plist-get (plist-get r :entry) :id)) (cdr rows))))
    (should (equal "researcher" (plist-get (nth 2 rows) :type)))
    (should (equal "implementer" (plist-get (nth 1 rows) :type)))
    (cl-letf (((symbol-function 'claude-board--task-cell) (lambda (task) (plist-get task :desc))))
      (let ((go (claude-board-queue-row-cells (nth 1 rows)))
            (queued (claude-board-queue-row-cells (nth 2 rows))))
        (should (string-match-p "go 1" (nth 8 go)))
        (should (string-match-p "queued 2" (nth 8 queued)))
        (should (eq 'shadow (car (ensure-list (get-text-property 0 'face (nth 0 queued))))))))
    (with-temp-buffer
      (insert (propertize "row\n" 'claude-board-task (nth 1 rows)))
      (goto-char (point-min))
      (should (eql 2 (plist-get (claude-board-queue-item-at) :id))))))

(ert-deftest claude-board-queue-actions-write-the-tracker ()
  (let* ((file (make-temp-file "tracker" nil ".org"))
         (process-environment (cons (concat "TRACKER_FILE=" file) process-environment))
         (claude-board-queue--entries nil))
    (unwind-protect
        (progn
          (with-temp-file file
            (insert "#+TODO: TODO NEXT DOING WAIT | DONE DROP\n* r\n"
                    "** NEXT A\n   :PROPERTIES:\n   :ID:       1\n   :END:\n"
                    "** NEXT B\n   :PROPERTIES:\n   :ID:       2\n   :END:\n"))
          (claude-board-queue--read)
          (cl-letf (((symbol-function 'claude-board--refresh) #'ignore)
                    ((symbol-function 'neomoon-layout-detail-open) #'ignore)
                    (claude-board-queue-brief-dir (make-temp-file "briefs" t)))
            (with-temp-buffer
              (dolist (id '(1 2))
                (insert (propertize "x\n" 'claude-board-queue (list :id id :state "NEXT" :title "T"
                                                                    :repo "r"))))
              (goto-char (point-min)) (claude-board-queue-prepare)
              (goto-char (point-min)) (forward-line 1) (claude-board-queue-prepare)
              (should (equal '(1 2) (mapcar (lambda (e) (plist-get e :id))
                                            (append (claude-tracker-next file) nil))))
              (let ((one (aref (claude-tracker-next file) 0)))
                (should (equal "implementer" (plist-get one :agent)))
                (should (string-match-p "task: 1" (plist-get one :brief)))
                (should (file-exists-p (plist-get one :brief-file))))
              (erase-buffer)
              (insert (propertize "x\n" 'claude-board-queue (list :id 2 :state "NEXT")))
              (goto-char (point-min)) (claude-board-queue-go)
              (should (equal '(2 1) (mapcar (lambda (e) (plist-get e :id))
                                            (append (claude-tracker-next file) nil))))
              (claude-tracker-move file 1 "top")
              (erase-buffer)
              (insert (propertize "x\n" 'claude-board-queue (list :id 2 :state "NEXT")))
              (goto-char (point-min)) (claude-board-queue-move-up)
              (should (equal '(2 1) (mapcar (lambda (e) (plist-get e :id))
                                            (append (claude-tracker-next file) nil)))))))
      (delete-file file))))
