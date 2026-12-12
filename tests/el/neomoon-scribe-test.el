;;; neomoon-scribe-test.el --- ERT for the Scribe persona -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -L container/emacs/apps -l tests/el/neomoon-scribe-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'cl-lib)
(require 'neomoon-scribe)

(ert-deftest neomoon-scribe-validate-accepts-note-and-idea ()
  (should (equal (neomoon-scribe-validate "Filed.\n[[ACT]] {\"note\":{\"title\":\"Buy milk\",\"body\":\"two litres\"}}")
                 '(note "Buy milk" "two litres")))
  (should (equal (neomoon-scribe-validate "[[ACT]] {\"note\":{\"title\":\"Only title\"}}")
                 '(note "Only title" "")))
  (should (equal (neomoon-scribe-validate "ok\n[[ACT]] {\"idea\":{\"title\":\"Try X\",\"repo\":\"demo\"}}")
                 '(idea "Try X" "demo"))))

(ert-deftest neomoon-scribe-validate-rejects-everything-else ()
  (dolist (bad '("" "no action here" "[[ACT]] {}" "[[ACT]] [1]" "[[ACT]] not json"
                 "[[ACT]] {\"note\":{\"title\":\"\"}}" "[[ACT]] {\"note\":{\"title\":3}}"
                 "[[ACT]] {\"note\":{\"title\":\"a\",\"extra\":1}}"
                 "[[ACT]] {\"note\":{\"title\":\"a\"},\"idea\":{\"title\":\"b\",\"repo\":\"r\"}}"
                 "[[ACT]] {\"idea\":{\"title\":\"a\"}}"
                 "[[ACT]] {\"idea\":{\"title\":\"a\",\"repo\":\"../etc\"}}"
                 "[[ACT]] {\"idea\":{\"title\":\"a\",\"repo\":\"r\",\"tags\":\"x\"}}"
                 "[[ACT]] {\"eval\":{\"title\":\"a\"}}"
                 "[[ACT]] {\"note\":{\"title\":\"a\"}} trailing"))
    (should-not (neomoon-scribe-validate bad)))
  (should-not (neomoon-scribe-validate (concat "[[ACT]] {\"note\":{\"title\":\"" (make-string 201 ?x) "\"}}"))))

(ert-deftest neomoon-scribe-after-files-a-note-and-an-idea ()
  (let ((neomoon-notes-file (make-temp-file "notes" nil ".org")) (added nil))
    (unwind-protect
        (progn
          (should (string-match-p "Filed note: .*Call Sam"
                                  (neomoon-scribe-after "ok\n[[ACT]] {\"note\":{\"title\":\"Call Sam\"}}")))
          (should (string-match-p "Call Sam" (with-temp-buffer (insert-file-contents neomoon-notes-file) (buffer-string))))
          (cl-letf (((symbol-function 'claude-tracker-add)
                     (lambda (&rest args) (setq added args) 42)))
            (provide 'claude-tracker)
            (should (string-match-p "idea #42" (neomoon-scribe-after "[[ACT]] {\"idea\":{\"title\":\"T\",\"repo\":\"demo\"}}")))
            (should (equal (cdr added) '("demo" "T" nil nil ["idea"]))))
          (should-not (neomoon-scribe-after "just a question?")))
      (delete-file neomoon-notes-file))))

(ert-deftest neomoon-scribe-persona-and-chat-hooks ()
  (let ((p (neomoon-wisp-chat-persona "scribe")))
    (should (equal (plist-get p :warm) "scribe"))
    (should (string-match-p "scribe" (neomoon-wisp-chat-system "scribe")))
    (should-not (string-match-p "read only here" (neomoon-wisp-chat-system "scribe"))))
  (should (equal (neomoon-wisp-chat-clean "Filed it.\n[[ACT]] {\"note\":{\"title\":\"a\"}}") "Filed it.")))

(ert-deftest neomoon-scribe-never-forwards-without-the-button ()
  (let ((sent nil) (neomoon-notes-file (make-temp-file "notes" nil ".org")))
    (unwind-protect
        (cl-letf (((symbol-function 'neomoon-wisp-chat-forward) (lambda (&rest a) (setq sent a))))
          (neomoon-scribe-after "ok\n[[ACT]] {\"note\":{\"title\":\"a\"}}")
          (should-not sent))
      (delete-file neomoon-notes-file))))

(ert-deftest neomoon-scribe-ask-goes-through-the-stubbed-service ()
  (let ((neomoon-wisp-chat-backend 'service) (neomoon-wisp-chat--calls nil) (neomoon-wisp-chat--history nil)
        (seen nil) (final nil))
    (cl-letf (((symbol-function 'neomoon-wisp-chat--stream)
               (lambda (system messages on-event on-done)
                 (setq seen (list neomoon-wisp-chat--id system messages))
                 (funcall on-event '((type . "content_block_delta") (delta . ((text . "Which repo?")))))
                 (funcall on-done nil))))
      (neomoon-wisp-chat-ask "scribe" "idea: faster boot" #'ignore (lambda (a _p _c) (setq final a)))
      (should (equal (car seen) "scribe"))
      (should (equal final "Which repo?")))))

(provide 'neomoon-scribe-test)
;;; neomoon-scribe-test.el ends here
