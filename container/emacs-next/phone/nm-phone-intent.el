;;; nm-phone-intent.el --- Open what a phone notification names -*- lexical-binding: t -*-

;; An app of the remote client on Android.  The APK's push receiver posts a
;; notification while Emacs is closed; a tap opens the app with the intent
;; extra net.dsktd.neomoon.TARGET, which Neomoon's open activity hands to
;; Emacs as the link neomoon://open?QUERY, the same way as a pairing link:
;; a command-line argument when Emacs starts, a file `server-visit-files'
;; visits when it runs.  QUERY names a region (region=main) or a board row
;; (role=manager&id=ID, id optional).  A tap that starts Emacs is acted on
;; at `nm-start-hook', once the frame has its regions; no timer (P9).

;;; Code:

(require 'url-util)
(require 'nm-region)
(require 'nm-board)
(require 'nm-apps)

(defconst nm-phone-intent-regexp "\\`\\(?:.*/\\)?neomoon:/+open\\?\\([^ \t\n]*\\)"
  "Matches a notification's link; group 1 is its query.
The server makes a visited argument absolute, so a leading directory is allowed.")

(defun nm-phone-intent-parse (uri)
  "The target URI names, an alist of region, role and id, or nil."
  (when (and (stringp uri) (string-match nm-phone-intent-regexp uri))
    (let ((q (url-parse-query-string (match-string 1 uri))) out)
      (dolist (k '(id role region) out)
        (let ((v (cadr (assoc (symbol-name k) q))))
          (when (and v (not (string-empty-p v))) (push (cons k v) out)))))))

(defun nm-phone-intent-open (target)
  "Open TARGET, an alist from `nm-phone-intent-parse'.
A row is focused and the main region brought forward; a region is
brought forward.  Nil when TARGET names nothing to open."
  (let ((role (alist-get 'role target)) (region (alist-get 'region target)))
    (cond (role (when (member role nm-board-roles)
                  (nm-board-focus role (alist-get 'id target))
                  (nm-region-show 'main)
                  t))
          (region (let ((known (seq-find (lambda (r) (and (symbolp r) (equal (symbol-name r) region)))
                                         (flatten-tree (nm-region--leaves)))))
                    (and known (nm-region-show known)))))))

(defun nm-phone-intent--visit (fn files &rest args)
  "Open the notification links among FILES; give FN and ARGS the rest."
  (let ((rest (seq-remove (lambda (f)
                            (let ((target (nm-phone-intent-parse (car f))))
                              (when target (nm-phone-intent-open target) t)))
                          files)))
    (when rest (apply fn rest args))))

(defun nm-phone-intent-start ()
  "Open the link Emacs was started with, then take the links of later taps."
  (let ((target (seq-some #'nm-phone-intent-parse command-line-args)))
    (when target (nm-phone-intent-open target)))
  (advice-add 'server-visit-files :around #'nm-phone-intent--visit))

(nm-app phone-intent :points ((nm-start-hook . nm-phone-intent-start)))

(provide 'nm-phone-intent)
;;; nm-phone-intent.el ends here
