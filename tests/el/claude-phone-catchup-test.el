;;; claude-phone-catchup-test.el --- ERT for the phone's catch-up reader -*- lexical-binding: t -*-
;; bin/neom-ert tests/el/claude-phone-catchup-test.el

(require 'ert)
(require 'cl-lib)
(require 'claude-phone)
(require 'claude-phone-catchup)
(require 'neomoon-test-helper)

(defun claude-phone-catchup-test--line (type uuid text)
  (json-encode `((type . ,type) (uuid . ,uuid) (timestamp . "2026-12-03T10:00:00Z")
                 (message . ((role . ,type) (content . ,(if (equal type "user") text
                                                          (vector `((type . "text") (text . ,text))))))))))

(defmacro claude-phone-catchup-test--with (replies &rest body)
  "Run BODY with a transcript of REPLIES (a user prompt, then those replies) and a fresh marker file."
  (declare (indent 1))
  `(neomoon-test-with-temp-dir (dir "catchup")
     (let* ((file (expand-file-name "t.jsonl" dir))
            (claude-phone-catchup-file (expand-file-name "catchup" dir))
            (claude-phone-catchup-file-function (lambda () file))
            (claude-phone-catchup--marker nil) (claude-phone-catchup--loaded nil)
            (claude-phone-catchup--cache nil) (claude-phone-catchup--list nil)
            (claude-phone-catchup--index 0)
            (claude-phone-catchup-redraw-function #'ignore)
            (left nil) (claude-phone-catchup-leave-function (lambda () (setq left t))))
       (with-temp-file file
         (insert (claude-phone-catchup-test--line "user" "u0" "hi") "\n")
         (cl-loop for r in ,replies for i from 1
                  do (insert (claude-phone-catchup-test--line "assistant" (format "a%d" i) r) "\n")))
       ,@body)))

(defun claude-phone-catchup-test--add (n)
  (let ((file (funcall claude-phone-catchup-file-function)))
    (write-region (concat (claude-phone-catchup-test--line "assistant" (format "a%d" n) (format "reply %d" n)) "\n")
                  nil file t 'silent)))

(ert-deftest claude-phone-catchup-first-use-starts-from-now ()
  (claude-phone-catchup-test--with '("one" "two")
    (should (= 0 (claude-phone-catchup-count)))
    (claude-phone-catchup-test--add 3)
    (claude-phone-catchup-test--add 4)
    (should (= 2 (claude-phone-catchup-count)))))

(ert-deftest claude-phone-catchup-steps-and-done ()
  (claude-phone-catchup-test--with '("one")
    (claude-phone-catchup-count)
    (claude-phone-catchup-test--add 2)
    (claude-phone-catchup-test--add 3)
    (claude-phone-catchup-open)
    (let ((text (with-temp-buffer (claude-phone-catchup-insert) (buffer-string))))
      (should (string-match-p "1 of 2" text))
      (should (string-match-p "reply 2" text)))
    (claude-phone-catchup-step 1)
    (should (string-match-p "reply 3" (with-temp-buffer (claude-phone-catchup-insert) (buffer-string))))
    (claude-phone-catchup-step 1)
    (should (= 1 claude-phone-catchup--index))
    (claude-phone-catchup-done)
    (should left)
    (should (= 0 (claude-phone-catchup-count)))
    ;; the marker outlives a restart
    (setq claude-phone-catchup--marker nil claude-phone-catchup--loaded nil)
    (should (= 0 (claude-phone-catchup-count)))))

(ert-deftest claude-phone-catchup-strip-pill-only-on-talk ()
  (let ((claude-phone-view 'talk))
    (should (string-match-p "3 new" (claude-phone-strip '(live) nil 0 3)))
    (should-not (string-match-p "new" (claude-phone-strip '(live) nil 0 0))))
  (let ((claude-phone-view 'work))
    (should-not (string-match-p "3 new" (claude-phone-strip '(live) nil 0 3)))))
