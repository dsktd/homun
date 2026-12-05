;;; nm-code-buttons.el --- Copy under every code block, Eval under elisp -*- lexical-binding: t -*-

;; A fenced code block gets a row of buttons under it (P11): Copy on every
;; block (`kill-new' of the code as written), and Eval on an elisp block of
;; a session's own reply.  Eval is pressed twice: it evaluates the block in
;; this Emacs, shows the outcome in the echo area and tells the session
;; `[eval HASH => RESULT]' or `[eval HASH error: MSG]' as a `say' op (P2:
;; code an agent writes runs live, when the user says so).  User text, tool
;; output and scenes get no Eval: only a reply is drawn with the role it
;; belongs to.
;;
;; The app wraps `nm-md-fence-function', outside every other wrapper: a
;; fence that something else draws as code (the formatter, the host
;; terminal's Run on host) keeps that drawing and gets the buttons after
;; it; a fence drawn as something that is not code (a message component, a
;; widget block) is left alone.  A reload sets the function anew, so the
;; wrapper goes on again at `nm-reload-hook'.

;;; Code:

(require 'subr-x)
(require 'nm-md)
(require 'nm-theme)
(require 'nm-widget)
(require 'nm-inline)
(require 'nm-apps)

(defconst nm-code-buttons-eval-languages '("elisp" "emacs-lisp")
  "The fence languages whose block gets Eval.")

(defun nm-code-buttons--flat (text width)
  "TEXT on one line, cut to WIDTH characters."
  (truncate-string-to-width (replace-regexp-in-string "[\n\r]+" " " text) width nil nil "..."))

(defun nm-code-buttons-run (code)
  "Evaluate CODE, lexically; (OK . TEXT), its printed value or the error."
  (condition-case err
      (let ((print-circle t))
        (cons t (prin1-to-string (eval (car (read-from-string (format "(progn %s\n)" code))) t))))
    (error (cons nil (error-message-string err)))))

(defun nm-code-buttons-eval (role code)
  "Evaluate the block CODE here, show the outcome and tell ROLE's session."
  (let* ((hash (substring (secure-hash 'sha1 code) 0 8))
         (result (nm-code-buttons-run code)) (ok (car result)))
    (message (if ok "=> %s" "error: %s") (nm-code-buttons--flat (cdr result) 200))
    (nm-widget-answer role (format (if ok "[eval %s => %s]" "[eval %s error: %s]") hash
                                   (nm-code-buttons--flat (cdr result) 120)))))

(defun nm-code-buttons--row (lang code)
  "The buttons of the LANG block CODE."
  (let ((role (car nm-widget-context)))
    (concat (nm-widget-button "Copy" 'secondary
                              (lambda ()
                                (kill-new code)
                                (message "Copied %d lines" (length (split-string code "\n"))))
                              :help "Copy this block")
            (and role (member (downcase lang) nm-code-buttons-eval-languages)
                 (concat " " (nm-widget-button "Eval" 'secondary
                                               (lambda () (nm-code-buttons-eval role code))
                                               :confirm t
                                               :help "Evaluate this block in this Emacs (press twice)"))))))

(defun nm-code-buttons--fence (draw lang body)
  "The fence LANG with BODY as DRAW gives it, with the buttons after code."
  (let ((drawn (and draw (funcall draw lang body))))
    (cond ((string-empty-p (string-trim body)) drawn)
          ((null drawn) (concat (propertize body 'face 'nm-code) "\n" (nm-code-buttons--row lang body)))
          ((not (eq (get-text-property 0 'face drawn) 'nm-code)) drawn)
          ;; code that already ends in a button: the row goes on
          ((get-text-property (1- (length drawn)) 'nm-widget drawn)
           (concat drawn " " (nm-code-buttons--row lang body)))
          (t (concat drawn "\n" (nm-code-buttons--row lang body))))))

(defun nm-code-buttons--hook (&rest _)
  "Put the buttons around the fence function, outermost, once."
  (remove-function nm-md-fence-function #'nm-code-buttons--fence)
  (add-function :around nm-md-fence-function #'nm-code-buttons--fence '((depth . -90))))

(nm-code-buttons--hook)

(nm-app nm-code-buttons :points ((nm-reload-hook . nm-code-buttons--hook)))

(provide 'nm-code-buttons)
;;; nm-code-buttons.el ends here
