;;; neomoon-sync-spinner-test.el --- ERT for the sync cue's model -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -L container/emacs/widgetry -l tests/el/neomoon-sync-spinner-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'neomoon-sync-spinner)

(ert-deftest neomoon-sync-begin-and-finish ()
  (should (equal '(checking . 0) (neomoon-sync-begin nil 'checking)))
  (should (equal '(updating . 0) (neomoon-sync-begin '(synced . 3) 'updating)))
  (should (equal '(updating . 4) (neomoon-sync-begin '(updating . 4) 'checking)))
  (should (equal '(synced . 0) (neomoon-sync-finish nil 'ok)))
  (should (equal '(dot) (neomoon-sync-finish nil 'changed)))
  (should (equal '(failed) (neomoon-sync-finish nil 'error))))

(ert-deftest neomoon-sync-spinner-frames-wrap ()
  (let ((s '(checking . 0)) (n (length neomoon-sync-frames)))
    (dotimes (_ n) (setq s (neomoon-sync-tick s)))
    (should (equal '(checking . 0) s))
    (should (string-match-p "Checking…" (neomoon-sync-render '(checking . 3))))
    (should (string-match-p "Updating…" (neomoon-sync-render '(updating . 3))))))

(ert-deftest neomoon-sync-synced-holds-fades-and-ends ()
  (let ((s '(synced . 0)) (steps nil) (ticks 0))
    (while s
      (push (neomoon-sync-fade-step s) steps)
      (setq s (neomoon-sync-tick s) ticks (1+ ticks)))
    (should (= ticks (+ neomoon-sync-hold neomoon-sync-fade)))
    (setq steps (nreverse steps))
    (should (cl-every #'zerop (seq-take steps neomoon-sync-hold)))
    (should (equal '(1 2 3 4 5) (seq-drop steps neomoon-sync-hold)))))

(ert-deftest neomoon-sync-blend-moves-toward-background ()
  (should (equal "#000000" (neomoon-sync-blend "#000000" "#ffffff" 0 5)))
  (should (equal "#ffffff" (neomoon-sync-blend "#000000" "#ffffff" 5 5)))
  (let ((c (neomoon-sync-render `(synced . ,(+ neomoon-sync-hold 2)) "#000000" "#ffffff")))
    (should (equal (get-text-property 0 'face c) '(:foreground "#999999")))))

(ert-deftest neomoon-sync-static-states-need-no-timer ()
  (should (neomoon-sync-animated-p '(checking . 0)))
  (should (neomoon-sync-animated-p '(synced . 0)))
  (dolist (s '(nil (dot) (failed))) (should-not (neomoon-sync-animated-p s)))
  (should (string-match-p "Check failed" (neomoon-sync-render '(failed))))
  (should-not (neomoon-sync-render nil)))

(ert-deftest neomoon-sync-timer-runs-only-while-animated ()
  (let ((neomoon-sync--state nil) (neomoon-sync--timer nil))
    (unwind-protect
        (progn
          (neomoon-sync--set '(checking . 0))
          (should (timerp neomoon-sync--timer))
          (let ((t1 neomoon-sync--timer))
            (neomoon-sync--set (neomoon-sync-begin '(checking . 2) 'updating))
            (should (eq t1 neomoon-sync--timer)))
          (neomoon-sync--set '(synced . 0))
          (should neomoon-sync--timer)
          (neomoon-sync--set '(dot))
          (should-not neomoon-sync--timer)
          (neomoon-sync--set '(synced . 0))
          (dotimes (_ (+ neomoon-sync-hold neomoon-sync-fade)) (neomoon-sync--tick))
          (should-not neomoon-sync--state)
          (should-not neomoon-sync--timer))
      (neomoon-sync--stop))))

(ert-deftest neomoon-sync-check-advice-sets-result ()
  (let ((neomoon-sync--state nil) (neomoon-sync--timer nil) seen)
    (unwind-protect
        (progn
          (neomoon-sync--around-check (lambda (done) (should (eq 'checking (car neomoon-sync--state)))
                                        (funcall done '(:changed 0)))
                                      (lambda (s) (setq seen s)))
          (should (eq 'synced (car neomoon-sync--state)))
          (should (equal '(:changed 0) seen))
          (neomoon-sync--around-check (lambda (done) (funcall done '(:error "x"))) nil)
          (should (equal '(failed) neomoon-sync--state))
          (neomoon-sync--around-check (lambda (done) (funcall done '(:changed 2))) nil)
          (should (equal '(dot) neomoon-sync--state)))
      (neomoon-sync--stop))))
