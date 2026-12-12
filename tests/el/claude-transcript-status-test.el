;;; claude-transcript-status-test.el --- ERT for the busy state read from a session file -*- lexical-binding: t -*-

(require 'ert)
(require 'claude-transcript-status)

(defun claude-transcript-status-test--line (type time &optional stop)
  (format "{\"type\":\"%s\",\"timestamp\":\"%s\",\"message\":{\"stop_reason\":%s}}\n"
          type (format-time-string "%Y-%m-%dT%H:%M:%S.000Z" time t) (if stop (format "\"%s\"" stop) "null")))

(ert-deftest claude-transcript-busy-infer-reads-appended-bytes-only ()
  "The busy state inferred from the session file reads the tail once, then only what
was appended (the clock asks every second, the parse costs over 100 ms on a phone)."
  (let ((file (make-temp-file "session" nil ".jsonl"))
        (neomoon-store--registry (make-hash-table :test #'equal))
        (neomoon-store-bytes-read 0))
    (unwind-protect
        (let ((line (claude-transcript-status-test--line "user" (current-time))))
          (with-temp-file file (dotimes (_ 201) (insert line)))
          (should (equal "busy" (alist-get 'state (claude-transcript--busy-infer file))))
          (let ((first neomoon-store-bytes-read))
            (should (<= first claude-transcript--tail-bytes))
            (dotimes (_ 5) (claude-transcript--busy-infer file))
            (should (= first neomoon-store-bytes-read))
            (let ((end (claude-transcript-status-test--line "assistant" (current-time) "end_turn")))
              (write-region end nil file t 'silent)
              (should-not (claude-transcript--busy-infer file))
              (should (= neomoon-store-bytes-read (+ first (length end)))))))
      (delete-file file))))

(ert-deftest claude-transcript-busy-infer-keeps-to-its-own-store ()
  "Reading the busy state leaves the parser and records of another reader of the
same session file alone (the events reader keeps its own items)."
  (let ((file (make-temp-file "session" nil ".jsonl"))
        (neomoon-store--registry (make-hash-table :test #'equal))
        (other (lambda (line) (list :mine line))))
    (unwind-protect
        (let ((store (neomoon-store-open 'lines file other)))
          (with-temp-file file (insert (claude-transcript-status-test--line "user" (current-time))))
          (neomoon-store-poll store)
          (claude-transcript--busy-infer file)
          (should (eq other (neomoon-store--parser store)))
          (should (plist-get (car (neomoon-store-records store)) :mine)))
      (delete-file file))))
