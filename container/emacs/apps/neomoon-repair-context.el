;;; neomoon-repair-context.el --- The context of a repair: error, prompt, answer, patch -*- lexical-binding: t -*-
;; SPDX-License-Identifier: Unlicense
;;; Commentary:
;; Every repair item of the Work page's Errors group (an errwatch error, a livefix
;; workaround, a hotfix triage record) carries its id as the text property
;; `neomoon-repair-id'.  mouse-3 on it opens a read-only buffer with all
;; that is known of it: the error (kind, message, count, first and last seen),
;; its frames, the state and its history, the hotfix's triage record, the
;; function source the live fixer sent, the exact prompt (the system playbook
;; and each user part), each raw answer and test, the patch file and the undo
;; command.  `neomoon-repair-context' (c on the Work page) does the same from
;; the keyboard, and asks for an id away from a row.  Sources: errwatch's
;; state.json and the livefix service's state.json, context/ID.json and
;; patches/ID.el; nothing is sent anywhere.
;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'neomoon-paths)
(require 'neomoon-data)
(require 'neomoon-store)

(defvar neomoon-repair-context-errors-file (neomoon-service-file "errwatch/state.json")
  "The error watch's state: every error, with its state and history.")
(defvar neomoon-repair-context-livefix-dir (neomoon-service-file "livefix/")
  "The live fixer's directory: state.json, context/, patches/.")

(defun neomoon-repair-context--json (file)
  "FILE parsed as JSON into plists and lists, or nil."
  (let ((store (neomoon-store-open 'json file #'neomoon-repair-context--parse)))
    (neomoon-store-poll store)
    (neomoon-store-value store)))

(defun neomoon-repair-context--parse ()
  "The JSON of the current buffer as plists and lists."
  (neomoon-data-json (buffer-string) 'plist 'list))

(defun neomoon-repair-context--entries ()
  "The error watch's entries with an id."
  (cl-loop for (_ e) on (plist-get (neomoon-repair-context--json neomoon-repair-context-errors-file) :seen)
           by #'cddr when (plist-get e :id) collect e))

(defun neomoon-repair-context-data (id)
  "Everything known of the repair ID as a plist:
:entry (errwatch), :context (the fixer's record), :patch (its ledger row),
:patch-text (the patch file)."
  (let* ((dir neomoon-repair-context-livefix-dir)
         (ledger (neomoon-repair-context--json (expand-file-name "state.json" dir)))
         (patch (seq-find (lambda (p) (equal (plist-get p :id) id)) (plist-get ledger :patches))))
    (list :id id
          :entry (seq-find (lambda (e) (or (equal (plist-get e :id) id) (member id (plist-get e :aliases))))
                           (neomoon-repair-context--entries))
          :context (neomoon-repair-context--json (expand-file-name (format "context/%s.json" id) dir))
          :patch patch
          :patch-text (neomoon-data-slurp
                       (or (plist-get patch :patch) (expand-file-name (format "patches/%s.el" id) dir))))))

(defun neomoon-repair-context--time (ts)
  (if (numberp ts) (format-time-string "%F %T" ts) "?"))

(defun neomoon-repair-context--section (title &optional body)
  "Insert the heading TITLE, then BODY (a string) when it has text."
  (insert (propertize (concat "* " title) 'face 'outline-1) "\n")
  (when (and body (not (string-empty-p (string-trim body))))
    (insert (string-trim-right body) "\n"))
  (insert "\n"))

(defun neomoon-repair-context--patch-state (patch)
  (cond ((null patch) nil)
        ((plist-get patch :undone) "rolled back or gone (not live)")
        ((plist-get patch :settled) "live, settled")
        (t "live, watched for 5 minutes")))

(defun neomoon-repair-context-insert (data)
  "Insert the context of DATA (see `neomoon-repair-context-data')."
  (let* ((id (plist-get data :id))
         (e (plist-get data :entry))
         (ctx (plist-get data :context))
         (patch (plist-get data :patch))
         (triage (plist-get e :triage))
         (outcome (plist-get ctx :outcome))
         (undo (or (and patch (not (plist-get patch :undone)) (format "neom-emacs patch undo id %s" id))
                   (let ((u (plist-get triage :undo))) (and u (not (string-empty-p u)) u)))))
    (insert (propertize (format "Repair %s" id) 'face 'bold) "\n\n")
    (neomoon-repair-context--section
     "Error"
     (if (not e) "Not in the error watch (archived or unknown)."
       (format "kind:    %s%s\nmessage: %s\ncount:   %s\nfirst:   %s\nlast:    %s\nfile:    %s"
               (plist-get e :source) (if (plist-get e :warning) " (warning)" "")
               (plist-get e :line) (plist-get e :count)
               (neomoon-repair-context--time (plist-get e :first))
               (neomoon-repair-context--time (plist-get e :last))
               (or (plist-get e :file) "?"))))
    (neomoon-repair-context--section "Frames" (string-join (plist-get e :lines) "\n"))
    (neomoon-repair-context--section
     "State"
     (concat (format "state: %s\n" (or (plist-get e :state) (plist-get outcome :state) "?"))
             (if-let* ((p (neomoon-repair-context--patch-state patch))) (format "live patch: %s\n" p) "")
             (if outcome (format "fixer: %s\n" (plist-get outcome :reason)) "")
             (mapconcat (lambda (h) (format "  %s  %s: %s" (neomoon-repair-context--time (nth 1 h))
                                            (nth 0 h) (or (nth 2 h) "")))
                        (plist-get e :history) "\n")))
    (when triage
      (neomoon-repair-context--section
       "Hotfix triage"
       (mapconcat (lambda (k) (format "%s: %s" (substring (symbol-name k) 1)
                                      (let ((v (plist-get triage k))) (if (listp v) (string-join v " ") v))))
                  '(:agent :symptom :observation :cause :patch :undo :files) "\n")))
    (if (not ctx)
        (unless triage (neomoon-repair-context--section "Live fixer" "No model call recorded for this error."))
      (neomoon-repair-context--section (format "Function source sent (%s)" (plist-get ctx :file))
                                       (plist-get ctx :excerpt))
      (neomoon-repair-context--section "System prompt" (plist-get ctx :system))
      (cl-loop for a in (plist-get ctx :attempts) for n from 1 do
               (neomoon-repair-context--section (format "Attempt %d: %s, prompt" n (plist-get a :model))
                                                (plist-get a :prompt))
               (neomoon-repair-context--section
                (format "Attempt %d: answer" n)
                (or (plist-get a :answer) (format "call failed: %s" (plist-get a :error))))
               (neomoon-repair-context--section
                (format "Attempt %d: test" n)
                (let ((test (plist-get a :test)))
                  (cond (test (format "%s\n%s" (if (plist-get test :ok) "passed" "failed")
                                      (or (plist-get test :out) "")))
                        ((plist-get a :refused) (format "refused before testing: %s" (plist-get a :refused)))
                        (t "not tested"))))))
    (neomoon-repair-context--section
     (format "Patch file%s" (if-let* ((f (or (plist-get patch :patch) (plist-get outcome :patch))))
                                 (format " (%s)" (abbreviate-file-name f)) ""))
     (or (plist-get data :patch-text) "none"))
    (neomoon-repair-context--section "Undo" (or undo "Nothing live to undo."))))

(defvar-local neomoon-repair-context--id nil "The id this buffer shows.")

(define-derived-mode neomoon-repair-context-mode special-mode "Repair"
  "The context of one repair, read-only; `outline-minor-mode' folds its sections.
\\{neomoon-repair-context-mode-map}"
  (setq-local outline-regexp "\\* ")
  (outline-minor-mode 1)
  (setq-local revert-buffer-function
              (lambda (&rest _) (neomoon-repair-context neomoon-repair-context--id))))

(defun neomoon-repair-context--read-id ()
  (let ((ids (mapcar (lambda (e) (format "%s %s" (plist-get e :id) (plist-get e :line)))
                     (neomoon-repair-context--entries))))
    (car (split-string (completing-read "Repair: " ids nil nil) " "))))

;;;###autoload
(defun neomoon-repair-context (id)
  "Show the context of the repair ID: the one at point, else asked for."
  (interactive (list (or (get-text-property (point) 'neomoon-repair-id)
                         (neomoon-repair-context--read-id))))
  (let ((buf (get-buffer-create (format "*neomoon: repair %s*" id))))
    (with-current-buffer buf
      (let ((inhibit-read-only t) (pt (point)))
        (erase-buffer)
        (neomoon-repair-context-mode)
        (setq neomoon-repair-context--id id)
        (neomoon-repair-context-insert (neomoon-repair-context-data id))
        (goto-char (min pt (point-max)))))
    (pop-to-buffer buf)))

;;;; The menu

;;;###autoload
(defun neomoon-repair-context-menu (event)
  "Show the context of the repair item EVENT (mouse-3) hit."
  (interactive "e")
  (let* ((posn (event-start event))
         (window (posn-window posn))
         (id (and (windowp window) (posn-point posn)
                  (get-text-property (posn-point posn) 'neomoon-repair-id (window-buffer window)))))
    (when id (neomoon-repair-context id))))

(defvar-keymap neomoon-repair-context-item-map
  :doc "Keymap on a repair item: mouse-3 and c show its context."
  "<mouse-3>" #'neomoon-repair-context-menu
  "<down-mouse-3>" #'ignore
  "c" #'neomoon-repair-context)

(defun neomoon-repair-context-item (text id)
  "TEXT as a repair item of ID: its menu on mouse-3."
  (let ((s (copy-sequence text)))
    (add-text-properties 0 (length s) (list 'neomoon-repair-id id 'keymap neomoon-repair-context-item-map) s)
    s))

(provide 'neomoon-repair-context)
;;; neomoon-repair-context.el ends here
