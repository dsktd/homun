;;; claude-transcript-viewport-test.el --- ERT: only the nodes near a window are drawn -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'claude-transcript)
(require 'claude-transcript-view)

(defvar claude-viewport-tests--tall nil
  "Non-nil: every fifth reply is a long wrapped paragraph, taller than a window.")

(defun claude-viewport-tests--write (file turns)
  "Write FILE with TURNS turns: a prompt, a reply with a code block, a tool call."
  (with-temp-file file
    (dotimes (i turns)
      (insert (json-encode `((type . "user") (uuid . ,(format "p%d" i))
                             (message (role . "user") (content . ,(format "question %d" i)))))
              "\n"
              (json-encode `((type . "assistant") (uuid . ,(format "a%d" i))
                             (message . ((content . [((type . "text")
                                                      (text . ,(if (and claude-viewport-tests--tall (zerop (% i 5)))
                                                                   (mapconcat (lambda (j) (format "word%d-%d" i j))
                                                                              (number-sequence 1 600) " ")
                                                                 (format "answer %d\n\n```elisp\n(+ %d 1)\n```\n" i i))))])))))
              "\n"
              (json-encode `((type . "assistant") (uuid . ,(format "b%d" i))
                             (message . ((content . [((type . "tool_use") (id . ,(format "t%d" i))
                                                      (name . "Bash")
                                                      (input . ((command . "ls") (description . "list"))))])))))
              "\n"
              (json-encode `((type . "user") (uuid . ,(format "r%d" i))
                             (message . ((role . "user")
                                         (content . [((type . "tool_result") (tool_use_id . ,(format "t%d" i))
                                                      (content . "out"))])))))
              "\n"))))

(defmacro claude-viewport-tests--with (var viewport &rest body)
  "Run BODY with VAR a transcript buffer of 40 turns in the selected window.
VIEWPORT is the value of `claude-transcript-viewport'."
  (declare (indent 2))
  `(let* ((dir (make-temp-file "viewport" t))
          (file (expand-file-name "s.jsonl" dir))
          (claude-transcript-projects-directory dir)
          (claude-transcript-channel-log "/nonexistent")
          (claude-transcript-viewport ,viewport)
          (,var (generate-new-buffer " *viewport*")))
     (unwind-protect
         (progn
           (claude-viewport-tests--write file 40)
           (set-window-buffer (selected-window) ,var)
           ;; the one batch window keeps the follow state an earlier test left
           (set-window-parameter (selected-window) 'claude-transcript-follow nil)
           (with-current-buffer ,var
             (claude-transcript-mode)
             (setq claude-transcript--file file)
             (claude-transcript--render 200 t))
           ,@body)
       (kill-buffer ,var)
       (delete-directory dir t))))

(defun claude-viewport-tests--real-count ()
  (cl-count-if-not (lambda (e) (plist-get (nth 2 e) :placeholder)) (cdr neomoon-view--last)))

(ert-deftest claude-transcript-viewport-draws-near-the-end-only ()
  (claude-viewport-tests--with buffer t
    (with-current-buffer buffer
      (should (< (claude-viewport-tests--real-count) (length (cdr neomoon-view--last))))
      (should (> (cl-count-if (lambda (e) (plist-get (nth 2 e) :placeholder)) neomoon-view--last) 0))
      (should-not (neomoon-view-check))
      ;; The newest node is real
      (should-not (plist-get (nth 2 (car (last neomoon-view--last))) :placeholder)))))

(ert-deftest claude-transcript-viewport-realized-equals-full-render ()
  (let (full)
    (claude-viewport-tests--with buffer nil
      (with-current-buffer buffer (setq full (buffer-substring-no-properties (point-min) (point-max))
                                        full (substring full (string-search "\n" full)))))
    (claude-viewport-tests--with buffer t
      (with-current-buffer buffer
        (claude-transcript-viewport-realize)
        (should-not (neomoon-view-check))
        (let ((text (buffer-substring-no-properties (point-min) (point-max))))
          (should (equal full (substring text (string-search "\n" text)))))))))

(ert-deftest claude-transcript-viewport-scroll-up-draws-and-holds ()
  (claude-viewport-tests--with buffer t
    (with-current-buffer buffer
      (let* ((key (car (nth 3 neomoon-view--last)))
             (window (selected-window)))
        ;; Scroll to the top: the first nodes are placeholders until the sync
        (should (claude-transcript-viewport-placeholder-p key))
        (goto-char (point-min))
        (set-window-start window (point-min))
        (claude-transcript-viewport--scroll window (point-min))
        (should-not (claude-transcript-viewport-placeholder-p key))
        (should-not (neomoon-view-check))
        (should (= (window-start window) (point-min)))
        (claude-transcript-viewport-settle)
        ;; The far end went back to placeholders
        (should (claude-transcript-viewport-placeholder-p (car (car (last neomoon-view--last 5)))))
        (should (< (claude-viewport-tests--real-count) (/ (length neomoon-view--last) 2)))))))

(ert-deftest claude-transcript-viewport-hold-when-a-placeholder-turns-real ()
  (claude-viewport-tests--with buffer t
    (with-current-buffer buffer
      (let* ((window (selected-window))
             (first-real (seq-find (lambda (e) (and (plist-get (nth 2 e) :node)
                                                   (not (plist-get (nth 2 e) :placeholder))))
                                   (cdr neomoon-view--last)))
             (start (+ (car (neomoon-view-region (car first-real))) 1)))
        (goto-char start)
        (set-window-start window start)
        (let ((row (save-excursion (goto-char (window-start window))
                                   (buffer-substring-no-properties (line-beginning-position) (line-end-position)))))
          ;; Everything above the window start turns real, a screen's worth at a time
          (claude-transcript-viewport--scroll window start)
          (should-not (claude-transcript-viewport-placeholder-p
                       (car (nth (1- (cl-position (car first-real) neomoon-view--last :key #'car :test #'equal))
                                 neomoon-view--last))))
          (should (equal row (save-excursion (goto-char (window-start window))
                                             (buffer-substring-no-properties (line-beginning-position)
                                                                             (line-end-position)))))
          (should-not (neomoon-view-check)))))))

(ert-deftest claude-transcript-viewport-search-and-copy-see-all-text ()
  (claude-viewport-tests--with buffer t
    (with-current-buffer buffer
      (goto-char (point-max))
      (should-not (search-backward "question 0" nil t))
      (run-hooks 'isearch-mode-hook)
      (goto-char (point-max))
      (should (search-backward "question 0" nil t))
      (run-hooks 'isearch-mode-end-hook)
      (goto-char (point-max))
      (set-window-start (selected-window) (point-max))
      (claude-transcript-viewport-settle)
      (should (claude-transcript-viewport-placeholder-p (car (nth 1 neomoon-view--last))))
      (should (string-match-p "answer 1\\b" (filter-buffer-substring (point-min) (point-max))))
      (should-not (neomoon-view-check)))))

(defun claude-viewport-tests--row (window)
  "The text of the row WINDOW starts on."
  (save-excursion (goto-char (window-start window))
                  (buffer-substring-no-properties (line-beginning-position) (line-end-position))))

(defun claude-viewport-tests--first-real-start ()
  "A position one character into the first real prompt node."
  (let ((first-real (seq-find (lambda (e) (and (plist-get (nth 2 e) :node)
                                               (eq (car-safe (car e)) 'prompt)
                                               (not (plist-get (nth 2 e) :placeholder))))
                              (cdr neomoon-view--last))))
    (+ (car (neomoon-view-region (car first-real))) 1)))

(ert-deftest claude-transcript-viewport-tall-wrapped-text-keeps-the-start-row ()
  "A reply taller than the window, wrapped, turns real above the window start without a jump."
  (let ((claude-viewport-tests--tall t))
    (claude-viewport-tests--with buffer t
      (with-current-buffer buffer
        (let* ((window (selected-window)) (start (claude-viewport-tests--first-real-start)))
          (should (> (cl-loop for e in neomoon-view--last
                              maximize (let ((r (neomoon-view-region (car e)))) (if r (count-lines (car r) (cdr r)) 0)))
                     0))
          (goto-char start)
          (set-window-start window start)
          (let ((row (claude-viewport-tests--row window)))
            (claude-transcript-viewport-sync)
            (claude-transcript-viewport-settle)
            (should (equal row (claude-viewport-tests--row window)))
            (should-not (neomoon-view-check))))))))

(ert-deftest claude-transcript-viewport-append-while-scrolled-up-does-not-jump ()
  (claude-viewport-tests--with buffer t
    (with-current-buffer buffer
      (let* ((window (selected-window)) (start (claude-viewport-tests--first-real-start))
             (file claude-transcript--file))
        (goto-char start)
        (set-window-start window start)
        ;; The user left the end: following pauses, as after any command that moves point away
        (claude-transcript--follow-check)
        (claude-transcript-viewport-sync)
        (let ((row (claude-viewport-tests--row window)))
          (dotimes (i 3)
            (with-temp-buffer
              (insert (json-encode `((type . "assistant") (uuid . ,(format "s%d" i))
                                     (message . ((content . [((type . "text") (text . ,(format "streamed %d" i)))])))))
                      "\n")
              (write-region (point-min) (point-max) file t 'silent))
            (claude-transcript--render 200)
            (claude-transcript-viewport-sync)
            (should (equal row (claude-viewport-tests--row window)))
            (should-not (neomoon-view-check)))
          (should (string-match-p "streamed 2" (buffer-string))))))))

(ert-deftest claude-transcript-viewport-hidden-tool-shown-later-is-real-at-the-next-settle ()
  (let ((neomoon-transcript-tools 'running))
  (claude-viewport-tests--with buffer t
    (with-current-buffer buffer
      (let* ((window (selected-window))
             (key (car (seq-find (lambda (e) (eq (car-safe (car e)) 'tool)) neomoon-view--last))))
        (should (claude-transcript-viewport-placeholder-p key))
        (should (zerop (plist-get (nth 2 (seq-find (lambda (e) (equal (car e) key)) neomoon-view--last)) :lines)))
        (let ((neomoon-transcript-tools 'all))
          (claude-transcript--render 200 t)
          ;; Shown now, but far from the windows: still a placeholder
          (should (claude-transcript-viewport-placeholder-p key))
          (goto-char (point-min))
          (set-window-start window (point-min))
          (claude-transcript-viewport-sync)
          (claude-transcript-viewport-settle)
          (should-not (claude-transcript-viewport-placeholder-p key))
          (should (> (let ((r (neomoon-view-region key))) (count-lines (car r) (cdr r))) 0))
          (should-not (neomoon-view-check))))))))

;;; claude-transcript-viewport-test.el ends here
