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
