;;; claude-transcript-stub-test.el --- big tool results are kept as stubs -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'claude-transcript)

(defun claude-stub-tests--text (lines)
  "LINES lines of text, with a multibyte one."
  (mapconcat (lambda (i) (format "line %d é of the output" i)) (number-sequence 1 lines) "\n"))

(defun claude-stub-tests--file (dir text)
  "Write a session in DIR: a tool call and its result of TEXT.  Return the file."
  (let ((file (expand-file-name "s.jsonl" dir)))
    (with-temp-file file
      (set-buffer-file-coding-system 'utf-8-unix)
      (insert (json-encode `((type . "assistant") (uuid . "a1")
                             (message (id . "m1")
                                      (content . [((type . "tool_use") (id . "t1") (name . "Bash")
                                                   (input (command . "ls")))]))))
              "\n"
              (json-encode `((type . "user") (uuid . "u1") (toolUseResult . ,text)
                             (message (role . "user")
                                      (content . [((type . "tool_result") (tool_use_id . "t1")
                                                   (content . ,text))]))))
              "\n"))
    file))

(defun claude-stub-tests--result (file)
  (let ((claude-transcript--parsed-files nil))
    (seq-some (lambda (e) (car (claude-transcript--blocks-of
                                (claude-transcript--content-of e) "tool_result")))
              (car (claude-transcript--entries-read file 0)))))

(defun claude-stub-tests--render (result full)
  "What the fold and the row of tool t1 show for RESULT."
  (let ((claude-transcript--tools (make-hash-table :test #'equal))
        (claude-transcript--results (make-hash-table :test #'equal))
        (claude-transcript--finishes (make-hash-table :test #'equal))
        (claude-transcript--agent-of (make-hash-table :test #'equal))
        (claude-transcript--full (and full '("t1"))))
    (puthash "t1" '("Bash" . ((command . "ls"))) claude-transcript--tools)
    (puthash "t1" result claude-transcript--results)
    (list (substring-no-properties (claude-transcript--fmt-result "t1"))
          (substring-no-properties (claude-transcript--tool-status "t1")))))

(ert-deftest claude-stub-small-result-is-whole ()
  (let ((dir (make-temp-file "stub" t)))
    (unwind-protect
        (let ((r (claude-stub-tests--result
                  (claude-stub-tests--file dir (claude-stub-tests--text 10)))))
          (should-not (alist-get 'stub r)))
      (delete-directory dir t))))

(ert-deftest claude-stub-collapsed-equals-full ()
  (let* ((dir (make-temp-file "stub" t))
         (text (claude-stub-tests--text 3000))
         (file (claude-stub-tests--file dir text)))
    (unwind-protect
        (let ((stub (claude-stub-tests--result file))
              (whole (let ((claude-transcript-stub-chars most-positive-fixnum))
                       (claude-stub-tests--result file))))
          (should (alist-get 'stub stub))
          (should-not (alist-get 'stub whole))
          (should (< (length (alist-get 'content stub)) 9000))
          (should (equal (claude-stub-tests--render stub nil)
                         (claude-stub-tests--render whole nil)))
          ;; expanding a stub shows the whole text
          (should (equal (claude-stub-tests--render stub t)
                         (claude-stub-tests--render whole t)))
          (should (equal text (claude-transcript--result-full stub))))
      (delete-directory dir t))))

(ert-deftest claude-stub-changed-file-falls-back ()
  (let* ((dir (make-temp-file "stub" t))
         (text (claude-stub-tests--text 3000))
         (file (claude-stub-tests--file dir text))
         (stub (claude-stub-tests--result file)))
    (unwind-protect
        (progn
          ;; the line moved: something was put before it
          (let ((old (with-temp-buffer (insert-file-contents file) (buffer-string))))
            (with-temp-file file
              (insert "{\"type\":\"queue-operation\",\"padding\":\"" (make-string 500 ?z) "\"}\n" old)))
          (should (equal text (claude-transcript--result-full stub)))
          ;; the line is gone: the head is all there is
          (with-temp-file file (insert "{}\n"))
          (should (equal (alist-get 'content stub) (claude-transcript--result-full stub)))
          (delete-file file)
          (should (equal (alist-get 'content stub) (claude-transcript--result-full stub))))
      (delete-directory dir t))))

(provide 'claude-transcript-stub-test)
;;; claude-transcript-stub-test.el ends here
