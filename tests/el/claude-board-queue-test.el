;;; claude-board-queue-test.el --- ERT: the work queue's order and keys -*- lexical-binding: t -*-

(require 'ert)
(require 'claude-board-queue)

(defun claude-board-queue-test--entry (id state &optional order)
  (list :id id :state state :order (or order :null) :repo "r" :title (format "T%d" id) :closed :null))

(ert-deftest claude-board-queue-next-in-order ()
  (should (equal '(2 1)
                 (mapcar (lambda (e) (plist-get e :id))
                         (claude-board-queue-next
                          (list (claude-board-queue-test--entry 1 "NEXT" 2)
                                (claude-board-queue-test--entry 2 "NEXT" 1)
                                (claude-board-queue-test--entry 3 "TODO")
                                (claude-board-queue-test--entry 6 "DONE")))))))

(ert-deftest claude-board-queue-has-no-done-today ()
  (should-not (fboundp 'claude-board-queue-sections))
  (should-not (fboundp 'claude-board-queue-rows)))

(ert-deftest claude-board-queue-actions-write-the-tracker ()
  (let* ((file (make-temp-file "tracker" nil ".org"))
         (process-environment (cons (concat "TRACKER_FILE=" file) process-environment))
         (claude-board-queue--entries nil)
         (redraws 0)
         (claude-board-queue-changed-hook (list (lambda () (cl-incf redraws)))))
    (unwind-protect
        (progn
          (with-temp-file file
            (insert "#+TODO: TODO NEXT DOING WAIT | DONE DROP\n* r\n"
                    "** NEXT A\n   :PROPERTIES:\n   :ID:       1\n   :END:\n"
                    "** NEXT B\n   :PROPERTIES:\n   :ID:       2\n   :END:\n"))
          (claude-board-queue--read)
          (cl-letf (((symbol-function 'neomoon-layout-detail-open) #'ignore)
                    ((symbol-function 'yes-or-no-p) (lambda (_) t))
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
                                            (append (claude-tracker-next file) nil))))
              (erase-buffer)
              (insert (propertize "x\n" 'claude-board-queue (list :id 1 :state "NEXT" :title "A")))
              (goto-char (point-min)) (claude-board-queue-drop)
              (should (equal '(2) (mapcar (lambda (e) (plist-get e :id))
                                          (append (claude-tracker-next file) nil))))
              (should (> redraws 3)))))
      (delete-file file))))
