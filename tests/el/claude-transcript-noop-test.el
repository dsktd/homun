;;; claude-transcript-noop-test.el --- ERT for hidden no-op assistant texts -*- lexical-binding: t; -*-
;; emacs --batch -L container/emacs -l tests/el/claude-transcript-noop-test.el -f ert-run-tests-batch-and-exit

;;; Code:

(require 'ert)
(require 'claude-transcript)

(defun claude-transcript-noop-tests--text (text)
  "An assistant record saying TEXT."
  `((type . "assistant") (message . ((content . [((type . "text") (text . ,text))])))))

(ert-deftest claude-transcript-noop-display-default ()
  (should (equal "🫡" (default-value 'claude-transcript-noop-display)))
  (should (eq 'noop (claude-transcript--kind-of
                     (claude-transcript-noop-tests--text "No response requested.")))))

(ert-deftest claude-transcript-noop-display-in-settings ()
  (require 'claude-settings)
  (should (seq-some (lambda (g) (assq 'claude-transcript-noop-display (cdr g)))
                    claude-settings-groups)))

(ert-deftest claude-transcript-noop-draws-dim-line ()
  (let* ((dir (make-temp-file "noop" t))
         (file (expand-file-name "s.jsonl" dir))
         (claude-transcript-noop-display "o7")
         (claude-transcript-channel-log "/nonexistent")
         (claude-transcript-projects-directory dir))
    (unwind-protect
        (progn
          (with-temp-file file
            (dolist (e (list '((type . "user") (uuid . "p0") (message (role . "user") (content . "go")))
                             (claude-transcript-noop-tests--text "real answer")
                             (claude-transcript-noop-tests--text "No response requested.")))
              (insert (json-encode e) "\n")))
          (with-temp-buffer
            (claude-transcript-mode)
            (setq claude-transcript--file file)
            (claude-transcript--render claude-transcript-tail-turns t)
            (should-not (string-search "No response" (buffer-string)))
            (goto-char (point-min))
            (should (search-forward "o7" nil t))
            (should (memq 'claude-transcript-note
                          (ensure-list (get-text-property (match-beginning 0) 'face))))))
      (delete-directory dir t))))

(ert-deftest claude-transcript-noop-hidden ()
  (let ((claude-transcript-noop-display nil))
    (should-not (claude-transcript--kind-of (claude-transcript-noop-tests--text "No response requested.")))
    (should-not (claude-transcript--kind-of (claude-transcript-noop-tests--text "\n No response requested. \n"))))
  (should (eq 'assistant (claude-transcript--kind-of
                          (claude-transcript-noop-tests--text "No response requested. Really")))))

(ert-deftest claude-transcript-noop-list-is-custom ()
  (let ((claude-transcript-noop-texts '("ok")))
    (should (eq 'noop (claude-transcript--kind-of (claude-transcript-noop-tests--text "ok"))))
    (should (claude-transcript--kind-of (claude-transcript-noop-tests--text "No response requested.")))))

(ert-deftest claude-transcript-noop-with-tool-stays ()
  (should (claude-transcript--kind-of
           '((type . "assistant")
             (message . ((content . [((type . "text") (text . "No response requested."))
                                     ((type . "tool_use") (id . "t") (name . "Bash")
                                      (input . ()))])))))))

(ert-deftest claude-transcript-noop-not-counted ()
  (should (= 1 (claude-transcript--message-count
                (list '((type . "user") (message . ((content . "hi"))))
                      (claude-transcript-noop-tests--text "No response requested."))))))

(ert-deftest claude-transcript-noop-renders-nothing ()
  (let* ((dir (make-temp-file "noop" t))
         (file (expand-file-name "s.jsonl" dir))
         (claude-transcript-noop-display nil)
         (claude-transcript-channel-log "/nonexistent")
         (claude-transcript-projects-directory dir))
    (unwind-protect
        (progn
          (with-temp-file file
            (dolist (e (list '((type . "user") (uuid . "p0") (message (role . "user") (content . "go")))
                             (claude-transcript-noop-tests--text "real answer")
                             (claude-transcript-noop-tests--text "No response requested.")))
              (insert (json-encode e) "\n")))
          (with-temp-buffer
            (claude-transcript-mode)
            (setq claude-transcript--file file)
            (claude-transcript--render claude-transcript-tail-turns t)
            (let ((text (buffer-string)))
              (should (string-search "real answer" text))
              (should-not (string-search "No response" text))
              (should-not (string-match-p "\n\n\n\\'" text)))))
      (delete-directory dir t))))


(defun claude-transcript-noop-tests--user (uuid parent text)
  `((type . "user") (uuid . ,uuid) (parentUuid . ,parent)
    (message (role . "user") (content . ,text))))

(defun claude-transcript-noop-tests--tool (uuid parent)
  `((type . "assistant") (uuid . ,uuid) (parentUuid . ,parent)
    (message . ((content . [((type . "tool_use") (id . ,uuid) (name . "Bash") (input . ()))])))))

(defun claude-transcript-noop-tests--result (uuid parent id)
  `((type . "user") (uuid . ,uuid) (parentUuid . ,parent)
    (message (role . "user") (content . [((type . "tool_result") (tool_use_id . ,id) (content . "ok"))]))))

(defun claude-transcript-noop-tests--noop (uuid parent)
  (append `((uuid . ,uuid) (parentUuid . ,parent))
          (claude-transcript-noop-tests--text "No response requested.")))

(defun claude-transcript-noop-tests--receipt (uuid)
  "The receipt string shown at the end of the user message UUID, or nil."
  (when-let* ((region (neomoon-view-region (list 'prompt uuid)))
              (end (save-excursion (goto-char (cdr region)) (skip-chars-backward "\n") (point)))
              (ov (seq-find (lambda (o) (and (overlay-get o 'after-string) (= (overlay-end o) end)))
                            (overlays-in (1- end) (1+ end)))))
    (substring-no-properties (or (overlay-get ov 'after-string) ""))))

(defmacro claude-transcript-noop-tests--with-file (entries &rest body)
  "Run BODY in a transcript buffer rendered from ENTRIES; FILE is the session file."
  (declare (indent 1))
  `(let* ((dir (make-temp-file "noop" t))
          (file (expand-file-name "s.jsonl" dir))
          (claude-transcript-noop-display "o7")
          (claude-transcript-channel-log "/nonexistent")
          (claude-transcript-projects-directory dir))
     (unwind-protect
         (progn
           (with-temp-file file
             (dolist (e ,entries) (insert (json-encode e) "\n")))
           (with-temp-buffer
             (claude-transcript-mode)
             (setq claude-transcript--file file)
             (claude-transcript--render claude-transcript-tail-turns t)
             ,@body))
       (delete-directory dir t))))

(defun claude-transcript-noop-tests--append (file &rest entries)
  (with-temp-buffer
    (dolist (e entries) (insert (json-encode e) "\n"))
    (write-region (point-min) (point-max) file t 'silent)))

(ert-deftest claude-transcript-noop-is-a-receipt-on-the-message-it-answers ()
  "The salute ends the user message it answers, not a line of its own, though
other records arrive in between and when the message is drawn again."
  (claude-transcript-noop-tests--with-file
      (list (claude-transcript-noop-tests--user "p0" nil "go")
            (claude-transcript-noop-tests--tool "a1" "p0")
            (claude-transcript-noop-tests--result "r1" "a1" "a1"))
    (claude-transcript-noop-tests--append
     claude-transcript--file
     (claude-transcript-noop-tests--user "p1" "r1" "and this")
     (claude-transcript-noop-tests--noop "n1" "r1"))
    (claude-transcript--update (current-buffer))
    (should (string-search "o7" (claude-transcript-noop-tests--receipt "p0")))
    (should-not (string-search "o7" (or (claude-transcript-noop-tests--receipt "p1") "")))
    (should-not (string-match-p "^o7$" (buffer-substring-no-properties (point-min) (point-max))))
    ;; drawn again, whole
    (claude-transcript--render claude-transcript-tail-turns t)
    (should (string-search "o7" (claude-transcript-noop-tests--receipt "p0")))
    (should-not (string-match-p "^o7$" (buffer-substring-no-properties (point-min) (point-max))))))

(ert-deftest claude-transcript-noop-falls-back-to-its-own-line ()
  "A salute whose user message is not in the buffer is its own line."
  (claude-transcript-noop-tests--with-file
      (list (claude-transcript-noop-tests--user "p0" nil "go")
            (claude-transcript-noop-tests--noop "n1" "elsewhere"))
    (should-not (string-search "o7" (or (claude-transcript-noop-tests--receipt "p0") "")))
    (should (string-match-p "^o7$" (buffer-substring-no-properties (point-min) (point-max))))))

;;;; Receipt states

(defun claude-transcript-noop-tests--reply (uuid parent text &optional end)
  "An assistant record saying TEXT (none when nil); END makes it end its turn."
  `((type . "assistant") (uuid . ,uuid) (parentUuid . ,parent)
    (message . ((stop_reason . ,(and end "end_turn"))
                (content . ,(if text
                                (vector `((type . "text") (text . ,text)))
                              (vector '((type . "thinking") (thinking . "hm")))))))))

(defun claude-transcript-noop-tests--states (&rest ids)
  (mapcar #'claude-transcript-noop-tests--receipt ids))

(ert-deftest claude-transcript-receipt-sent-seen-answered ()
  "Every user message ends with its state: sent, seen once a turn began, answered by a reply."
  (claude-transcript-noop-tests--with-file
      (list (claude-transcript-noop-tests--user "p0" nil "go"))
    (should (equal '(" ✓") (claude-transcript-noop-tests--states "p0")))
    (claude-transcript-noop-tests--append
     claude-transcript--file (claude-transcript-noop-tests--tool "a1" "p0"))
    (claude-transcript--update (current-buffer))
    (should (equal '(" ✓✓") (claude-transcript-noop-tests--states "p0")))
    (claude-transcript-noop-tests--append
     claude-transcript--file (claude-transcript-noop-tests--reply "a2" "a1" "done"))
    (claude-transcript--update (current-buffer))
    (should (equal '(" ●") (claude-transcript-noop-tests--states "p0")))
    ;; drawn again, whole
    (claude-transcript--render claude-transcript-tail-turns t)
    (should (equal '(" ●") (claude-transcript-noop-tests--states "p0")))))

(ert-deftest claude-transcript-receipt-noop-replaces-the-answer-mark ()
  (claude-transcript-noop-tests--with-file
      (list (claude-transcript-noop-tests--user "p0" nil "go")
            (claude-transcript-noop-tests--noop "n1" "p0"))
    (should (equal '(" o7") (claude-transcript-noop-tests--states "p0")))))

(ert-deftest claude-transcript-receipt-turn-covers-queued-messages ()
  "A turn that ends with a reply answers the messages queued under it."
  (claude-transcript-noop-tests--with-file
      (list (claude-transcript-noop-tests--user "p0" nil "one")
            (claude-transcript-noop-tests--tool "a1" "p0")
            (claude-transcript-noop-tests--user "p1" "a1" "two")
            (claude-transcript-noop-tests--reply "a2" "p1" "both done" t))
    (should (equal '(" ●" " ●") (claude-transcript-noop-tests--states "p0" "p1")))))

(ert-deftest claude-transcript-receipt-flags-an-unanswered-turn-end ()
  "A message still seen when the turn ended without a reply is flagged; a later reply clears it."
  (claude-transcript-noop-tests--with-file
      (list (claude-transcript-noop-tests--user "p0" nil "go")
            (claude-transcript-noop-tests--tool "a1" "p0")
            (claude-transcript-noop-tests--reply "a2" "a1" nil t))
    (should (equal '(" ⚠") (claude-transcript-noop-tests--states "p0")))
    (claude-transcript-noop-tests--append
     claude-transcript--file (claude-transcript-noop-tests--reply "a3" "a2" "late" t))
    (claude-transcript--update (current-buffer))
    (should (equal '(" ●") (claude-transcript-noop-tests--states "p0")))))

(ert-deftest claude-transcript-receipt-style-is-a-setting ()
  (require 'claude-settings)
  (should (seq-some (lambda (g) (assq 'claude-transcript-receipt-style (cdr g)))
                    claude-settings-groups))
  (let ((claude-transcript-receipt-style 'off))
    (claude-transcript-noop-tests--with-file
        (list (claude-transcript-noop-tests--user "p0" nil "go"))
      (should-not (claude-transcript-noop-tests--receipt "p0")))))
;;;; Stray salutes

(ert-deftest claude-transcript-receipt-noop-after-a-reply-across-a-session-boundary ()
  "A salute whose parent is a real reply (the session went down after it) answers
nothing: the earlier message keeps its answered mark and the salute is its own line."
  (claude-transcript-noop-tests--with-file
      (list (claude-transcript-noop-tests--user "p0" nil "first")
            (claude-transcript-noop-tests--reply "a1" "p0" "done" t)
            ;; restart: a new session begins, its first user record has no parent
            (claude-transcript-noop-tests--user "p1" nil "second")
            (claude-transcript-noop-tests--reply "a2" "p1" "also done" t)
            (claude-transcript-noop-tests--noop "n1" "a2"))
    (should (equal '(" ●" " ●") (claude-transcript-noop-tests--states "p0" "p1")))
    (should (string-match-p "^o7$" (buffer-substring-no-properties (point-min) (point-max))))))

(ert-deftest claude-transcript-receipt-real-reply-replaces-the-salute ()
  (claude-transcript-noop-tests--with-file
      (list (claude-transcript-noop-tests--user "p0" nil "go")
            (claude-transcript-noop-tests--noop "n1" "p0"))
    (should (equal '(" o7") (claude-transcript-noop-tests--states "p0")))
    (claude-transcript-noop-tests--append
     claude-transcript--file (claude-transcript-noop-tests--reply "a2" "p0" "real" t))
    (claude-transcript--update (current-buffer))
    (should (equal '(" ●") (claude-transcript-noop-tests--states "p0")))
    ;; and a salute after the real answer does not take it back
    (claude-transcript-noop-tests--append
     claude-transcript--file (claude-transcript-noop-tests--noop "n2" "p0"))
    (claude-transcript--update (current-buffer))
    (should (equal '(" ●") (claude-transcript-noop-tests--states "p0")))))

(ert-deftest claude-transcript-receipt-no-salute-on-a-question ()
  (claude-transcript-noop-tests--with-file
      (list (claude-transcript-noop-tests--user "p0" nil "what is up?")
            (claude-transcript-noop-tests--noop "n1" "p0"))
    (should-not (string-search "o7" (claude-transcript-noop-tests--receipt "p0")))
    (should (string-match-p "^o7$" (buffer-substring-no-properties (point-min) (point-max))))))

(provide 'claude-transcript-noop-test)
;;; claude-transcript-noop-test.el ends here
