;;; claude-transcript-eval.el --- Copy and Eval buttons under code blocks -*- lexical-binding: t -*-

;; The point `md-fence-close' (LANGUAGE CODE CLOSING) gives a closed fenced block a row of
;; buttons: Copy on every block, Eval (hold to confirm) on an elisp block of the agent's own
;; message.  Eval runs the block here, shows the outcome under the button and sends the agent
;; `[eval HASH => RESULT]' or `[eval HASH error: MSG]'.  A one-line nu or sh block of the
;; agent's own message also gets Run on host: it proposes the line to the host terminal
;; (`term propose'), where the user reads it and presses RET; the button runs nothing.

;;; Code:

(require 'claude-transcript)
(require 'claude-transcript-widgets)

(defconst claude-transcript-eval-host-languages '("nu" "nushell" "sh" "bash")
  "The fence languages whose one-line block gets a Run on host button.")

(defun claude-transcript-eval--items (code eval &optional host)
  "Items of the Copy button of the block CODE, and Eval when EVAL is non-nil.
With HOST non-nil also Run on host, which proposes CODE to the host terminal."
  (let* ((hash (substring (secure-hash 'sha1 code) 0 8))
         (group (concat "eval" hash)))
    (append
     (list "  " (list :type 'copy :id (concat "copy-" hash) :label "Copy"
                      :text code :group group))
     (and eval
          (list "  " (list :type 'copy :id (concat "eval-" hash)
                           :label "Eval" :confirm 'hold
                           :notify #'claude-transcript-eval-pressed
                           :hash hash :code code :group group)))
     (and host
          (list "  " (list :type 'copy :id (concat "host-" hash)
                           :label "Run on host"
                           :notify #'claude-transcript-eval-host-pressed
                           :hash hash :code code :group group)))
     (list "\n"))))

(defun claude-transcript-eval--host-p (language code)
  "Non-nil when the LANGUAGE block CODE can be proposed to the host terminal.
A proposal is one line (the host turns a newline into a space, which would
change what a longer block means) of at most 400 characters."
  (and (member (downcase language) claude-transcript-eval-host-languages)
       (not (string-empty-p (string-trim code)))
       (not (string-match-p "[\n\r]" (string-trim code)))
       (<= (length (string-trim code)) 400)))

(defun claude-transcript-eval--fence-close (language code closing)
  "The closing fence CLOSING of a LANGUAGE block of CODE as button source.
Nil outside a message of the transcript or before the fence is there."
  (and claude-transcript--widget-message
       (not (string-empty-p closing))
       (claude-transcript--source
        closing (concat "eval" (secure-hash 'sha1 code))
        (claude-transcript-eval--items
         (string-remove-suffix "\n" code)
         (and claude-transcript--own-message
              (member (downcase language) '("elisp" "emacs-lisp")))
         (and claude-transcript--own-message
              (claude-transcript-eval--host-p language code))))))

(defun claude-transcript-eval--run (code)
  "Evaluate CODE, lexically, and return (OK . TEXT): its value or the error."
  (condition-case err
      (let ((print-circle t))
        (cons t (prin1-to-string
                 (eval (car (read-from-string (format "(progn %s\n)" code)))
                       t))))
    (error (cons nil (error-message-string err)))))

(defun claude-transcript-eval--flat (text width)
  "TEXT on one line, cut to WIDTH characters."
  (truncate-string-to-width (replace-regexp-in-string "[\n\r]+" " " text)
                            width nil nil "..."))

(defun claude-transcript-eval--show (widget text)
  "Show TEXT under the row of the Eval button WIDGET."
  (let* ((to (widget-get widget :to))
         (pos (save-excursion
                (goto-char (if (markerp to) (marker-position to) (point)))
                (line-end-position))))
    (dolist (o (overlays-at pos))
      (when (overlay-get o 'claude-transcript-eval) (delete-overlay o)))
    (let ((o (make-overlay pos pos nil t)))
      (overlay-put o 'claude-transcript-eval t)
      (overlay-put o 'after-string
                   (propertize (concat "\n  " text) 'face 'shadow)))))

(defun claude-transcript-eval-pressed (widget &rest _)
  "Evaluate the block of the Eval button WIDGET here and tell the agent.
The outcome shows under the button and goes as `[eval HASH => RESULT]' (or
`[eval HASH error: MSG]') through the widget sender."
  (let* ((spec (widget-get widget :claude-spec))
         (hash (plist-get spec :hash))
         (result (claude-transcript-eval--run (plist-get spec :code)))
         (ok (car result)))
    (claude-transcript-eval--show
     widget (format (if ok "=> %s" "error: %s")
                    (claude-transcript-eval--flat (cdr result) 200)))
    (claude-transcript--widget-send
     (format (if ok "[eval %s => %s]" "[eval %s error: %s]") hash
             (claude-transcript-eval--flat (cdr result) 120))
     #'ignore nil)))

;;; Run on host: propose the block to the host terminal; the user presses RET there

(defvar claude-transcript-phone)
(declare-function neomoon-term-propose "neomoon-term")
(declare-function claude-remote-act "claude-remote")
(declare-function claude-remote-home-api-body "claude-remote-home")

(defconst claude-transcript-eval-host-why "Run on host button"
  "The reason shown above a proposal that came from the button.")

(defun claude-transcript-eval-host-pressed (widget &rest _)
  "Propose the block of the Run on host button WIDGET to the host terminal.
Nothing runs: the text appears at the terminal's prompt and the user presses
RET there.  The desktop writes the request itself; a phone asks the daemon
through the gateway (API entry `term propose').  The outcome, or why it was
refused, shows under the button."
  (let* ((code (string-trim (plist-get (widget-get widget :claude-spec) :code)))
         (buffer (current-buffer))
         ;; the answer of a phone comes later: the row may be redrawn or gone by then
         (show (lambda (text)
                 (let ((line (claude-transcript-eval--flat text 200)))
                   (or (and (buffer-live-p buffer)
                            (ignore-errors
                              (with-current-buffer buffer
                                (claude-transcript-eval--show widget line) t)))
                       (message "Run on host: %s" line))))))
    (if (bound-and-true-p claude-transcript-phone)
        (progn
          (funcall show "proposing to the host terminal...")
          (claude-remote-act
           ;; `asked': an action that waited in the outbox is refused, not proposed late
           "api" nil (list "term" "propose" "text" code "why" claude-transcript-eval-host-why
                           "asked" (number-to-string (floor (float-time))))
           (lambda (res)
             (funcall show
                      (if (not (plist-get res :ok))
                          (format "not proposed: %s" (or (plist-get res :error) "no answer"))
                        (condition-case err (claude-remote-home-api-body (plist-get res :reply))
                          (error (format "not proposed: %s" (error-message-string err)))))))))
      (funcall show (condition-case err
                        (neomoon-term-propose code claude-transcript-eval-host-why)
                      (error (format "not proposed: %s" (error-message-string err))))))))

(provide 'claude-transcript-eval)
;;; claude-transcript-eval.el ends here
