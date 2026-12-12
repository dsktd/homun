;;; neomoon-labels-test.el --- ERT: rule 10 of docs/emacs-ui.md, one label per window -*- lexical-binding: t -*-
;; Each view is put in its region of the layout and checked: its name and state are on the
;; mode line, and it has no header line unless that line is a row of controls.

(require 'ert)
(require 'cl-lib)
(require 'dbus)
(defvar claude-service-dir (make-temp-file "svc" t))
(dolist (lib '(claude neomoon-layout claude-transcript claude-compose claude-board claude-doctor
               claude-follow claude-events claude-agent claude-workflow claude-run-detail
               claude-task-detail neomoon-stage-store neomoon-work neomoon-tree neomoon-updates
               neomoon-for-you neomoon-ask claude-update claude-transcript-source
               neomoon-activity claude-transcript-past claude-questions))
(defvar claude-transcript-phone)
  (require lib))

;; `format-mode-line' returns "" in batch, so walk the spec: strings, (:eval FORM), lists, variables.
(defun neomoon-labels-test--text (spec)
  (cond ((stringp spec) spec)
        ((eq (car-safe spec) :eval) (neomoon-labels-test--text (eval (cadr spec) t)))
        ((eq (car-safe spec) :propertize) (neomoon-labels-test--text (cadr spec)))
        ((consp spec) (mapconcat #'neomoon-labels-test--text spec ""))
        ((and spec (symbolp spec) (boundp spec)) (neomoon-labels-test--text (symbol-value spec)))
        (t "")))

(defmacro neomoon-labels-test--layout (&rest body)
  "Run BODY in a frame with the wide layout, locked."
  (declare (indent 0))
  `(let ((neomoon-layout-lock t) (neomoon-layout-narrow-width 1) (neomoon-layout-orientation 'wide)
         (neomoon-layout-compose-lines 4)
         ;; empty update and host dirs: the host's staged image or live code would be the state
         (claude-update-dir (make-temp-file "homun-update" t))
         (claude-update-host-dir (make-temp-file "homun-host" t))
         ;; the plan usage is no label: a batch frame has no tab bar, so `frame' would put it on
         ;; the board's header line (neomoon-usage-test covers where it goes)
         (neomoon-usage-position nil)
         (config (current-window-configuration)))
     (unwind-protect (progn (neomoon-layout--build) ,@body)
       (let ((ignore-window-parameters t) (neomoon-layout-lock nil))
         (neomoon-layout-lock-apply)
         (set-window-configuration config)))))

(defun neomoon-labels-test--check (buffer region &optional state)
  "Assert rule 10 for BUFFER, which belongs in REGION and whose state reads STATE (a regexp)."
  (should (eq region (neomoon-layout-region buffer)))
  (let ((window (neomoon-layout-window region)))
    (set-window-dedicated-p window nil)
    (set-window-buffer window buffer)
    (neomoon-layout--lock-window window)
    (with-current-buffer buffer
      ;; The view picker's icon is a window's own control, not the view's header
      (let ((header (or (and (not (equal (window-parameter window 'header-line-format)
                                         '(:eval (neomoon-picker-header))))
                             (window-parameter window 'header-line-format))
                        header-line-format)))
        ;; The mode line: the name, then the state (the wide transcript has none: compose's carries it)
        (should (eq (if (eq region 'transcript) 'none neomoon-layout-lock-mode-line)
                    (window-parameter window 'mode-line-format)))
        (when (and state (not (eq region 'transcript)))
          (should (string-match-p state (neomoon-labels-test--text '(mode-line-process neomoon-label-state)))))
        ;; The header line: none, or the recipient (the phone adds pills) without the state
        (if (not (eq region 'compose))
            (should-not header)
          (let ((text (neomoon-labels-test--text header)))
            (when state (should-not (string-match-p state text)))))))))

(defmacro neomoon-labels-test--view (id region name state &rest setup)
  "A test named ID: the buffer NAME, made by SETUP, follows the rule in REGION with STATE."
  (declare (indent 4))
  `(ert-deftest ,(intern (format "neomoon-labels-%s" id)) ()
     (neomoon-labels-test--layout
       (let ((buffer (get-buffer-create ,name)))
         (unwind-protect
             (progn (with-current-buffer buffer ,@setup)
                    (neomoon-labels-test--check buffer ',region ,state))
           ;; the buffer's own hooks (a question buffer writes a declined answer) stay out
           (with-current-buffer buffer
             (setq-local kill-buffer-hook nil)
             (set-buffer-modified-p nil))
           (kill-buffer buffer))))))

(ert-deftest neomoon-labels-mode-line-is-name-then-state ()
  (let ((parts (flatten-tree neomoon-layout-lock-mode-line)))
    (should (< (seq-position parts "%b") (seq-position parts 'neomoon-label-state)))))

;;;; The regions

(neomoon-labels-test--view transcript transcript "*transcript: labels*" "updated"
  (claude-transcript-mode)
  (claude-transcript--set-header "Transcript")
  (claude-touch))

(neomoon-labels-test--view board board "*claude-board*" "3 running"
  (claude-board-mode)
  (setq header-line-format (claude-board--header))
  (setq-local claude-board--header-status " · 3 running"))

(ert-deftest neomoon-labels-compose ()
  "The compose box keeps its row of controls (the recipient); a failed send is state."
  (neomoon-labels-test--layout
    (cl-letf (((symbol-function 'claude-compose--failed-any) (lambda (&rest _) '(:error "boom")))
              ((symbol-function 'claude-compose--manager-p) (lambda (&rest _) t)))
      (let ((buffer (claude-compose--buffer)))
        (unwind-protect (neomoon-labels-test--check buffer 'compose "not sent: boom")
          (kill-buffer buffer))))))

(ert-deftest neomoon-labels-compose-open-box-after-a-reload ()
  "A box opened by older code, its state still on the header line, gets the label
state when the file is loaded again."
  (neomoon-labels-test--layout
    (cl-letf (((symbol-function 'claude-compose--failed-any) (lambda (&rest _) '(:error "boom")))
              ((symbol-function 'claude-compose--manager-p) (lambda (&rest _) t)))
      (let ((buffer (claude-compose--buffer)))
        (unwind-protect
            (progn (with-current-buffer buffer (kill-local-variable 'neomoon-label-state))
                   (claude-compose--label-open-boxes)
                   (neomoon-labels-test--check buffer 'compose "not sent: boom"))
          (kill-buffer buffer))))))

(neomoon-labels-test--view stage-scene stage "*stage labels*" nil (neomoon-stage-mode))
(neomoon-labels-test--view stage-work stage neomoon-work-buffer nil (neomoon-work-mode))
(neomoon-labels-test--view stage-tree stage neomoon-tree-buffer nil (neomoon-tree-mode))
(neomoon-labels-test--view events stage claude-events-buffer-name "updated"
  (claude-events-mode)
  (claude-touch))
(neomoon-labels-test--view workflow stage "*claude run*" nil (claude-workflow-mode))
(neomoon-labels-test--view source stage "*source: 01234567*" "message text"
  (claude-transcript-source-mode)
  (setq claude-transcript-source--entry '((uuid . "0123456789") (message (content . "hello"))))
  (claude-transcript-source--draw))
(neomoon-labels-test--view ask-timeout stage (claude--ask-buffer-name "labels") "Timed out"
  (claude-ask-mode)
  (claude-ask-timeout "labels"))
(neomoon-labels-test--view questions stage (claude--ask-buffer-name "labels-q") "2 more after this"
  (org-claude-mode)
  (claude-questions--setup "labels-q")
  (setq claude-questions--more 2))
(neomoon-labels-test--view ask stage neomoon-ask-buffer (regexp-quote neomoon-ask-model) (neomoon-ask-mode))

;;;; Views that take the transcript's region

(neomoon-labels-test--view follow transcript "*claude-follow*" nil (claude-follow-mode))
(neomoon-labels-test--view agent transcript "*claude-agent: labels*" nil (claude-agent-mode))
(neomoon-labels-test--view agent-tasks transcript claude-agent-tasks-buffer-name nil (claude-agent-tasks-mode))
(neomoon-labels-test--view run-detail transcript claude-run-detail-buffer nil (claude-run-detail-mode))
(neomoon-labels-test--view task-detail transcript claude-task-detail-buffer nil (claude-task-detail-mode))
(neomoon-labels-test--view activity stage neomoon-activity-buffer "worker-1 · live"
  (neomoon-activity-mode)
  (setq neomoon-activity--target '(:name "worker-1") neomoon-activity--status "live"))
(ert-deftest neomoon-labels-activity-preview ()
  (neomoon-labels-test--layout
    (let ((buffer (neomoon-activity--preview '(:preview "one\ntwo\n" :pline 1 :line 2))))
      (unwind-protect (neomoon-labels-test--check buffer 'stage "line 2 · transcript")
        (kill-buffer buffer)))))
(ert-deftest neomoon-labels-activity-phone ()
  "The phone has no label line: the activity view's agent and status stay on its header line."
  (let ((claude-transcript-phone t))
    (with-temp-buffer
      (neomoon-activity-mode)
      (setq neomoon-activity--target '(:name "worker-1") neomoon-activity--status "failed: gone")
      (should (string-match-p "worker-1 · failed: gone" (neomoon-labels-test--text header-line-format)))
      (should-not neomoon-label-state))))
(neomoon-labels-test--view past transcript "*past: manager*" "foo (3 hits)"
  (claude-transcript-past-mode)
  (setq claude-transcript-past--query "foo" claude-transcript-past--count 3))
(neomoon-labels-test--view updates transcript neomoon-updates-buffer nil (neomoon-updates-mode))
(neomoon-labels-test--view for-you transcript neomoon-for-you-buffer nil (neomoon-for-you-mode))

(ert-deftest neomoon-labels-no-title-header-without-claude-header ()
  "Where claude.el is not loaded, a page still puts no title on a header line."
  (cl-letf (((symbol-function 'claude-header) nil))
    (dolist (mode '(neomoon-updates-mode neomoon-for-you-mode))
      (with-temp-buffer
        (funcall mode)
        (should-not header-line-format)))))

;;;; The phone

(ert-deftest neomoon-labels-phone ()
  "The phone has no label lines: the transcript's mode line is the tab row, the
other regions have none, and its header lines are rows of pills."
  (let ((neomoon-layout-phone t))
    (neomoon-labels-test--layout
      (dolist (entry (neomoon-layout--windows))
        (should (equal (window-parameter (cdr entry) 'mode-line-format)
                       (if (eq (car entry) 'transcript) '(:eval (neomoon-layout-narrow-tabs)) 'none)))))))

(provide 'neomoon-labels-test)
;;; neomoon-labels-test.el ends here
