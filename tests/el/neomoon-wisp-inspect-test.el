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

(ert-deftest neomoon-wisp-inspect-card-has-who-state-mood-why-and-merged-recent ()
  (let* ((w (plist-put (neomoon-wisp-inspect-test--wisp) :rgb [1.0 0.0 0.0]))
         (neomoon-wisp--agents '(("a1" :type "general-purpose")))
         (c (neomoon-wisp-inspect--card w)))
    (should (equal (plist-get c :role) "general-purpose"))
    (should (equal (car (plist-get c :state)) "moving"))
    (should (string-match-p "\\`shy, [34][0-9]s left" (cdr (plist-get c :mood))))
    (should (string-match-p "\\`Cause 0, 0s ago\\.\\'" (plist-get c :why)))
    ;; work, then seven pointer causes (one of them x4) merge into one named by its kind
    (let ((events (plist-get c :events)))
      (should (equal (mapcar #'car events) '(work pointer)))
      (should (equal (nth 1 (nth 1 events)) "pointer"))
      (should (= (nth 2 (nth 1 events)) 10)))
    (with-temp-buffer
      (setq neomoon-wisp-inspect--closed nil)
      (neomoon-wisp-inspect--insert c)
      (should (string-match-p "◉ a1 general-purpose" (buffer-string)))
      (should (string-match-p "pointer x10" (buffer-string)))
      (should-not (string-match-p "[0-9]+,[0-9]+" (buffer-string))))))

(ert-deftest neomoon-wisp-inspect-without-causes-says-so ()
  (let ((c (neomoon-wisp-inspect--card (list :id "manager" :slot 3 :to '(1 . 1)))))
    (should (equal (plist-get c :why) "Nothing noted yet."))
    (should-not (plist-get c :events))))

(ert-deftest neomoon-wisp-inspect-hover-is-a-shader-outline-not-a-popup ()
  (should (string-match-p "hover = 1.0 - smoothstep" neomoon-wisp--shader))
  (should (string-match-p "col = col \\+ .*hover" neomoon-wisp--shader))
  (should-not (fboundp 'neomoon-wisp-inspect--moved))
  (should-not (memq 'neomoon-wisp-inspect--moved neomoon-wisp-pointer-hook)))

(ert-deftest neomoon-wisp-inspect-all-lists-every-wisp-and-folds ()
  (let ((neomoon-wisp--wisps (list (neomoon-wisp-inspect-test--wisp)
                                   (list :id "manager" :slot 3 :to '(1 . 1)))))
    (cl-letf (((symbol-function 'pop-to-buffer) #'ignore))
      (neomoon-wisp-inspect-all))
    (with-current-buffer "*wisps*"
      (should (string-match-p "a1" (buffer-string)))
      (should (string-match-p "manager" (buffer-string)))
      (goto-char (point-min)) (search-forward "a1")
      (neomoon-wisp-inspect-toggle)
      (should (equal neomoon-wisp-inspect--closed '("a1")))
      (should (text-property-any (point-min) (point-max) 'invisible t))
      (kill-buffer))))

;;; neomoon-wisp-inspect-test.el ends here
