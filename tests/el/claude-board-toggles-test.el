;;; claude-board-toggles-test.el --- ERT for the board's toggles transient -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -l tests/el/claude-board-toggles-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'cl-lib)
(require 'claude-board)
(require 'claude-settings)
(require 'claude-follow)
(require 'neomoon-app-follow)
(require 'claude-approve)
(require 'claude-compose)
(require 'claude-transcript)

(defalias 'claude-board-toggles-test--real-meters (symbol-function 'claude-board--meters))

(defmacro claude-board-toggles-test--with-board (&rest body)
  "Run BODY in a board shown in the selected window, its sources stubbed, with
settings kept in a scratch file and the variables the toggles set put back after."
  `(let* ((file (make-temp-file "board-toggles" nil ".eld"))
          (claude-settings-file file)
          (claude-settings--defaults nil)
          (claude-settings--pending nil)
          (saved (mapcar (lambda (row) (cons (nth 1 row) (default-value (nth 1 row))))
                         (claude-board--toggle-rows))))
     (delete-file file)
     (unwind-protect
         (cl-letf (((symbol-function 'claude-board--mains) #'ignore)
                   ((symbol-function 'claude-board--tasks) #'ignore)
                   ((symbol-function 'claude-board--meters) #'ignore)
                   ((symbol-function 'claude-touch) #'ignore)
                   ((symbol-function 'claude-settings-refresh) #'ignore))
           (with-temp-buffer
             (claude-board-mode)
             (set-window-buffer (selected-window) (current-buffer))
             (progn ,@body)))
       (neomoon-sched-cancel 'settings-save)
       (pcase-dolist (`(,var . ,value) saved) (set-default var value))
       (ignore-errors (delete-file file)))))

(ert-deftest claude-board-toggles-table-is-complete ()
  (dolist (var '(claude-board-visible-columns
                 claude-follow-auto claude-transcript-follow-preference
                 claude-approve-auto-deny claude-compose-auto-open))
    (should (seq-find (lambda (row) (eq (nth 1 row) var)) (claude-board--toggle-rows))))
  ;; the keys are unique
  (should (= (length (claude-board--toggle-rows))
             (length (delete-dups (mapcar #'car (copy-sequence (claude-board--toggle-rows))))))))

(ert-deftest claude-board-toggle-suffix-flips-and-persists ()
  (claude-board-toggles-test--with-board
   (setq-default claude-follow-auto t)
   (let ((row (seq-find (lambda (r) (eq (nth 1 r) 'claude-follow-auto))
                        (claude-board--toggle-rows))))
     (should (string-match-p "on" (claude-board--toggle-description row)))
     (funcall (claude-board--toggle-command row))
     (should-not (default-value 'claude-follow-auto))
     (should (string-match-p "off" (claude-board--toggle-description row)))
     ;; kept in the settings store, not customize
     (claude-settings--flush)
     (should (equal '(nil) (list (alist-get 'claude-follow-auto
                                            (claude-settings--saved) 'missing))))
     (funcall (claude-board--toggle-command row))
     (should (default-value 'claude-follow-auto)))))

(ert-deftest claude-board-toggle-suffixes-set-every-setting ()
  (claude-board-toggles-test--with-board
   (dolist (row (claude-board--toggle-rows))
     (let ((var (nth 1 row)) (before nil))
       (setq before (claude-board--toggle-on-p var))
       (funcall (claude-board--toggle-command row))
       (should-not (eq before (claude-board--toggle-on-p var)))
       (funcall (claude-board--toggle-command row))
       (should (eq before (claude-board--toggle-on-p var)))))))

(ert-deftest claude-board-toggle-descriptions-say-what-and-state ()
  (dolist (row (claude-board--toggle-rows))
    (should (string-match-p (regexp-quote (nth 2 row)) (claude-board--toggle-description row)))
    (should (string-match-p (regexp-quote (nth 3 row)) (claude-board--toggle-description row)))
    (should (string-match-p "\\<o\\(n\\|ff\\)\\>" (claude-board--toggle-description row)))))

(ert-deftest claude-board-toggle-activity-history-is-the-latest-column ()
  (claude-board-toggles-test--with-board
   (setq-default claude-board-visible-columns (list 'latest 'age))
   (should (claude-board--toggle-on-p 'claude-board-visible-columns))
   (funcall (claude-board--toggle-command
             (seq-find (lambda (r) (eq (nth 1 r) 'claude-board-visible-columns))
                       (claude-board--toggle-rows))))
   (should-not (memq 'latest claude-board-visible-columns))
   (should-not (claude-board--toggle-on-p 'claude-board-visible-columns))))

(ert-deftest claude-board-header-names-the-toggles-off-their-default ()
  (claude-board-toggles-test--with-board
   (claude-board--draw t)
   (setq-default claude-compose-auto-open t)
   (should (equal "" (claude-board--header-status)))
   (claude-settings-set 'claude-compose-auto-open nil)
   (should (string-match-p "Compose" (claude-board--header-status)))
   (claude-settings-set 'claude-compose-auto-open t)
   (should (equal "" (claude-board--header-status)))))

(ert-deftest claude-board-s-opens-the-toggles-menu ()
  (should (eq 'claude-board-toggles-menu (lookup-key claude-board-mode-map "s")))
  (should (string-match-p "claude-board-toggles-menu"
                          (format "%S" (get 'neomoon-menu-board 'transient--layout))))
  (should (fboundp 'claude-board-toggles-menu))
  (should (get 'claude-board-toggles-menu 'transient--prefix)))

(ert-deftest claude-board-no-bottom-strip ()
  (claude-board-toggles-test--with-board
   (claude-board--draw t)
   (should-not (string-match-p "⚙" (buffer-string)))
   (should-not mode-line-format)
   (should-not (fboundp 'claude-board--quick-strip))))

(ert-deftest claude-board-header-has-no-auto-deny ()
  (claude-board-toggles-test--with-board
   (cl-letf (((symbol-function 'claude-board--meters)
              #'claude-board-toggles-test--real-meters))
     (claude-board--draw t)
     (should (string-match-p "Settings" (buffer-string)))
     (should (string-match-p "Toggles" (buffer-string)))
     (let ((case-fold-search nil))
       (should-not (string-match-p "Auto-deny" (buffer-string)))))))

(ert-deftest claude-board-toggles-button-shows-its-key-only-where-it-works ()
  (claude-board-toggles-test--with-board
   (cl-letf (((symbol-function 'claude-board--meters)
              #'claude-board-toggles-test--real-meters))
     (rename-buffer "*claude-board*" t)
     (claude-board--draw t)
     ;; the board is selected and `s' is its menu: the key shows
     (should (string-match-p "Toggles \\[s\\]" (claude-board-toggles-test--text)))
     ;; a client without a keyboard, or another window selected: no key
     (let ((widgetry-no-keyboard t))
       (widgetry-button--sync)
       (should-not (string-match-p "\\[s\\]" (claude-board-toggles-test--text))))
     ;; and back
     (widgetry-button--sync)
     (should (string-match-p "Toggles \\[s\\]" (claude-board-toggles-test--text))))))

(ert-deftest claude-board-state-changes-neither-redraw-nor-edit-the-board ()
  ;; evil state switches and window selections settle the buttons in place:
  ;; no board draw, no edit of its text
  (claude-board-toggles-test--with-board
   (cl-letf (((symbol-function 'claude-board--meters)
              #'claude-board-toggles-test--real-meters))
     (rename-buffer "*claude-board*" t)
     (claude-board--draw t)
     (widgetry-button--sync)
     (let ((draws 0) (edits 0) (shown (selected-window)))
       (add-hook 'after-change-functions (lambda (&rest _) (cl-incf edits)) nil t)
       (advice-add 'claude-board--draw :before (lambda (&rest _) (cl-incf draws)))
       (unwind-protect
           (let ((other (split-window)))
             (set-window-buffer other (get-buffer-create " *board-other*"))
             (dotimes (_ 3)
               (select-window other) (widgetry-button--sync)
               (select-window shown) (widgetry-button--sync)
               (let ((evil-local-mode t))
                 (dolist (state '(insert normal))
                   (let ((evil-state state)) (widgetry-button--sync))))))
         (advice-remove 'claude-board--draw (lambda (&rest _) nil))
         (advice-mapc (lambda (f _) (advice-remove 'claude-board--draw f)) 'claude-board--draw))
       (should (= 0 draws))
       (should (= 0 edits))))))

(ert-deftest claude-board-selection-changes-never-draw-the-board-again ()
  ;; A selection or evil state change, even while a draw runs, neither draws the
  ;; board again nor repeats its header.
  (claude-board-toggles-test--with-board
   (rename-buffer "*claude-board*" t)
   (let ((map (make-sparse-keymap)))
     (define-key map "s" #'claude-board-toggles-menu)
     (use-local-map map))
   (cl-letf (((symbol-function 'claude-board--meters)
              (lambda (&rest _)
                (insert "BOARD-HEADER\n")
                (widget-create 'widgetry-button :value " Toggles "
                               :key '("s" . claude-board-toggles-menu))
                (widget-setup)
                (insert "\n")
                ;; state changes land in the middle of a draw
                (run-hook-with-args 'window-selection-change-functions nil)
                (run-hooks 'evil-normal-state-entry-hook 'evil-insert-state-entry-hook))))
     (let ((other (split-window)) (shown (selected-window)))
       (set-window-buffer other (get-buffer-create " *board-other*"))
       (claude-board--draw t)
       (dotimes (_ 3)
         (select-window other)
         (run-hook-with-args 'window-selection-change-functions nil)
         (select-window shown)
         (run-hook-with-args 'window-selection-change-functions nil)
         (when (fboundp 'widgetry-button--sync) (widgetry-button--sync))))
     (should (= 1 (how-many "BOARD-HEADER" (point-min) (point-max)))))))

(defun claude-board-toggles-test--text ()
  "The board's text with the displayed button strings put in."
  (string-replace " " " "
                  (mapconcat (lambda (o) (let ((d (overlay-get o 'display))) (if (stringp d) d "")))
                             (overlays-in (point-min) (point-max)) "")))

(ert-deftest claude-board-toggles-menu-children-parse ()
  ;; every suffix of the menu is built, with its key, command and a live description
  (let ((children (claude-board--toggle-children nil)))
    (should (= (length children) (length (claude-board--toggle-rows))))
    (dolist (child children)
      (let ((spec (cdr child)))
        (should (commandp (plist-get spec :command)))
        (should (stringp (plist-get spec :key)))
        (should (string-match-p "\\<o\\(n\\|ff\\)\\>"
                                (funcall (plist-get spec :description))))))))

(provide 'claude-board-toggles-test)
;;; claude-board-toggles-test.el ends here
