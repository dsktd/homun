;;; neomoon-wisp-inspect-test.el --- ERT for the wisp inspector -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -L container/emacs/apps -L container/emacs/widgetry -l tests/el/neomoon-wisp-inspect-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'cl-lib)
(require 'neomoon-wisp-inspect)
(setq neomoon-wisp-cause-log-file nil)  ; tests never write the real behaviour log

(defun neomoon-wisp-inspect-test--wisp ()
  (let ((now (float-time)))
    (list :id "a1" :slot 1 :to '(120 . 80) :mv 3 :agent t
          :persona (list :recipe '(:name "shy") :until (+ now 40))
          :causes (cl-loop for i from 0 to 7
                           collect (list :time (- now i) :sym (if (= i 0) 'work 'pointer)
                                         :text (format "cause %d" i) :n (if (= i 3) 4 1))))))

(ert-deftest neomoon-wisp-inspect-text-answers-who-doing-why-mood-recent ()
  (let* ((w (neomoon-wisp-inspect-test--wisp))
         (neomoon-wisp--agents '(("a1" :type "general-purpose")))
         (lines (neomoon-wisp-inspect-lines w)))
    (should (string-match-p "\\`who: .*general-purpose.*a1" (nth 0 lines)))
    (should (string-match-p "working along lines, target 120,80" (nth 1 lines)))
    (should (string-match-p "\\`why: work: cause 0 (0s ago)" (nth 2 lines)))
    (should (string-match-p "\\`mood: shy, [34][0-9]s left" (nth 3 lines)))
    ;; recent: exactly five changes, newest first, a repeat shows its count
    (should (= (length (nthcdr 5 lines)) 5))
    (should (string-match-p "work: cause 0" (nth 5 lines)))
    (should (seq-some (lambda (l) (string-match-p "(x4)" l)) lines))))

(ert-deftest neomoon-wisp-inspect-without-causes-says-so ()
  (let ((lines (neomoon-wisp-inspect-lines (list :id "manager" :slot 3 :to '(1 . 1)))))
    (should (string-match-p "nothing noted yet" (nth 2 lines)))
    (should (equal (car (last lines)) "  none"))))

(ert-deftest neomoon-wisp-inspect-hover-is-a-shader-outline-not-a-popup ()
  (should (string-match-p "hover = 1.0 - smoothstep" neomoon-wisp--shader))
  (should (string-match-p "col = col \\+ .*hover" neomoon-wisp--shader))
  (should-not (fboundp 'neomoon-wisp-inspect--moved))
  (should-not (memq 'neomoon-wisp-inspect--moved neomoon-wisp-pointer-hook)))

(ert-deftest neomoon-wisp-inspect-all-lists-every-wisp ()
  (let ((neomoon-wisp--wisps (list (neomoon-wisp-inspect-test--wisp)
                                   (list :id "manager" :slot 3 :to '(1 . 1)))))
    (cl-letf (((symbol-function 'pop-to-buffer) #'ignore))
      (neomoon-wisp-inspect-all))
    (with-current-buffer "*wisps*"
      (should (string-match-p "who: .*a1" (buffer-string)))
      (should (string-match-p "who: .*manager" (buffer-string))))))

;;; neomoon-wisp-inspect-test.el ends here
