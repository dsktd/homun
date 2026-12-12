;;; neomoon-iface-test.el --- ERT for neomoon-iface.el -*- lexical-binding: t; -*-
;; emacs --batch -L container/emacs -L <evil> -l tests/el/neomoon-iface-test.el -f ert-run-tests-batch-and-exit
;; (skipped without evil on the `load-path')

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'claude)
(require 'claude-transcript)
(require (quote claude-transcript-view))
(require 'neomoon-iface)
(require 'evil nil t)

(defconst neomoon-iface-tests--fixture
  (expand-file-name "claude-transcript-fixture.jsonl"
                    (file-name-directory (or load-file-name buffer-file-name))))

(defmacro neomoon-iface-tests--with-session (&rest body)
  "Run BODY in a transcript of the fixture, in the interface state."
  (declare (indent defun))
  `(progn
     (skip-unless (featurep 'evil))
     (let* ((dir (make-temp-file "neomoon-iface" t))
            (file (expand-file-name "session.jsonl" dir))
            (claude-transcript-projects-directory dir)
            ;; the default shows only a running tool call; the entries here count them
            (neomoon-transcript-tools 'all))
       (copy-file neomoon-iface-tests--fixture file)
       (with-temp-buffer
         (claude-transcript-mode)
         (setq claude-transcript--file file)
         (claude-transcript--render claude-transcript-tail-turns)
         (evil-local-mode 1)
         (evil-neomoon-interface-state)
         (goto-char (point-min))
         (unwind-protect (progn ,@body)
           (delete-directory dir t))))))

(defun neomoon-iface-tests--key (keys)
  "The command KEYS run in the current state."
  (key-binding (kbd keys)))

(ert-deftest neomoon-iface-initial-state ()
  (skip-unless (featurep 'evil))
  (should (eq (evil-initial-state 'claude-transcript-mode) 'neomoon-interface)))

(ert-deftest neomoon-iface-jk-move-by-entry ()
  (neomoon-iface-tests--with-session
    ;; In the transcript M-j and M-k step the user's own messages; elsewhere they step entries
    (should (eq (neomoon-iface-tests--key "M-j") #'neomoon-iface-next-prompt))
    (should-not (memq (neomoon-iface-tests--key "j") (list #'neomoon-iface-next)))
    (should (eq (neomoon-iface-tests--key "M-k") #'neomoon-iface-previous-prompt))
    (neomoon-iface-first)
    (let ((entries (neomoon-iface--entries)))
      (should (> (length entries) 4))
      (neomoon-iface-next)
      (should (= (point) (car (nth 1 entries))))
      (neomoon-iface-next 2)
      (should (= (point) (car (nth 3 entries))))
      (neomoon-iface-previous)
      (should (= (point) (car (nth 2 entries)))))))

(ert-deftest neomoon-iface-turns ()
  (neomoon-iface-tests--with-session
    (should (eq (neomoon-iface-tests--key "[[") #'neomoon-iface-previous-turn))
    (neomoon-iface-first)
    (neomoon-iface-next-turn)
    (should (eq (nth 3 (neomoon-iface-current)) 'turn))
    (should (string-search "You" (buffer-substring (point) (line-end-position))))
    (neomoon-iface-next)
    (neomoon-iface-previous-turn)
    (should (eq (nth 3 (neomoon-iface-current)) 'turn))))

(ert-deftest neomoon-iface-i-normal-esc-snaps ()
  (neomoon-iface-tests--with-session
    (should (eq (neomoon-iface-tests--key "i") #'neomoon-iface-to-normal))
    (neomoon-iface-first)
    (neomoon-iface-next)
    (let ((start (point)))
      (neomoon-iface-to-normal)
      (should (evil-normal-state-p))
      (should (eq (neomoon-iface-tests--key "<escape>") #'neomoon-iface-return))
      (forward-char 3)
      (neomoon-iface-return)
      (should (evil-neomoon-interface-state-p))
      (should (= (point) start)))))


(ert-deftest neomoon-iface-step-builds-entries-once ()
  "A step, back or forward, asks for the entries once, not once per entry."
  (let* ((calls 0)
         (neomoon-iface-entries-function
          (lambda () (setq calls (1+ calls))
            (mapcar (lambda (n) (list (* n 10) (+ (* n 10) 5) nil 'text)) (number-sequence 0 50)))))
    (with-temp-buffer
      (insert (make-string 600 ?x))
      (cl-letf (((symbol-function 'neomoon-iface-goto) #'ignore))
        (goto-char 300)
        (setq calls 0)
        (neomoon-iface-previous)
        (should (= calls 1))
        (setq calls 0)
        (neomoon-iface-next)
        (should (= calls 1))))))

(ert-deftest neomoon-iface-snap-past-last-entry-stays ()
  "Point past the last entry stays there; a gap before an entry goes forward."
  (let ((neomoon-iface-entries-function
         (lambda () (list (list 0 5 nil 'text) (list 10 15 nil 'text)))))
    (with-temp-buffer
      (insert (make-string 40 ?x))
      (progn
        (goto-char 30)
        (neomoon-iface--snap)
        (should (= (point) 30))
        (goto-char 7)
        (neomoon-iface--snap)
        (should (= (point) 10))))))

;; The user could not move point above the last message: a line up from an entry's
;; first line lands in the blank gap above it, and the snap pushed it back down.
(ert-deftest neomoon-iface-snap-up-into-gap-goes-up ()
  "A gap reached by moving up goes to the end of the entry above it."
  (let ((neomoon-iface-entries-function
         (lambda () (list (list 1 5 nil 'text) (list 10 15 nil 'text)))))
    (with-temp-buffer
      (insert (make-string 40 ?x))
      (progn
        (goto-char 10)
        (neomoon-iface--pre-command)
        (goto-char 7)
        (neomoon-iface--snap)
        (should (= (point) 4))
        (neomoon-iface--pre-command)
        (goto-char 2)
        (neomoon-iface--snap)
        (should (= (point) 2))))))

;; Clicks at one spot in a gap hopped between the lines above and below it.
(ert-deftest neomoon-iface-click-into-gap-stays ()
  "A mouse press in a gap leaves point there, however often it repeats."
  (let ((neomoon-iface-entries-function
         (lambda () (list (list 1 5 nil 'text) (list 10 15 nil 'text))))
        (last-command-event (list 'mouse-1 (list nil 7 '(0 . 0) 0))))
    (cl-letf (((symbol-function 'evil-neomoon-interface-state-p) #'always))
      (with-temp-buffer
        (insert (make-string 40 ?x))
        (dolist (from '(12 2 12))
          (goto-char from)
          (neomoon-iface--pre-command)
          (goto-char 7)
          (neomoon-iface--post-command)
          (should (= (point) 7))
          ;; evil's click re-enters the state, whose entry hook snaps
          (neomoon-iface--snap)
          (should (= (point) 7)))))))

(provide 'neomoon-iface-test)
;;; neomoon-iface-test.el ends here

(ert-deftest neomoon-iface-tab-folds-or-says-nothing ()
  (neomoon-iface-tests--with-session
    (should (eq (neomoon-iface-tests--key "TAB") 'neomoon-iface-toggle-fold))
    (should (eq (neomoon-iface-tests--key "]i") 'neomoon-iface-next-item))
    (cl-letf (((symbol-function 'neomoon-iface--foldable-p) #'ignore)
              ((symbol-function 'message) (lambda (f &rest _) (setq neomoon-iface-tests--said f))))
      (defvar neomoon-iface-tests--said nil)
      (neomoon-iface-toggle-fold)
      (should (string-match-p "Nothing to fold" neomoon-iface-tests--said)))))
