;;; claude-transcript-parsed-cache-test.el --- the parsed entries of a session file are kept -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'claude-transcript)

(defmacro claude-parsed-tests--with-dir (dir &rest body)
  "Run BODY with DIR bound to a temporary directory, removed after."
  (declare (indent 1))
  `(let ((,dir (make-temp-file "claude-parsed" t)))
     (unwind-protect (progn ,@body) (delete-directory ,dir t))))

(defun claude-parsed-tests--turn (i)
  "The JSON lines of turn I: a prompt, a record the view skips and a reply."
  (concat (json-encode `((type . "user") (uuid . ,(format "u%d" i))
                         (message (role . "user") (content . ,(format "Prompt %d" i)))))
          "\n"
          (json-encode `((type . "queue-operation") (operation . "enqueue")))
          "\n"
          (json-encode `((type . "assistant") (uuid . ,(format "a%d" i))
                         (message (id . ,(format "m%d" i))
                                  (content . [((type . "text") (text . ,(make-string 30000 ?x)))]))))
          "\n"))

(defun claude-parsed-tests--fresh (file turns)
  "The result of reading FILE for TURNS turns with nothing cached."
  (let ((claude-transcript--parsed-files nil))
    (claude-transcript--tail-read file turns)))

(ert-deftest claude-transcript-parsed-incremental-equals-fresh ()
  "Appends, a larger turn count and a partial line give what a fresh parse gives."
  (claude-parsed-tests--with-dir dir
    (let ((file (expand-file-name "s.jsonl" dir))
          (claude-transcript--parsed-files nil))
      (with-temp-file file (dotimes (i 60) (insert (claude-parsed-tests--turn i))))
      (should (equal (claude-transcript--tail-read file 5) (claude-parsed-tests--fresh file 5)))
      ;; load earlier: only the bytes before the oldest parsed are read
      (should (equal (claude-transcript--tail-read file 40) (claude-parsed-tests--fresh file 40)))
      ;; refresh: only the appended bytes are read
      (let ((before (file-attribute-size (file-attributes file))) (reads nil)
            (orig (symbol-function 'claude-transcript--entries-read)))
        (with-temp-buffer
          (insert-file-contents-literally file)
          (goto-char (point-max))
          (dotimes (i 3) (insert (claude-parsed-tests--turn (+ 60 i))))
          (write-region nil nil file nil 'silent))
        (cl-letf (((symbol-function 'claude-transcript--entries-read)
                   (lambda (f offset &rest rest)
                     (push offset reads)
                     (apply orig f offset rest))))
          (let ((kept (claude-transcript--tail-read file 40)))
            (should (equal reads (list before)))
            (should (equal kept (claude-parsed-tests--fresh file 40))))))
      ;; a partial last line waits
      (with-temp-buffer
        (insert-file-contents-literally file)
        (goto-char (point-max))
        (insert "{\"type\":\"user\",\"uuid\":\"part")
        (write-region nil nil file nil 'silent))
      (should (equal (claude-transcript--tail-read file 40) (claude-parsed-tests--fresh file 40)))
      ;; a rewritten file drops the cache
      (with-temp-file file (dotimes (i 70) (insert (claude-parsed-tests--turn (+ 100 i)))))
      (should (equal (claude-transcript--tail-read file 8) (claude-parsed-tests--fresh file 8))))))

(ert-deftest claude-transcript-parsed-skips-bookkeeping-records ()
  (claude-parsed-tests--with-dir dir
    (let ((file (expand-file-name "s.jsonl" dir)))
      (with-temp-file file (insert (claude-parsed-tests--turn 0)))
      (should (= 2 (length (car (claude-transcript--entries-read file 0))))))))

(provide 'claude-transcript-parsed-cache-test)
;;; claude-transcript-parsed-cache-test.el ends here
