;;; neomoon-agent-steps-test.el --- ERT for the phone's agent steps -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -L container/emacs/widgetry -l tests/el/neomoon-agent-steps-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'neomoon-agent-steps)

(defconst neomoon-agent-steps-test--json
  "{\"id\":\"a2a9621589fa78630\",\"rev\":\"9-1\",\"title\":\"Fix it\",\"type\":\"implementer\",\"model\":\"m1\",\"start\":1000,\"last\":1060,\"done\":false,\"brief\":[\"a\",\"b\",\"c\",\"d\",\"e\"],\"current\":\"Bash: List files\",\"steps\":[{\"tool\":\"Bash\",\"arg\":\"List files\"},{\"tool\":\"Read\"},{\"text\":\"Reading first.\"}]}")

(ert-deftest neomoon-agent-steps-parse-and-lines ()
  (let ((s (neomoon-agent-steps-parse neomoon-agent-steps-test--json)))
    (should (equal (neomoon-agent-steps-lines s)
                   '("Bash: List files" "Read" "“Reading first.”")))
    (should (equal (neomoon-agent-steps-header s 1072)
                   '("implementer · m1" "running 1m" "active 12s ago")))
    (should-not (neomoon-agent-steps-same-p s))
    (should (neomoon-agent-steps-same-p (neomoon-agent-steps-parse "{\"same\":true}")))))

(ert-deftest neomoon-agent-steps-brief-fold ()
  (let ((s (neomoon-agent-steps-parse neomoon-agent-steps-test--json)))
    (should (equal (neomoon-agent-steps-brief s nil) '(("a" "b" "c") . 2)))
    (should (equal (neomoon-agent-steps-brief s t) '(("a" "b" "c" "d" "e") . 0)))))

(ert-deftest neomoon-agent-steps-brief-vector ()
  (let ((s (list :brief ["a" "b" "c" "d"])))
    (should (equal (neomoon-agent-steps-brief s t) '(("a" "b" "c" "d") . 0)))
    (should (equal (neomoon-agent-steps-brief s nil) '(("a" "b" "c") . 1)))
    (with-temp-buffer
      (neomoon-agent-steps-insert s t #'ignore nil 5000)
      (should (string-match-p "Brief\na\nb\nc\nd" (buffer-string))))))

(ert-deftest neomoon-agent-steps-done-header ()
  (let ((s (neomoon-agent-steps-parse
            "{\"start\":1000,\"last\":1130,\"done\":true,\"report\":\"All done.\"}")))
    (should (equal (neomoon-agent-steps-header s 5000) '("took 2m")))
    (with-temp-buffer
      (neomoon-agent-steps-insert s nil #'ignore nil 5000)
      (should (string-match-p "Final report\n.*All done" (buffer-string))))))

(provide 'neomoon-agent-steps-test)
;;; neomoon-agent-steps-test.el ends here
