;;; nm-blocks.el --- Message components: status, result, choice, steps, compare, progress -*- lexical-binding: t -*-

;; Fenced blocks an agent writes in a reply, each form one sexp read as DATA
;; (`read-eval' off; never evaluated), drawn as faced text that is complete on
;; any Emacs (P8):
;;
;;   ```status    (done "Build" "12 s") (run "Tests") (queued "Deploy") (failed "Lint" "3 errors") (cal "Approve")
;;   ```result    (result "Landed" (commit "ab12cd3") (tests "41 pass"))
;;   ```choice    (choice "Which one?" (a "Option A") (b "Option B") :pick a :why "cheaper")
;;   ```steps     (steps ("nu -c 'ls'" "lists the files") ("neom up"))
;;   ```compare   (compare ("Plan" "Cost") ("A" "low") ("B" "high") :hl 2)
;;   ```progress  M1 views 4/29 doing        (plain lines: LABEL DONE/TOTAL [state])
;;
;; A choice's options are widgets that answer the agent (`nm-widget-click',
;; P11), and a step's Copy button puts the command in the kill ring.  A block
;; that does not read signals `nm-blocks-bad'; the caller (nm-inline) shows
;; the source and the reason, never a blank (P4).  `live' and `scene' blocks
;; are not drawn here: they stay code until the stage and fx modules exist.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'nm-theme)
(require 'nm-widget)

(define-error 'nm-blocks-bad "A message component does not read")

(defconst nm-blocks-languages '("status" "result" "choice" "steps" "compare" "progress")
  "The fence languages this module draws.")

(defconst nm-blocks--marks
  '((done "✓" nm-status-ok) (run "▸" nm-status-run) (queued "·" nm-time)
    (failed "✗" nm-error) (cal "▲" nm-bold))
  "Status state, its mark and its face.")

(defvar read-eval)

(defun nm-blocks-forms (body)
  "The sexps of BODY, read as data."
  (condition-case err
      (let ((read-eval nil) (pos 0) forms)
        (while (progn (setq pos (string-match "[^ \t\n]" body pos)) pos)
          (let ((r (read-from-string body pos)))
            (push (car r) forms) (setq pos (cdr r))))
        (nreverse forms))
    (error (signal 'nm-blocks-bad (list (error-message-string err))))))

(defun nm-blocks--str (x) "X as text." (if (stringp x) x (format "%s" x)))

(defun nm-blocks--status (forms)
  (mapconcat
   (lambda (f)
     (pcase-let* ((`(,state ,label . ,rest) (if (consp f) f (signal 'nm-blocks-bad (list f))))
                  (`(,mark ,face) (cdr (or (assq state nm-blocks--marks) (signal 'nm-blocks-bad (list state))))))
       (concat (propertize (concat mark " ") 'face face) (nm-blocks--str label)
               (and rest (propertize (concat "  " (nm-blocks--str (car rest))) 'face 'nm-time)))))
   forms "\n"))

(defun nm-blocks--result (forms)
  (pcase forms
    (`((result ,title . ,items))
     (concat (propertize (nm-blocks--str title) 'face 'nm-bold)
             (mapconcat (lambda (i) (format "\n  %s  %s" (propertize (nm-blocks--str (car i)) 'face 'nm-time)
                                            (nm-blocks--str (cadr i))))
                        items "")))
    (_ (signal 'nm-blocks-bad forms))))

(defun nm-blocks--choice (forms)
  (pcase forms
    (`((choice ,question . ,rest))
     (let* ((opts (seq-filter #'consp rest)) (ids (mapcar (lambda (o) (nm-blocks--str (car o))) opts))
            (plist (seq-remove #'consp rest))
            (pick (plist-get plist :pick))
            (why (plist-get plist :why)))
       (unless opts (signal 'nm-blocks-bad (list "no options")))
       (concat (propertize (nm-blocks--str question) 'face 'nm-bold) "\n"
               (mapconcat (lambda (o)
                            (concat (nm-widget-click (nm-blocks--str (cadr o)) (nm-blocks--str (car o)) ids)
                                    (and (equal pick (car o)) (propertize " ★" 'face 'nm-status-ok))))
                          opts " ")
               (and why (propertize (format "\n  recommended: %s" (nm-blocks--str why)) 'face 'nm-time)))))
    (_ (signal 'nm-blocks-bad forms))))

(defun nm-blocks--steps (forms)
  (pcase forms
    (`((steps . ,items))
     (string-join
      (cl-loop for (cmd note) in items for n from 1
               collect (let ((cmd (nm-blocks--str cmd)))
                         (concat (format "%d. " n) (propertize cmd 'face 'nm-code) " "
                                 (nm-widget-button "Copy" 'secondary (lambda () (kill-new cmd) (message "Copied")))
                                 (and note (propertize (concat "  " (nm-blocks--str note)) 'face 'nm-time)))))
      "\n"))
    (_ (signal 'nm-blocks-bad forms))))

(defun nm-blocks--compare (forms)
  (pcase forms
    (`((compare . ,rest))
     (let* ((rows (mapcar (lambda (r) (mapcar #'nm-blocks--str r)) (seq-filter #'consp rest)))
            (hl (plist-get (seq-remove #'consp rest) :hl))
            (widths (apply #'cl-mapcar (lambda (&rest c) (apply #'max (mapcar #'string-width c))) rows)))
       (unless rows (signal 'nm-blocks-bad (list "no rows")))
       (string-join
        (cl-loop for r in rows for i from 1
                 collect (propertize (string-join (cl-mapcar (lambda (c w) (concat c (make-string (- w (string-width c)) ?\s)))
                                                             r widths)
                                                  " │ ")
                                     'face (if (or (= i 1) (eql i hl)) 'nm-bold 'nm-table)))
        "\n")))
    (_ (signal 'nm-blocks-bad forms))))

(defun nm-blocks--progress (body)
  "BODY, lines of LABEL DONE/TOTAL [state], as bars on one scale."
  (let ((rows (mapcar (lambda (l)
                        (unless (string-match "\\`\\(.+?\\) +\\([0-9]+\\)/\\([0-9]+\\)\\(?: +\\(.*\\)\\)?\\'" l)
                          (signal 'nm-blocks-bad (list l)))
                        (list (match-string 1 l) (string-to-number (match-string 2 l))
                              (string-to-number (match-string 3 l)) (match-string 4 l)))
                      (split-string body "\n" t "[ \t]+"))))
    (mapconcat (lambda (r)
                 (let* ((total (max 1 (nth 2 r))) (n (round (* 10.0 (min total (nth 1 r))) total)))
                   (format "%s %s %d/%d %s" (propertize (concat (make-string n ?▰) (make-string (- 10 n) ?▱)) 'face 'nm-status-ok)
                           (car r) (nth 1 r) (nth 2 r) (propertize (or (nth 3 r) "") 'face 'nm-time))))
               rows "\n")))

(defun nm-blocks-render (lang body)
  "The drawn component of the fence LANG with BODY, or nil when LANG is not one.
Signals `nm-blocks-bad' when the block does not read."
  (when (member lang nm-blocks-languages)
    (if (equal lang "progress") (nm-blocks--progress body)
      (let ((forms (nm-blocks-forms body)))
        (when (null forms) (signal 'nm-blocks-bad (list "empty")))
        (funcall (intern (concat "nm-blocks--" lang)) forms)))))

(provide 'nm-blocks)
;;; nm-blocks.el ends here
