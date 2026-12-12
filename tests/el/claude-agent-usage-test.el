;;; claude-agent-usage-test.el --- ERT for an agent's token counts and rate -*- coding: utf-8; lexical-binding: t -*-
;; emacs --batch -L container/emacs -l tests/el/claude-agent-usage-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'cl-lib)
(require 'claude-agent-usage)

(defconst claude-agent-usage-test--fixture
  (expand-file-name "agent-usage-fixture.jsonl" (file-name-directory (or load-file-name buffer-file-name))))

(defun claude-agent-usage-test--at (clock)
  "Epoch seconds of CLOCK, \"HH:MM:SS\" of the fixture's day."
  (float-time (date-to-time (format "2026-11-28T%s.000Z" clock))))

(defmacro claude-agent-usage-test--with (file &rest body)
  "Run BODY with FILE bound to a fresh copy of the fixture and an empty cache."
  (declare (indent 1))
  `(let ((,file (make-temp-file "agent-usage" nil ".jsonl"))
         (claude-agent-usage--cache (make-hash-table :test #'equal)))
     (unwind-protect
         (progn (copy-file claude-agent-usage-test--fixture ,file t) ,@body)
       (delete-file ,file))))

(ert-deftest claude-agent-usage-totals-count-each-response-once ()
  "Output and input are summed per API response: the records of one response repeat its
usage (the last is final), cache reads and writes are input, and a tool result that
quotes a usage object is not one."
  (claude-agent-usage-test--with file
    (let ((usage (claude-agent-usage file nil)))
      (should (equal 1000 (nth 0 usage)))                    ; 100 + 300 + 600
      (should (equal (+ 1210 2005 3105) (nth 1 usage))))))   ; input + cache read + cache write

(ert-deftest claude-agent-usage-rate-is-the-last-minute-while-running ()
  (claude-agent-usage-test--with file
    ;; 10:00:35 to 10:01:35 holds the responses of 10:00:40 (300) and 10:01:30 (600)
    (should (equal 15.0 (nth 2 (claude-agent-usage file t (claude-agent-usage-test--at "10:01:35")))))
    ;; 5 s later the 300 left the window; the 50 of 10:01:20 and the 550 after it stay
    (should (equal 10.0 (nth 2 (claude-agent-usage file t (claude-agent-usage-test--at "10:01:45")))))
    ;; an agent that went quiet produces nothing
    (should (equal 0.0 (nth 2 (claude-agent-usage file t (claude-agent-usage-test--at "10:05:00")))))
    ;; younger than the window: over its own age, not a whole minute
    (with-temp-file file
      (insert-file-contents claude-agent-usage-test--fixture)
      (forward-line 3) (delete-region (point) (point-max)))
    (clrhash claude-agent-usage--cache)
    (should (equal 10.0 (nth 2 (claude-agent-usage file t (claude-agent-usage-test--at "10:00:10")))))))

(ert-deftest claude-agent-usage-rate-is-the-run-average-once-finished ()
  (claude-agent-usage-test--with file
    ;; 1000 tokens from the brief at 10:00:00 to the last response at 10:01:30, whenever asked
    (let ((rate (nth 2 (claude-agent-usage file nil (claude-agent-usage-test--at "12:00:00")))))
      (should (< (abs (- rate (/ 1000 90.0))) 0.001)))))

(ert-deftest claude-agent-usage-no-file-or-no-usage-is-nil ()
  (let ((claude-agent-usage--cache (make-hash-table :test #'equal))
        (file (make-temp-file "agent-usage" nil ".jsonl")))
    (unwind-protect
        (progn
          (should-not (claude-agent-usage "/nonexistent/agent-x.jsonl" t))
          (should-not (claude-agent-usage nil t))
          (with-temp-file file (insert "{\"type\":\"user\",\"timestamp\":\"2026-11-28T10:00:00.000Z\"}\n"))
          (should-not (claude-agent-usage file t)))
      (delete-file file))))

(ert-deftest claude-agent-usage-reads-only-the-appended-bytes ()
  "A transcript is read once; after that only what was appended, and nothing at all
while it did not grow.  A line still being written waits for its newline."
  (claude-agent-usage-test--with file
    (let* ((coding-system-for-write 'utf-8-unix) reads
           (size (lambda () (file-attribute-size (file-attributes file))))
           (line (lambda (id out)
                   (format "{\"type\":\"assistant\",\"timestamp\":\"2026-11-28T10:02:00.000Z\",\"message\":{\"id\":\"%s\",\"usage\":{\"input_tokens\":1,\"output_tokens\":%d}}}"
                           id out)))
           (first (funcall size)))
      (advice-add 'insert-file-contents-literally :before
                  (lambda (_file &optional _visit beg end &rest _) (push (list (or beg 0) end) reads))
                  '((name . claude-agent-usage-test)))
      (unwind-protect
          (progn
            (claude-agent-usage file t)
            (should (equal (list (list 0 first)) reads))
            ;; unchanged: not opened again, however often the board draws
            (dotimes (_ 5) (claude-agent-usage file t))
            (should (= 1 (length reads)))
            ;; one whole line and the start of the next
            (write-region (concat (funcall line "msg_4" 40) "\n" (substring (funcall line "msg_5" 7) 0 60))
                          nil file t 'quiet)
            (let ((usage (claude-agent-usage file t)))
              (should (equal (list first (funcall size)) (car reads)))
              (should (equal 1040 (nth 0 usage)))
              (should (equal (+ 1210 2005 3105 1) (nth 1 usage))))
            ;; the rest of that line: read from where the whole lines ended, counted once
            (let ((whole (+ first 1 (string-bytes (funcall line "msg_4" 40)))))
              (write-region (concat (substring (funcall line "msg_5" 7) 60) "\n") nil file t 'quiet)
              (should (equal 1047 (nth 0 (claude-agent-usage file t))))
              (should (equal (list whole (funcall size)) (car reads))))
            (should (= 3 (length reads)))
            ;; a transcript that shrank is another file: counted from its start
            (copy-file claude-agent-usage-test--fixture file t)
            (should (equal 1000 (nth 0 (claude-agent-usage file t))))
            (should (equal 0 (car (car reads)))))
        (advice-remove 'insert-file-contents-literally 'claude-agent-usage-test)))))

(ert-deftest claude-agent-usage-cell-is-fixed-width-and-right-aligned ()
  (let ((plain (lambda (&rest args) (substring-no-properties (apply #'claude-agent-usage-cell args)))))
    (should (equal " 12.3k ↑  34/s" (funcall plain '(12300 1200000 34.2) t)))
    (should (equal "   950 ↑ 3.4/s" (funcall plain '(950 123400 3.44) t)))
    (should (equal "  1.2M ↑ 999/s" (funcall plain '(1234567 9 999.0) t)))
    (should (equal "  123k ↑   0/s" (funcall plain '(123400 9 0.0) t)))
    ;; finished: no live rate
    (should (equal " 12.3k" (string-trim-right (funcall plain '(12300 1200000 34.2) nil))))
    (should-not (string-match-p "/s" (funcall plain '(12300 1200000 34.2) nil)))
    (dolist (usage '((12300 1200000 34.2) (999999 99999999 999.0) (0 0 0.0)))
      (dolist (running '(t nil))
        (should (= claude-agent-usage-cell-width
                   (string-width (claude-agent-usage-cell usage running))))))
    ;; narrow: the count alone
    (should (equal " 12.3k" (funcall plain '(12300 1 34.2) t 'narrow)))
    ;; units are dim
    (let ((cell (claude-agent-usage-cell '(12300 1 34.2) t)))
      (should (eq 'shadow (get-text-property (string-match "k" cell) 'face cell)))
      (should (eq 'shadow (get-text-property (string-match "/s" cell) 'face cell))))
    (should (equal "" (claude-agent-usage-cell nil t)))
    ;; counts never read 1000k or 100.0k
    (should (equal "100k" (claude-agent-usage-count 99960)))
    (should (equal "1.0M" (claude-agent-usage-count 999600)))))

(ert-deftest claude-agent-usage-cell-shows-how-long-a-running-agent-is-quiet ()
  (let ((plain (lambda (&rest args) (substring-no-properties (apply #'claude-agent-usage-cell args)))))
    (should (equal " 12.3k ⏳  40s" (funcall plain '(12300 1 0.0 40) t)))
    (should (equal " 12.3k ⏳   2m" (funcall plain '(12300 1 0.0 120) t)))
    (should (equal " 12.3k ⏳  1h5" (funcall plain '(12300 1 0.0 3900) t)))
    ;; active: the rate stays
    (should (equal " 12.3k ↑  34/s" (funcall plain '(12300 1 34.2 nil) t)))
    (should (equal " 12.3k ↑  34/s" (funcall plain '(12300 1 34.2 5) t)))
    ;; no output yet, finished and narrow: no quiet time
    (should (equal " 12.3k ↑   0/s" (funcall plain '(12300 1 0.0 nil) t)))
    (should-not (string-match-p "⏳" (funcall plain '(12300 1 0.0 120) nil)))
    (should (equal " 12.3k" (funcall plain '(12300 1 0.0 120) t 'narrow)))
    (dolist (quiet '(40 120 3900 90000))
      (should (= claude-agent-usage-cell-width
                 (string-width (claude-agent-usage-cell (list 12300 1 0.0 quiet) t)))))
    (should (eq 'shadow (get-text-property 7 'face (claude-agent-usage-cell '(12300 1 0.0 120) t))))))

(ert-deftest claude-agent-usage-reports-the-time-since-the-last-output ()
  (claude-agent-usage-test--with file
    ;; the last response with output is 10:01:30
    (should (equal 90.0 (nth 3 (claude-agent-usage file t (claude-agent-usage-test--at "10:03:00")))))
    (should-not (nth 3 (claude-agent-usage file nil (claude-agent-usage-test--at "10:03:00"))))))

(provide 'claude-agent-usage-test)
;;; claude-agent-usage-test.el ends here
