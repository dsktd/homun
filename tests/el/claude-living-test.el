;;; claude-living-test.el --- Living conversation: drafts and revisions  -*- lexical-binding: t; -*-

(require 'ert)
(require 'neomoon-apps)
(neomoon-apps-load)
(require 'claude-transcript)
(require 'claude-living)
(require 'claude-living-draft)

(defconst claude-living-test--fixture
  (expand-file-name "living-fixture.jsonl" (file-name-directory (or load-file-name buffer-file-name))))
(defconst claude-living-test--u1 "11111111-1111-1111-1111-111111111111")
(defconst claude-living-test--a2 "55555555-5555-5555-5555-555555555555")

(defmacro claude-living-test--with-view (sent &rest body)
  "Run BODY in a node transcript of the fixture; SENT names a list of the messages sent."
  (declare (indent 1))
  `(let* ((dir (make-temp-file "living" t))
          (file (expand-file-name "session.jsonl" dir))
          (claude-living-file (expand-file-name "revisions.jsonl" dir))
          (claude-living--cache nil)
          (claude-living--to-play nil)
          (,sent nil)
          (claude-living-send-function (lambda (text) (push text ,sent))))
     (unwind-protect
         (progn
           (copy-file claude-living-test--fixture file)
           (setq neomoon-living t)
           (with-temp-buffer
             (claude-transcript-mode)
             (setq claude-transcript--file file)
             (claude-transcript--render claude-transcript-tail-turns)
             ,@body))
       (setq neomoon-living nil)
       (delete-directory dir t))))

(defun claude-living-test--replace (old new)
  "Replace OLD by NEW in the buffer, as typing would."
  (goto-char (point-min))
  (search-forward old)
  (replace-match new t t))

(ert-deftest claude-living-test-setting ()
  "The setting turns the mode on and off."
  (setq neomoon-living t)
  (should claude-living-mode)
  (should-not (lookup-key claude-transcript-mode-map "e"))
  (should-not (memq 'claude-living-draft--evil-entry (bound-and-true-p evil-insert-state-entry-hook)))
  (setq neomoon-living nil)
  (should-not claude-living-mode)
  (should-not (lookup-key claude-transcript-mode-map "e")))

(ert-deftest claude-living-test-diff ()
  (should (equal (claude-living-diff-compact "a b c d e f g h" "a b c X e f g h") "… b c {-d-}{+X+} e f …"))
  (should (equal (claude-living-diff-compact "one two" "one two three") "one two {+three+}")))

(ert-deftest claude-living-test-frames ()
  "A run deletes its old words, then inserts the new ones, word by word."
  (should (equal (claude-living-play-frames "a b c" "a X Y c")
                 '((("a" "c") . 1) (("a" "X" "c") . 2) (("a" "X" "Y" "c") . 3)))))

(ert-deftest claude-living-test-afterimage-speaker-colour ()
  "The afterimage glows in the buffer's speaker colour, a remap of the name face."
  (with-temp-buffer
    (face-remap-add-relative 'claude-transcript-claude-name :foreground "#4f8dff")
    (should (equal (claude-living--colour 'claude-transcript-claude-name :foreground) "#4f8dff"))))

(ert-deftest claude-living-test-commit-message ()
  (claude-living-test--with-view sent
    (claude-living-draft-start)
    (should (string-prefix-p "DRAFT: 0 changed" header-line-format))
    ;; a tool line is read-only
    (goto-char (point-min))
    (search-forward "ls /tmp" nil t)
    (should-error (insert "x") :type 'text-read-only)
    (claude-living-test--replace "quick brown" "slow red")
    ;; Tally's reply is read-only: it changes only through its revise lines
    (goto-char (point-min))
    (search-forward "tests pass")
    (should-error (insert "x") :type 'text-read-only)
    (should (equal header-line-format "DRAFT: 1 changed · C-c C-c commit · C-c C-k discard"))
    (claude-living-draft-commit)
    (should (equal sent
                   (list (concat "The user edited the document, 1 entry:\n"
                                 "cal " claude-living-test--u1
                                 ": Fix the {-quick brown-}{+slow red+} fox bug …\n"
                                 "Treat this as the current document."))))
    (should-not claude-living-draft-mode)
    (should (string-search "slow red" (buffer-string)))
    (should (string-search "tests pass" (buffer-string)))
    (should (string-search "revised x1 by cal" (buffer-string)))
    (should (= 1 (length (claude-living--records))))))

(ert-deftest claude-living-test-discard ()
  (claude-living-test--with-view sent
    (call-interactively #'claude-living-draft-start)
    (should claude-living-draft-mode)
    (claude-living-test--replace "quick" "slow")
    (claude-living-draft-discard)
    (should-not sent)
    (should (string-search "quick" (buffer-string)))
    (should-not claude-living-draft-mode)))

(defun claude-living-test--append (file uuid text)
  "Append an assistant entry UUID with TEXT to FILE."
  (write-region
   (concat (json-serialize
            `((type . "assistant") (uuid . ,uuid) (timestamp . "2026-11-18T03:52:00.000Z")
              (message . ((id . ,(concat "m" uuid)) (content . [((type . "text") (text . ,text))])))))
           "\n")
   nil file t 'silent))

(ert-deftest claude-living-test-revise ()
  "The manager's revise line updates its entry and queues the play."
  (claude-living-test--with-view _sent
    (claude-living-test--append file "66666666-6666-6666-6666-666666666666"
                                (format "revise %s: Done, the fox is fixed." claude-living-test--a2))
    (let (played)
      (cl-letf (((symbol-function 'claude-living-play) (lambda (&rest args) (push args played))))
        (claude-transcript-view--update (current-buffer)))
      (should (string-search "Done, the fox is fixed." (buffer-string)))
      (should-not (string-search "tests pass" (buffer-string)))
      (should (equal (nth 2 (car played)) "Done, the fox is fixed."))
      (should-not claude-living--to-play))
    (should (equal (alist-get 'by (car (claude-living-revisions claude-living-test--a2))) "tally"))))

(ert-deftest claude-living-test-revise-held-in-draft ()
  "A revise that arrives during a draft with an edit waits until the draft ends."
  (claude-living-test--with-view _sent
    (claude-living-draft-start)
    (claude-living-test--replace "quick" "slow")
    (claude-living-test--append file "66666666-6666-6666-6666-666666666666"
                                (format "revise %s: Done, the fox is fixed." claude-living-test--a2))
    (claude-transcript-view--update (current-buffer))
    (should-not (string-search "Done, the fox is fixed." (buffer-string)))
    (cl-letf (((symbol-function 'claude-living-play) #'ignore))
      (claude-living-draft-discard))
    (should (string-search "Done, the fox is fixed." (buffer-string)))))

(ert-deftest claude-living-test-unedited-draft-follows ()
  "A draft with no edit (an `e' typed by mistake) ends when an entry comes, which
then shows; with nothing new it stays."
  (claude-living-test--with-view _sent
    (claude-living-draft-start)
    (claude-transcript-view--update (current-buffer))
    (should claude-living-draft-mode)
    (claude-living-test--append file "77777777-7777-7777-7777-777777777777" "A new reply arrives.")
    (claude-transcript-view--update (current-buffer))
    (should-not claude-living-draft-mode)
    (should (string-search "A new reply arrives." (buffer-string)))))

(ert-deftest claude-living-test-play-keeps-point ()
  "Playing a revision moves neither point nor the buffer text."
  (claude-living-test--with-view _sent
    (goto-char (point-min))
    (search-forward "quick")
    (let ((pos (point)) (text (buffer-string))
          (key (list 'prompt claude-living-test--u1)))
      (claude-living-play key "Fix the quick brown fox bug" "Fix the slow fox bug")
      (should (seq-some (lambda (o) (overlay-get o 'claude-living-play)) (overlays-in (point-min) (point-max))))
      (should (= pos (point)))
      (should (equal text (buffer-string))))))

(ert-deftest claude-living-test-edits-in-place-formatted ()
  "The draft draws the message as always, with no source or id rows.
Markers stay hidden text, and the Markdown pass runs again on the edited message, point kept."
  (claude-living-test--with-view _sent
    (let ((before (buffer-substring-no-properties (point-min) (point-max))))
      (claude-living-draft-start)
      (should (equal (buffer-substring-no-properties (point-min) (point-max)) before))
      (claude-living-test--replace "quick" "**quick**")
      (should (neomoon-sched-next-time (cons 'living-draft (current-buffer))))
      (should (= 1 (length claude-living-draft--dirty)))
      (search-forward "brown")
      (let ((offset (- (point) (point-min))))
        (neomoon-sched-cancel (cons 'living-draft (current-buffer)))
        (claude-living-draft--redraw (current-buffer))
        (should-not claude-living-draft--dirty)
        (should (= offset (- (point) (point-min)))))
      (goto-char (point-min))
      (search-forward "**quick**")
      (should (eq (get-text-property (- (point) 9) 'invisible) 'claude-transcript-markup))
      (should (equal (nth 3 (car (claude-living-draft-edits)))
                     "Fix the **quick** brown fox bug in the wrapper please"))
      (claude-living-draft-discard)
      (should (string-search "Fix the quick brown" (buffer-string))))))

(provide 'claude-living-test)
;;; claude-living-test.el ends here
