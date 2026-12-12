;;; nm-modal-test.el --- leave, enter, search and select in a transcript -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)
(require 'nm-modal)
(require 'nm-test-stub)

(defconst nm-modal-test--doc
  (concat "{\"session\":{\"v\":1},\"turns\":[{\"id\":\"t1\",\"started\":1}],\"blocks\":["
          "{\"id\":\"u0\",\"turn\":\"t1\",\"type\":\"user\",\"text\":\"find the apple\"},"
          "{\"id\":\"a1\",\"turn\":\"t1\",\"type\":\"text\",\"text\":\"An apple, then apple pie.\"}]}")
  "A session of one turn whose text says apple three times.")

(defmacro nm-modal-test--with (&rest body)
  "Run BODY in the transcript of role r on the stub owner."
  (declare (indent 0))
  `(let ((nm-root (make-temp-file "nmmodal" t))
         (nm-op--inflight (make-hash-table :test #'equal))
         (nm-op--watched (make-hash-table :test #'equal))
         (nm-view--live nil) (kill-ring nil) (search-ring nil))
     (unwind-protect
         (nm-stub-with
           (setq nm-stub-answer #'nm-stub-owner)
           (nm-stub-join sock nm-modal-test--doc)
           (unwind-protect
               (with-current-buffer (nm-transcript-open "r")
                 (transient-mark-mode 1)
                 ,@body)
             (when (get-buffer "*nm:transcript r*") (kill-buffer "*nm:transcript r*"))))
       (delete-directory nm-root t))))

(ert-deftest nm-modal-leave-drops-the-region-then-goes-to-the-node-start ()
  (nm-modal-test--with
    (goto-char (+ 3 (nm-view-pos "a1")))
    (nm-modal-select)
    (should (region-active-p))
    (nm-modal-leave)
    (should-not (region-active-p))
    (nm-modal-leave)
    (should (= (point) (nm-view-pos "a1")))
    (nm-modal-leave)
    (should (= (point) (nm-view-pos "a1")))))

(ert-deftest nm-modal-enter-opens-the-row-and-leave-folds-it ()
  (nm-modal-test--with
    (goto-char (nm-view-pos "a1"))
    (nm-modal-enter)
    (should (alist-get 'a1 (nm-get "ui/folds")))
    (nm-modal-leave)
    (should-not (alist-get 'a1 (nm-get "ui/folds")))))

(ert-deftest nm-modal-search-repeats-forward-and-back ()
  (nm-modal-test--with
    (should-error (nm-modal-search-next) :type 'user-error)
    (push "apple" search-ring)
    (goto-char (point-min))
    (nm-modal-search-next)
    (should (looking-at "apple"))
    (let ((first (point)))
      (nm-modal-search-next)
      (should (> (point) first))
      (should (looking-at-p "apple"))
      (nm-modal-search-previous)
      (should (< (point) (1+ first))))))

(ert-deftest nm-modal-select-line-and-copy ()
  (nm-modal-test--with
    (should-error (nm-modal-copy) :type 'user-error)
    (goto-char (nm-view-pos "a1"))
    (nm-modal-select-line)
    (should (= (region-beginning) (line-beginning-position)))
    (should (= (region-end) (line-end-position)))
    (let ((line (buffer-substring-no-properties (line-beginning-position) (line-end-position))))
      (nm-modal-copy)
      (should (equal (substring-no-properties (car kill-ring)) line)))))

(ert-deftest nm-modal-prompt-keys-step-between-the-users-messages ()
  (nm-modal-test--with
    (goto-char (nm-view-pos "a1"))
    (nm-modal-previous-prompt)
    (should (= (point) (nm-view-pos "u0")))
    (should-error (nm-modal-previous-prompt) :type 'user-error)
    (should (= (point) (nm-view-pos "u0")))
    (should-error (nm-modal-next-prompt) :type 'user-error)
    (should (= (point) (nm-view-pos "u0")))))

(ert-deftest nm-modal-keys-are-on-the-transcript ()
  (let ((map (nm-view-keymap 'transcript)))
    (dolist (b '(("<escape>" . nm-modal-leave) ("RET" . nm-modal-enter)
                 ("/" . isearch-forward) ("n" . nm-modal-search-next)
                 ("N" . nm-modal-search-previous) ("v" . nm-modal-select)
                 ("V" . nm-modal-select-line) ("y" . nm-modal-copy)
                 ("M-j" . nm-modal-next-prompt) ("M-k" . nm-modal-previous-prompt)))
      (should (eq (keymap-lookup map (car b)) (cdr b))))))

;;; nm-modal-test.el ends here
