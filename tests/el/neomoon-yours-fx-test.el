;;; neomoon-yours-fx-test.el --- ERT for the Yours view's moments -*- lexical-binding: t -*-

(require 'ert)
(require 'org)
(require 'neomoon-yours-fx)
(defvar neomoon-neomacs-fx)

(defun neomoon-yours-fx-test--entries (text)
  "The entries of Org TEXT."
  (with-temp-buffer
    (insert text)
    (org-mode)
    (neomoon-yours-fx-entries)))

(defconst neomoon-yours-fx-test--v1
  "* homun\n** TODO one\n   body one\n** TODO two\n   body two\n** TODO three\n* other\n** TODO four\n")
(defconst neomoon-yours-fx-test--v2
  "* homun\n** TODO one\n   body one changed\n** DONE three\n* other\n** TODO four\n** TODO five\n   :PROPERTIES:\n   :AGENT: builder\n   :END:\n")

(ert-deftest neomoon-yours-fx-entries-read-key-state-agent ()
  (let ((e (neomoon-yours-fx-test--entries neomoon-yours-fx-test--v2)))
    (should (equal (mapcar #'car e) '("homun/one" "homun/three" "other/four" "other/five")))
    (should (equal (nth 1 (assoc "homun/three" e)) "DONE"))
    (should (equal (nth 4 (assoc "other/five" e)) "builder"))
    (should (equal (nth 5 (assoc "other/four" e)) "** TODO four"))))

(ert-deftest neomoon-yours-fx-diff-added-changed-done ()
  (let ((ev (neomoon-yours-fx-diff (neomoon-yours-fx-test--entries neomoon-yours-fx-test--v1)
                                    (neomoon-yours-fx-test--entries neomoon-yours-fx-test--v2))))
    (should (equal (sort (mapcar (lambda (x) (cons (car x) (car (nth 2 x)))) ev)
                         (lambda (a b) (string< (cdr a) (cdr b))))
                   '((changed . "homun/one") (changed . "homun/three")
                     (done . "homun/two") (added . "other/five"))))
    (should-not (neomoon-yours-fx-diff (neomoon-yours-fx-test--entries neomoon-yours-fx-test--v1)
                                        (neomoon-yours-fx-test--entries neomoon-yours-fx-test--v1)))))

(ert-deftest neomoon-yours-fx-revert-emits-from-two-file-versions ()
  (let* ((dir (make-temp-file "queues-fx" t))
         (file (expand-file-name "q.org" dir))
         (seen nil))
    (unwind-protect
        (progn
          (with-temp-file file (insert neomoon-yours-fx-test--v1))
          (with-current-buffer (find-file-noselect file)
            (org-mode)
            (neomoon-yours-fx-setup)
            (with-temp-file file (insert neomoon-yours-fx-test--v2))
            (cl-letf (((symbol-function 'neomoon-yours-fx-emit)
                       (lambda (kind _b _pos info) (push (cons kind (car info)) seen))))
              (revert-buffer t t t))
            (kill-buffer)))
      (delete-directory dir t))
    (should (member '(added . "other/five") seen))
    (should (member '(done . "homun/two") seen))
    (should (= 4 (length seen)))))

(ert-deftest neomoon-yours-fx-reduced-motion-only-highlights ()
  (let ((neomoon-neomacs-fx nil) (neomoon-yours-fx--queue nil) (neomoon-yours-fx--playing nil)
        (lit 0) (touched nil))
    (with-temp-buffer
      (insert neomoon-yours-fx-test--v1)
      (org-mode)
      (set-window-buffer (selected-window) (current-buffer))
      (cl-letf (((symbol-function 'pulse-momentary-highlight-region) (lambda (&rest _) (cl-incf lit)))
                ((symbol-function 'neomoon-yours-fx--drop) (lambda (&rest _) (setq touched t)))
                ((symbol-function 'neomoon-yours-fx--after) #'ignore))
        (should-not (neomoon-yours-fx-motion-p (current-buffer)))
        (dolist (kind '(added changed))
          (setq neomoon-yours-fx--playing nil)
          (neomoon-yours-fx-emit kind (current-buffer) 1 (list "homun/one")))
        (should (= lit 2))
        (should-not touched)))))

(ert-deftest neomoon-yours-fx-queue-drops-beyond-the-limit ()
  (let ((neomoon-yours-fx--queue nil) (neomoon-yours-fx--playing t))
    (with-temp-buffer
      (set-window-buffer (selected-window) (current-buffer))
      (dotimes (_ 6) (neomoon-yours-fx-emit 'changed (current-buffer) 1 nil))
      (should (= (length neomoon-yours-fx--queue) neomoon-yours-fx-queue-max)))))

;;; neomoon-yours-fx-test.el ends here
