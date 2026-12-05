;;; neomoon-key-hints-test.el --- ERT: no key hint in header or mode lines by default -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -l tests/el/neomoon-key-hints-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'dbus)
(defvar claude-service-dir (make-temp-file "svc" t))
(dolist (lib '(claude claude-transcript claude-compose claude-board claude-doctor claude-follow neomoon-stage-store))
  (require lib nil t))

(defconst neomoon-key-hints-test--key
  (rx (or (seq (any "CM") "-" (any "a-zA-Z0-9") (or " " eol))
          (seq symbol-start (or "RET" "TAB" "SPC") symbol-end)
          (seq bol (or "q" "gr" "g") " " (any "a-z"))
          (seq " " (or "q" "gr") " " (any "a-z"))
          "? help")))

;; `format-mode-line' returns "" in batch, so walk the spec: strings, (:eval FORM), lists, variables.
(defun neomoon-key-hints-test--text (spec)
  (cond ((stringp spec) spec)
        ((eq (car-safe spec) :eval) (neomoon-key-hints-test--text (eval (cadr spec) t)))
        ;; (:propertize ELT PROPS...): only ELT is text; a keyword is its own value, never a variable
        ((eq (car-safe spec) :propertize) (neomoon-key-hints-test--text (cadr spec)))
        ((keywordp spec) "")
        ((consp spec) (mapconcat #'neomoon-key-hints-test--text (if (listp (cdr spec)) spec (list (car spec))) ""))
        ((and spec (symbolp spec) (boundp spec)) (neomoon-key-hints-test--text (symbol-value spec)))
        (t "")))

(defun neomoon-key-hints-test--lines ()
  "The header line and the mode-line hint items of the current buffer, as text."
  (concat (neomoon-key-hints-test--text header-line-format) "\n"
          (neomoon-key-hints-test--text mode-line-misc-info)))

(defun neomoon-key-hints-test--check (mode)
  (with-temp-buffer
    (funcall mode)
    (let ((text (neomoon-key-hints-test--lines)))
      (should-not (string-match-p neomoon-key-hints-test--key text)))))

(ert-deftest neomoon-key-hint-off-by-default ()
  (should (null neomoon-key-hints))
  (should (equal (neomoon-key-hint "q quit") "")))

(ert-deftest neomoon-key-hint-on-shows-text ()
  (let ((neomoon-key-hints t))
    (should (equal (neomoon-key-hint "q quit") "q quit"))))

(ert-deftest neomoon-key-hints-claude-header-default ()
  (with-temp-buffer
    (set-window-buffer (selected-window) (current-buffer))
    (setq mode-line-format nil
          header-line-format (claude-header "T" "RET open | gr refresh | q quit"))
    (should-not (string-match-p neomoon-key-hints-test--key (neomoon-key-hints-test--lines)))
    (let ((neomoon-key-hints t))
      (should (string-match-p "RET open" (neomoon-key-hints-test--lines))))))

(dolist (mode '(claude-transcript-mode claude-compose-mode claude-board-mode
                claude-follow-mode neomoon-stage-mode))
  (when (fboundp mode)
    (eval `(ert-deftest ,(intern (format "neomoon-key-hints-%s-default" mode)) ()
             (neomoon-key-hints-test--check ',mode))
          t)))

(ert-deftest neomoon-key-hints-board-header-default ()
  (when (fboundp 'claude-board--header)
    (with-temp-buffer
      (set-window-buffer (selected-window) (current-buffer))
      (setq mode-line-format nil header-line-format (claude-board--header))
      (should-not (string-match-p neomoon-key-hints-test--key (neomoon-key-hints-test--lines)))
      (let ((neomoon-key-hints t))
        (should (string-match-p "gr redraw" (neomoon-key-hints-test--lines)))))))

(ert-deftest neomoon-key-hints-refresh-open-buffer ()
  "An open view holding a stale literal header gets the live one on refresh."
  (with-temp-buffer
    (claude-board-mode)
    (setq header-line-format '(" Agent board · RET open · x stop · ? help"))
    (neomoon-key-hints-refresh)
    (should-not (string-match-p neomoon-key-hints-test--key (neomoon-key-hints-test--lines)))))

(ert-deftest neomoon-key-hints-set-option-refreshes ()
  (let ((updated nil))
    (cl-letf (((symbol-function 'force-mode-line-update) (lambda (&rest _) (setq updated t))))
      (customize-set-variable 'neomoon-key-hints nil))
    (should updated)))
