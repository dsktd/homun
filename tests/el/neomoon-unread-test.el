;;; neomoon-unread-test.el --- ERT: unread assistant messages of a session -*- lexical-binding: t; -*-
;; bin/neom-ert tests/el/neomoon-unread-test.el

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'neomoon-unread)

(defun neomoon-unread-test--entry (type uuid &optional block)
  "A transcript line of TYPE with a content BLOCK type (default text)."
  (format "{\"type\":\"%s\",\"uuid\":\"%s\",\"message\":{\"content\":[{\"type\":\"%s\",\"text\":\"hi\"}]}}\n"
          type uuid (or block "text")))

(defun neomoon-unread-test--append (file &rest lines)
  (let ((coding-system-for-write 'utf-8-unix))
    (write-region (apply #'concat lines) nil file t 'quiet)))

(defmacro neomoon-unread-test--with (var shown &rest body)
  "Run BODY with VAR a session file already holding a text reply; SHOWN is a symbol bound to
a cell whose car says whether the file shows in a focused window."
  (declare (indent 2))
  `(let* ((,var (make-temp-file "unread-test" nil ".jsonl"))
          (,shown (list nil))
          (neomoon-store--registry (make-hash-table :test #'equal))
          (neomoon-unread--seen (make-hash-table :test #'equal))
          (neomoon-unread--dividers (make-hash-table :test #'equal))
          (neomoon-unread--attended (make-hash-table :test #'equal))
          (neomoon-unread--counted (make-hash-table :test #'equal))
          (neomoon-unread-changed-functions nil)
          (neomoon-unread--shown-function (lambda (_) (car ,shown))))
     (neomoon-unread-test--append ,var (neomoon-unread-test--entry "assistant" "old"))
     (cl-letf (((symbol-function 'neomoon-store-watch) #'identity)
               ((symbol-function 'neomoon-unread-sync-later) #'ignore))
       (unwind-protect (progn ,@body) (delete-file ,var)))))

(ert-deftest neomoon-unread-nothing-at-first ()
  "Tracking starts at the end of the file: the past is not unread."
  (neomoon-unread-test--with f shown
    (should (= 0 (neomoon-unread-count f)))
    (should-not (neomoon-unread-first f))))

(ert-deftest neomoon-unread-counts-only-assistant-text ()
  (neomoon-unread-test--with f shown
    (neomoon-unread-count f)
    (neomoon-unread-test--append f
      (neomoon-unread-test--entry "assistant" "a1")
      (neomoon-unread-test--entry "assistant" "tool" "tool_use")
      (neomoon-unread-test--entry "user" "u1")
      (neomoon-unread-test--entry "assistant" "a2"))
    (should (= 2 (neomoon-unread-count f)))
    (should (equal "a1" (neomoon-unread-first f)))))

(ert-deftest neomoon-unread-shown-clears-and-leaves-a-divider ()
  "A file that shows in a focused window is read: the count clears, the divider stays
at the first unread message until the file is not shown any more."
  (neomoon-unread-test--with f shown
    (neomoon-unread-count f)
    (neomoon-unread-test--append f (neomoon-unread-test--entry "assistant" "a1")
                                (neomoon-unread-test--entry "assistant" "a2"))
    (let (heard)
      (add-hook 'neomoon-unread-changed-functions (lambda (file) (push file heard)))
      (neomoon-unread-sync)
      (should (equal heard (list f)))   ; not shown: the arrival is announced, nothing is read
      (setq heard nil)
      (should (= 2 (neomoon-unread-count f)))
      (setcar shown t)
      (neomoon-unread-sync)
      (should (equal heard (list f)))
      (should (= 0 (neomoon-unread-count f)))
      (should (equal "a1" (neomoon-unread-divider f)))
      (setcar shown nil)
      (neomoon-unread-sync)
      (should-not (neomoon-unread-divider f))
      (should (= 2 (length heard))))))

(ert-deftest neomoon-unread-live-arrival-makes-no-divider ()
  "A reply that arrives while the file shows is read at once and starts no divider."
  (neomoon-unread-test--with f shown
    (neomoon-unread-count f)
    (setcar shown t)
    (neomoon-unread-sync)
    (neomoon-unread-test--append f (neomoon-unread-test--entry "assistant" "live"))
    (neomoon-unread-sync)
    (should (= 0 (neomoon-unread-count f)))
    (should-not (neomoon-unread-divider f))))

(ert-deftest neomoon-unread-hidden-arrivals-add-up ()
  (neomoon-unread-test--with f shown
    (neomoon-unread-count f)
    (neomoon-unread-test--append f (neomoon-unread-test--entry "assistant" "a1"))
    (neomoon-unread-sync)
    (neomoon-unread-test--append f (neomoon-unread-test--entry "assistant" "a2"))
    (neomoon-unread-sync)
    (should (= 2 (neomoon-unread-count f)))))

(ert-deftest neomoon-unread-arrival-while-away-is-announced ()
  "A reply that arrives in a file nobody shows runs the changed hook once, for the board."
  (neomoon-unread-test--with f shown
    (neomoon-unread-count f)
    (neomoon-unread-sync)
    (let (heard)
      (add-hook 'neomoon-unread-changed-functions (lambda (file) (push file heard)))
      (neomoon-unread-sync)
      (should-not heard)
      (neomoon-unread-test--append f (neomoon-unread-test--entry "assistant" "a1"))
      (neomoon-unread-sync)
      (should (equal heard (list f)))
      (neomoon-unread-sync)
      (should (= 1 (length heard))))))

(ert-deftest neomoon-unread-missing-file-is-zero ()
  (should (= 0 (neomoon-unread-count nil)))
  (should (= 0 (neomoon-unread-count "/nonexistent/unread.jsonl"))))

(provide 'neomoon-unread-test)
;;; neomoon-unread-test.el ends here
