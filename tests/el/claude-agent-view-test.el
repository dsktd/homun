;;; claude-agent-view-test.el --- ERT for claude-agent-view.el -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -l tests/el/claude-agent-view-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'claude-agent-view)
(require 'claude-transcript)
(require 'claude-compose)

(defmacro claude-agent-view-test--with (&rest body)
  "Run BODY with two transcript buffers in one window; BODY sees WINDOW, MAIN, SUB, and a
compose stub log SHOWN."
  `(let* ((main (generate-new-buffer " main"))
          (sub (generate-new-buffer " sub"))
          (shown nil)
          (window (selected-window)))
     (unwind-protect
         (progn
           (set-window-buffer window main)
           (set-frame-parameter nil 'claude-agent-view nil)
           (cl-letf (((symbol-function 'claude-transcript-buffer) (lambda (_f) sub))
                     ((symbol-function 'claude-agent-view--window) (lambda () window))
                     ((symbol-function 'claude-compose--pair) (lambda () (push 'pair shown)))
                     ((symbol-function 'claude-compose--show)
                      (lambda (r) (push (list 'show (claude-compose-route-role r)) shown)))
                     ((symbol-function 'claude-compose--visible-routes) #'ignore)
                     ;; A real route: its accessors are inlined where claude-compose was
                     ;; loaded first, so a stub of them holds in some load orders only
                     ((symbol-function 'claude-compose--route-for-file)
                      (lambda (f) (and (string-suffix-p "main.jsonl" f)
                                       (claude-compose-route--make :role 'manager :buffer "*box*")))))
             (with-current-buffer main (setq-local claude-transcript--file "/s/main.jsonl"))
             ,@body))
       (set-frame-parameter nil 'claude-agent-view nil)
       (kill-buffer main) (kill-buffer sub))))

(ert-deftest claude-agent-view-open-and-leave ()
  (claude-agent-view-test--with
   (should (eq (claude-agent-view-state) 'main))
   (claude-agent-view-open "/s/subagents/agent-1.jsonl")
   (should (equal (claude-agent-view-state) '(viewing "/s/subagents/agent-1.jsonl")))
   (should (eq (window-buffer window) sub))
   (should (equal shown '(pair)))
   (setq shown nil)
   (claude-agent-view-leave)
   (should (eq (claude-agent-view-state) 'main))
   (should (eq (window-buffer window) main))
   (should (equal (cadr (assq 'show shown)) 'manager))))

(ert-deftest claude-agent-view-second-agent-keeps-first-previous ()
  (claude-agent-view-test--with
   (claude-agent-view-open "/s/subagents/agent-1.jsonl")
   (claude-agent-view-open "/s/subagents/agent-2.jsonl")
   (claude-agent-view-leave)
   (should (eq (window-buffer window) main))))

(ert-deftest claude-agent-view-chattable-keeps-compose ()
  (claude-agent-view-test--with
   (claude-agent-view-open "/s/main.jsonl")
   (should (equal shown '((show manager))))))

;;; q in a subagent: back to the parent, point on the card it was opened from

(require 'evil nil t)
(require 'neomoon-iface)
(declare-function evil-get-auxiliary-keymap "evil-core")

(defun claude-agent-view-test--q-commands ()
  "The commands q runs in a transcript: plain and, with Evil on the `load-path' (the
suite's Emacs has none), Evil normal and the interface state."
  (cons (keymap-lookup claude-transcript-mode-map "q")
        (when (featurep 'evil)
          (list (lookup-key (evil-get-auxiliary-keymap claude-transcript-mode-map 'normal) "q")
                (lookup-key (evil-get-auxiliary-keymap claude-transcript-mode-map 'neomoon-interface)
                            "q")))))

(defmacro claude-agent-view-test--tree (&rest body)
  "BODY sees WINDOW and buffers MAIN (a card on line 3), SUB (a card on line 2), SUB2."
  `(let* ((main (generate-new-buffer " main"))
          (sub (generate-new-buffer " sub"))
          (sub2 (generate-new-buffer " sub2"))
          (window (selected-window))
          (by-file (list (cons "/s/subagents/agent-1.jsonl" sub)
                         (cons "/s/subagents/agent-2.jsonl" sub2))))
     (unwind-protect
         (cl-letf (((symbol-function 'claude-transcript-buffer)
                    (lambda (f) (cdr (assoc f by-file))))
                   ((symbol-function 'claude-agent-view--window) (lambda () window))
                   ((symbol-function 'claude-compose--pair) #'ignore)
                   ((symbol-function 'claude-compose--show) #'ignore)
                   ((symbol-function 'claude-compose--visible-routes) #'ignore)
                   ((symbol-function 'claude-compose--route-for-file) #'ignore))
           (set-frame-parameter nil 'claude-agent-view nil)
           (dolist (b (list main sub sub2))
             (with-current-buffer b (insert "one\ntwo\nAgent card\nfour\n")))
           (with-current-buffer main (setq-local claude-transcript--file "/s/main.jsonl"))
           (set-window-buffer window main)
           (set-window-point window (with-current-buffer main (goto-char (point-min))
                                                         (forward-line 2) (point)))
           (claude-agent-view-open "/s/subagents/agent-1.jsonl")
           ,@body)
       (set-frame-parameter nil 'claude-agent-view nil)
       (mapc #'kill-buffer (list main sub sub2)))))

(defun claude-agent-view-test--line ()
  (with-current-buffer (window-buffer) (line-number-at-pos (window-point))))

(ert-deftest claude-agent-view-q-back-to-parent-card ()
  (dolist (q (claude-agent-view-test--q-commands))
    (claude-agent-view-test--tree
     (should (eq (window-buffer window) sub))
     ;; the parent's own point wanders meanwhile (a live update, another window)
     (with-current-buffer main (goto-char (point-max)))
     (call-interactively q)
     (should (eq (window-buffer window) main))
     (should (= (claude-agent-view-test--line) 3))
     (should (eq (claude-agent-view-state) 'main)))))

(ert-deftest claude-agent-view-q-nested-one-level-per-press ()
  (dolist (q (claude-agent-view-test--q-commands))
    (claude-agent-view-test--tree
     (set-window-point window (with-current-buffer sub (goto-char (point-min))
                                                   (forward-line 1) (point)))
     (claude-agent-view-open "/s/subagents/agent-2.jsonl")
     (should (eq (window-buffer window) sub2))
     (dolist (b (list main sub)) (with-current-buffer b (goto-char (point-max))))
     (call-interactively q)
     (should (eq (window-buffer window) sub))
     (should (= (claude-agent-view-test--line) 2))
     (should (equal (claude-agent-view-state) '(viewing "/s/subagents/agent-1.jsonl")))
     (call-interactively q)
     (should (eq (window-buffer window) main))
     (should (= (claude-agent-view-test--line) 3)))))

(ert-deftest claude-agent-view-q-parent-gone-falls-back ()
  (dolist (q (claude-agent-view-test--q-commands))
    (claude-agent-view-test--tree
     (claude-agent-view-open "/s/subagents/agent-2.jsonl")
     (kill-buffer sub)
     (call-interactively q)
     ;; as before: the buffer the window showed before any agent
     (should (eq (window-buffer window) main))
     (should (eq (claude-agent-view-state) 'main)))))

(ert-deftest claude-agent-view-quit-on-main-buries ()
  (claude-agent-view-test--with
   (let (buried)
     (cl-letf (((symbol-function 'bury-buffer) (lambda (&rest _) (setq buried t))))
       (claude-agent-view-quit))
     (should buried))))

(ert-deftest claude-agent-view-focus-hook-follows-open-and-leave ()
  (claude-agent-view-test--with
   (let* ((seen nil) (claude-agent-view-focus-functions (list (lambda (f) (push f seen)))))
     (claude-agent-view-open "/s/subagents/agent-1.jsonl")
     (claude-agent-view-leave)
     (should (equal seen '(nil "/s/subagents/agent-1.jsonl"))))))

(ert-deftest claude-board-focus-routes-rows ()
  (require 'claude-board)
  (let (calls)
    (cl-letf (((symbol-function 'claude-board--remember) #'ignore)
              ((symbol-function 'claude-agent-view-open) (lambda (f) (push (list 'open f) calls)))
              ((symbol-function 'claude-agent-view-leave) (lambda () (push 'leave calls)))
              ((symbol-function 'neomoon-stage-agent-open-role)
               (lambda (role) (push (list 'role role) calls)))
              ((symbol-function 'claude-board-detail) (lambda () (push 'detail calls))))
      (dolist (task '((:kind main :role manager :transcript "/s/main.jsonl")
                      (:kind main :role mechanic :transcript "/m/main.jsonl")
                      (:kind agent :transcript "/s/x/subagents/agent-1.jsonl")
                      (:kind done :key "k")))
        (cl-letf (((symbol-function 'claude-board--task) (lambda () task)))
          (claude-board-focus)))
      (should (equal (nreverse calls)
                     '(leave (role mechanic)
                             (open "/s/x/subagents/agent-1.jsonl") detail))))))

(ert-deftest claude-agent-view-pin-toggle-marks-window ()
  (save-window-excursion
    (let ((w (selected-window)))
      (should (claude-agent-view-pin-toggle w))
      (should (claude-agent-view-pinned-p w))
      (should (window-parameter w 'header-line-format))
      (should-not (claude-agent-view-pin-toggle w))
      (should-not (claude-agent-view-pinned-p w))
      (should-not (window-parameter w 'header-line-format)))))

(ert-deftest claude-agent-view-pinned-transcript-window-ignores-focus ()
  (let (seen shown)
    (cl-letf (((symbol-function 'claude-agent-view--window) (lambda () (selected-window)))
              ((symbol-function 'claude-agent-view--show) (lambda (&rest _) (setq shown t)))
              ((symbol-function 'claude-transcript-buffer) #'ignore))
      (let ((claude-agent-view-focus-functions (list (lambda (f) (push f seen)))))
        (set-window-parameter nil 'neomoon-pinned t)
        (unwind-protect
            (progn (claude-agent-view-open "/s/subagents/a.jsonl")
                   (should-not shown)
                   (should (equal seen '("/s/subagents/a.jsonl"))))
          (set-window-parameter nil 'neomoon-pinned nil))))))

(ert-deftest claude-board-follow-target-rows ()
  (require 'claude-board)
  (should (eq (claude-board--follow-target '(:all t)) 'all))
  (should (eq (claude-board--follow-target '(:kind main :role manager :transcript "/m.jsonl")) 'main))
  (should (equal (claude-board--follow-target '(:kind agent :transcript "/s/subagents/a.jsonl"))
                 "/s/subagents/a.jsonl"))
  (should-not (claude-board--follow-target '(:kind done :key "k")))
  ;; an app's row follows to its action
  (should (eq (claude-board--follow-target '(:kind container :desc "x" :action ignore)) 'ignore)))
