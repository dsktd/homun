;;; neomoon-next-test.el --- ERT for the Next view -*- lexical-binding: t -*-

(require 'ert)
(require 'neomoon-next)
(require 'neomoon-picker)

(defun neomoon-next-test--entry (id state &rest more)
  (append (list :id id :state state :order id :repo "r" :title (format "Title %d" id)) more))

(defmacro neomoon-next-test--with (entries taken &rest body)
  "BODY with the queue cache ENTRIES and TAKEN ids running, the Next buffer fresh."
  (declare (indent 2))
  `(let ((claude-board-queue--entries ,entries)
         (claude-board-queue--watch t)
         (neomoon-next-taken-functions nil))
     (cl-letf (((symbol-function 'neomoon-next--taken-ids) (lambda () ,taken)))
       (when-let* ((b (get-buffer neomoon-next-buffer-name))) (kill-buffer b))
       (unwind-protect (progn ,@body)
         (when-let* ((b (get-buffer neomoon-next-buffer-name))) (kill-buffer b))))))

(ert-deftest neomoon-next-shows-next-entries-not-taken ()
  (neomoon-next-test--with
      (list (neomoon-next-test--entry 1 "NEXT" :agent "researcher" :model "claude-opus-5-5")
            (neomoon-next-test--entry 2 "NEXT" :owner "mechanic")
            (neomoon-next-test--entry 3 "TODO")
            (neomoon-next-test--entry 4 "NEXT"))
      '(4)
    (with-current-buffer (neomoon-next-buffer)
      (let ((text (buffer-string)))
        (should (string-match-p "#1 +manager +researcher claude-opus-5-5 · Title 1" text))
        (should (string-match-p "#2 +mechanic +Title 2" text))
        (should-not (string-match-p "Title 3\\|Title 4" text)))
      (should (eq 'neomoon-next-mode major-mode))
      (should truncate-lines))))

(ert-deftest neomoon-next-keys-are-the-queue-keys ()
  (neomoon-next-test--with (list (neomoon-next-test--entry 1 "NEXT")) nil
    (with-current-buffer (neomoon-next-buffer)
      (goto-char (point-min))
      (should (eql 1 (plist-get (claude-board-queue-item-at) :id)))
      (let ((map (get-text-property (point) 'keymap)))
        (dolist (k '(("M-k" . claude-board-queue-move-up) ("M-j" . claude-board-queue-move-down)
                     ("M-<up>" . claude-board-queue-move-up) ("M-<down>" . claude-board-queue-move-down)
                     ("S" . claude-board-queue-go) ("x" . claude-board-queue-drop)
                     ("P" . claude-board-queue-prepare) ("RET" . claude-board-queue-open)))
          (should (eq (cdr k) (lookup-key map (kbd (car k))))))))))

(ert-deftest neomoon-next-taken-runs-the-hook-before-the-line-goes ()
  (let ((taken nil) seen)
    (neomoon-next-test--with
        (list (neomoon-next-test--entry 1 "NEXT") (neomoon-next-test--entry 2 "NEXT")) taken
      (with-current-buffer (neomoon-next-buffer)
        (add-hook 'neomoon-next-taken-functions
                  (lambda (id pos) (push (list id pos (string-match-p "Title 2" (buffer-string))) seen)))
        (setq taken '(2))
        (neomoon-next-draw)
        ;; the line was still there when the hook ran; no window shows it, so no position
        (should (equal '((2 nil 0)) (mapcar (lambda (s) (list (nth 0 s) (nth 1 s) (and (nth 2 s) 0))) seen)))
        (should-not (string-match-p "Title 2" (buffer-string)))
        ;; a dropped entry leaves without the hook
        (setq seen nil claude-board-queue--entries (list (neomoon-next-test--entry 1 "DROP")))
        (neomoon-next-draw)
        (should-not seen)))))

(ert-deftest neomoon-next-is-a-picker-view ()
  (let ((neomoon-apps--table (cons '(next :hooks ((picker-views . neomoon-next-picker-entry)))
                                   neomoon-apps--table)))
    (neomoon-next-test--with nil nil
      (let ((entry (assoc "Next" (neomoon-picker--entries))))
        (should entry)
        (should (equal neomoon-next-buffer-name (buffer-name (funcall (nth 2 entry)))))))))

