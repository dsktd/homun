;;; neomoon-focus-layout-test.el --- ERT for the focus shape of neomoon-layout.el -*- lexical-binding: t; -*-
;; emacs --batch -L container/emacs -L <evil> -l tests/el/neomoon-focus-layout-test.el -f ert-run-tests-batch-and-exit

;;; Code:

(require 'ert)
(require 'neomoon-apps)
(neomoon-apps-load)
(require 'claude)
(require 'claude-transcript)
(require 'claude-transcript-focus)
(require 'neomoon-layout)
(require 'neomoon-iface)
(require 'evil nil t)

(defconst neomoon-focus-layout-test--fixture
  (expand-file-name "claude-transcript-fixture.jsonl"
                    (file-name-directory (or load-file-name buffer-file-name))))

(defun neomoon-focus-layout-test--state ()
  "Windows of the selected frame as (REGION BUFFER START), left to right."
  (mapcar (lambda (w) (list (window-parameter w 'neomoon-region) (window-buffer w) (window-start w)))
          (window-list nil 'no-minibuf)))

(defmacro neomoon-focus-layout-test--with (&rest body)
  "Run BODY in the four-region layout with a transcript of the fixture shown."
  (declare (indent 0))
  `(let* ((dir (make-temp-file "homun-focus" t))
          (file (expand-file-name "session.jsonl" dir))
          (claude-transcript-projects-directory dir)
          (neomoon-layout-lock t) (neomoon-layout-narrow-width 1)
          (neomoon-layout-orientation 'wide) (neomoon-layout-compose-lines 4)
          (config (current-window-configuration))
          (compose (generate-new-buffer " compose-test"))
          (transcript (generate-new-buffer " transcript-test")))
     (copy-file neomoon-focus-layout-test--fixture file)
     (unwind-protect
         (progn
           (set-frame-size nil 120 50)
           (neomoon-layout--build)
           (with-current-buffer transcript
             (claude-transcript-mode)
             (setq claude-transcript--file file)
             (claude-transcript--render claude-transcript-tail-turns))
           (neomoon-layout-show transcript (neomoon-layout-window 'transcript))
           (neomoon-layout-show compose (neomoon-layout-window 'compose))
           (select-window (neomoon-layout-window 'compose))
           ,@body)
       (let ((ignore-window-parameters t) (neomoon-layout-lock nil))
         (when-let* ((b (get-buffer (format "*focus: %s*" (file-name-base file))))) (kill-buffer b))
         (set-frame-parameter nil (quote neomoon-layout-focus) nil)
         (neomoon-layout-lock-apply)
         (set-window-configuration config)
         (kill-buffer compose) (kill-buffer transcript)
         (delete-directory dir t)))))

(ert-deftest neomoon-focus-layout-toggle-enters-and-restores ()
  (neomoon-focus-layout-test--with
    (set-window-start (neomoon-layout-window 'transcript) 5)
    (let ((before (neomoon-focus-layout-test--state)))
      (neomoon-layout-focus-toggle)
      (should (= 2 (length (window-list nil 'no-minibuf (frame-first-window)))))
      (should (eq 'focus (neomoon-layout--shape)))
      (let ((view (neomoon-layout-window 'transcript))
            (compose (neomoon-layout-window 'compose)))
        (should (provided-mode-derived-p (buffer-local-value 'major-mode (window-buffer view))
                                         'claude-transcript-focus-mode))
        (should (eq (window-buffer compose) (get-buffer " compose-test")))
        (should (< (window-top-line view) (window-top-line compose)))
        (should (= (window-total-height compose) 4))
        (ert-info ("the buffer-local size hook gets a window, not a frame")
          (claude-transcript-focus--size-changed view)
          (claude-transcript-focus--size-changed (selected-frame))))
      (neomoon-layout-focus-toggle)
      (should (equal before (neomoon-focus-layout-test--state)))
      (should-not (frame-parameter nil 'neomoon-layout-focus))
      (should (eq 'wide (neomoon-layout--shape))))))

(ert-deftest neomoon-focus-layout-q-restores-windows ()
  (neomoon-focus-layout-test--with
    (let ((before (sort (mapcar #'car (neomoon-focus-layout-test--state)) #'string<)))
      (select-window (neomoon-layout-window 'transcript))
      (claude-transcript-focus)
      (should (= 2 (length (window-list nil 'no-minibuf (frame-first-window)))))
      (with-current-buffer (window-buffer (neomoon-layout-window 'transcript))
        (claude-transcript-focus-quit))
      (should (equal before (sort (mapcar #'car (neomoon-focus-layout-test--state)) #'string<)))
      (should (derived-mode-p 'claude-transcript-mode)))))

(ert-deftest neomoon-focus-layout-starts-in-interface-state ()
  (skip-unless (featurep 'evil))
  (should (eq (evil-initial-state 'claude-transcript-focus-mode) 'neomoon-interface)))

;; In the focus view j, k and ]] move, i selects the box in insert state and typing lands there
(ert-deftest neomoon-focus-layout-keys-navigate-and-compose ()
  (skip-unless (featurep 'evil))
  (let ((was evil-mode))
    (evil-mode 1)
    (unwind-protect
        (neomoon-focus-layout-test--with
          (neomoon-layout-focus-toggle)
          (let ((view (selected-window)))
            (should (eq evil-state 'neomoon-interface))
            ;; the node transcript follows its end, so the view opens on the last entry
            (with-current-buffer (window-buffer view)
              (goto-char (point-min))
              (set-window-point view (point-min)))
            (execute-kbd-macro (kbd "M-j"))
            (should (eq last-command 'neomoon-iface-next))
            (execute-kbd-macro (kbd "]]"))
            (should (eq last-command 'neomoon-iface-next-turn))
            (execute-kbd-macro (kbd "i"))
            (should (eq (selected-window) (neomoon-layout-window 'compose)))
            (should (eq evil-state 'insert))
            (should (eq (buffer-local-value 'evil-state (window-buffer view)) 'neomoon-interface))
            (execute-kbd-macro (kbd "test"))
            (should (equal (with-current-buffer " compose-test" (buffer-string)) "test"))))
      (unless was (evil-mode -1)))))

;; The live cockpit: the files loaded again in today's order, the real compose
;; box, a view left over from before in normal state
(ert-deftest neomoon-focus-layout-live-loaded-typing ()
  (skip-unless (featurep 'evil))
  (require 'claude-compose)
  (let ((was evil-mode))
    (evil-mode 1)
    (dolist (file '("claude-compose" "neomoon-iface" "claude-transcript-focus"))
      (load (locate-library (concat file ".el")) nil t))
    (unwind-protect
        (neomoon-focus-layout-test--with
          (let ((box (claude-compose--buffer)))
            (neomoon-layout-show box (neomoon-layout-window 'compose))
            (select-window (neomoon-layout-window 'compose))
            (evil-normal-state)
            (execute-kbd-macro (kbd "TAB"))
            (should (derived-mode-p 'claude-transcript-focus-mode))
            (dolist (state '(neomoon-interface normal))
              (select-window (neomoon-layout-window 'transcript))
              (evil-change-state state)
              (execute-kbd-macro (kbd "i"))
              (should (eq (window-buffer (selected-window)) box))
              (should (eq evil-state 'insert))
              (execute-kbd-macro (kbd "cat")))
            (should (equal (with-current-buffer box (buffer-string)) "catcat"))
            (with-current-buffer box (erase-buffer))))
      (unless was (evil-mode -1)))))

;;; Zoom

(ert-deftest neomoon-zoom-restores-tree-while-locked ()
  (neomoon-focus-layout-test--with
    (should neomoon-layout-lock)
    (set-window-start (neomoon-layout-window 'transcript) 5)
    (set-window-point (neomoon-layout-window 'transcript) 9)
    (select-window (neomoon-layout-window 'transcript))
    (let ((before (neomoon-focus-layout-test--state))
          (points (mapcar #'window-point (window-list nil 'no-minibuf))))
      (neomoon-layout-zoom-toggle)
      (should (= 1 (length (window-list nil 'no-minibuf))))
      (should (equal neomoon-layout-zoom-mode-line
                     (window-parameter (selected-window) 'mode-line-format)))
      (neomoon-layout-zoom-toggle)
      (should-not (frame-parameter nil 'neomoon-layout-zoom))
      (should (equal before (neomoon-focus-layout-test--state)))
      (should (equal points (mapcar #'window-point (window-list nil 'no-minibuf))))
      (should (eq 'wide (neomoon-layout--shape))))))

(ert-deftest neomoon-zoom-is-not-persisted ()
  (neomoon-focus-layout-test--with
    (let ((neomoon-layout-saved-file (make-temp-file "zoom-saved"))
          (neomoon-layout--state nil))
      (delete-file neomoon-layout-saved-file)
      (select-window (neomoon-layout-window 'compose))
      (neomoon-layout-zoom-toggle)
      (neomoon-layout--persist)
      (neomoon-layout--save)
      (should-not (file-exists-p neomoon-layout-saved-file))
      (should-not neomoon-layout--state)
      (neomoon-layout-zoom-toggle))))

(ert-deftest neomoon-zoom-q-in-view-keeps-restore ()
  (neomoon-focus-layout-test--with
    (let ((before (sort (mapcar #'car (neomoon-focus-layout-test--state)) #'string<)))
      (select-window (neomoon-layout-window 'transcript))
      (neomoon-layout-zoom-toggle)
      (with-current-buffer (window-buffer) (ignore-errors (quit-window)))
      (neomoon-layout-zoom-toggle)
      (should (equal before (sort (mapcar #'car (neomoon-focus-layout-test--state)) #'string<))))))

;;; neomoon-focus-layout-test.el ends here
