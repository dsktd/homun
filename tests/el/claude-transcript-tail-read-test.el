;;; claude-transcript-tail-read-test.el --- tail-read in chunks -*- lexical-binding: t; -*-
;; A synthetic session of a few MB with few prompts makes `--tail-read' grow
;; its span several times; the entries must be those of one full read.

;;; Code:

(require 'ert)
(require 'json)
(require 'claude-transcript)
(require 'neomoon-test-helper)

(defun claude-transcript-tail-read-tests--write (file turns)
  "Write TURNS turns to FILE, each a prompt and a reply of about 40 kB."
  (with-temp-file file
    (dotimes (i turns)
      (insert (json-encode `((type . "user") (uuid . ,(format "u%d" i))
                             (message (role . "user") (content . ,(format "Prompt %d" i)))))
              "\n"
              (json-encode `((type . "assistant") (uuid . ,(format "a%d" i))
                             (message (id . ,(format "m%d" i))
                                      (content . [((type . "text")
                                                   (text . ,(make-string 40000 ?x)))]))))
              "\n"))))

(ert-deftest claude-transcript-tail-read-chunks-match-full-read ()
  "Every turn count gives the entries of a full read, from the right prompt on."
  (neomoon-test-with-temp-dir (dir "claude-transcript-tail-read")
    (let ((file (expand-file-name "session.jsonl" dir)))
      (claude-transcript-tail-read-tests--write file 120)
      (let ((all (claude-transcript--entries-read file 0)))
        (dolist (turns '(1 10 40 119 500))
          (let ((read (claude-transcript--tail-read file turns)))
            (should (equal (car read) (last (car all) (* 2 (min turns 120)))))
            (should (equal (cadr read) (cdr all)))
            (should (eq (and (nth 2 read) t) (< turns 120)))))))))

;;; claude-transcript-tail-read-test.el ends here
