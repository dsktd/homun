;;; neomoon-at-point.el --- Ask the manager about, or act on, the thing at point -*- lexical-binding: t -*-

;; Two commands on the thing at point:
;;
;; - `neomoon-ask-at-point' reads a question in the minibuffer and sends it to the manager as
;;   the user's own message, through the compose box's Send (`claude-compose-send'), so it
;;   takes the same route (stream, bus or outbox) as anything typed there.  The message is
;;   the question and a fenced block with the context: file, line and column, mode, project,
;;   the thing and a few lines around it.
;; - `neomoon-dwim-at-point' is `embark-act' with one more section: `,' opens "AI", actions
;;   Claude Haiku suggests for embark's target (`neomoon-haiku').  A suggestion is either a
;;   command of that target's own embark keymap, run as the embark action it is, or one of
;;   the fixed kinds of `neomoon-at-point-kinds'; anything else is dropped, and nothing a
;;   suggestion says is ever run as a command (`shell' only shows its text).  The request
;;   starts before embark's prompt, so the section usually fills while it shows; answers are
;;   cached by (type . text) for the session.  Where no call can be made (no haiku service)
;;   it is plain `embark-act'.

;;; Code:

(require 'homun-obsolete)
(require 'cl-lib)
(require 'subr-x)
(require 'thingatpt)
(require 'project)
(require 'neomoon-haiku)

(declare-function claude-compose--buffer "claude-compose")
(declare-function claude-compose--input "claude-compose")
(declare-function claude-compose--set-input "claude-compose")
(declare-function claude-compose-send "claude-compose")
(declare-function embark-act "embark")
(declare-function embark--targets "embark")
(declare-function embark--raw-action-keymap "embark")

(defvar neomoon-at-point-context-lines 3
  "Lines shown above and below point in the context.")

(defvar neomoon-at-point-max-text 2000 "Characters of the thing sent at most.")

(defvar neomoon-at-point-ai-key "," "Key of the AI section in embark's action menu.")

;;; Context

(defun neomoon-at-point--thing ()
  "The thing at point as (TYPE . TEXT): embark's first target when embark is there,
else the active region, a URL, an existing file, a symbol or a sexp; or nil."
  (or (when-let* (((require 'embark nil t))
                  (target (car (ignore-errors (embark--targets))))
                  (text (plist-get target :target)))
        (cons (plist-get target :type) (format "%s" text)))
      (cond ((use-region-p)
             (cons 'region (buffer-substring-no-properties (region-beginning) (region-end))))
            ((thing-at-point 'url t) (cons 'url (thing-at-point 'url t)))
            ((when-let* ((f (thing-at-point 'filename t)))
               (and (> (length f) 1) (file-exists-p f) (cons 'file f))))
            ((thing-at-point 'symbol t) (cons 'symbol (thing-at-point 'symbol t)))
            ((thing-at-point 'sexp t) (cons 'sexp (thing-at-point 'sexp t))))))

(defun neomoon-at-point--around ()
  "The lines around point, `neomoon-at-point-context-lines' each side."
  (save-excursion
    (let ((beg (progn (forward-line (- neomoon-at-point-context-lines)) (point)))
          (end (progn (forward-line (1+ (* 2 neomoon-at-point-context-lines))) (point))))
      (string-trim-right (buffer-substring-no-properties beg end)))))

(defun neomoon-at-point-context ()
  "The context of point as a plist: :buffer :file :line :column :mode :project
:type :text :defun :around."
  (let ((thing (neomoon-at-point--thing)))
    (list :buffer (buffer-name)
          :file buffer-file-name
          :line (line-number-at-pos)
          :column (current-column)
          :mode major-mode
          :project (when-let* ((p (project-current))) (project-root p))
          :type (car thing)
          :text (and (cdr thing) (truncate-string-to-width (cdr thing) neomoon-at-point-max-text))
          :defun (ignore-errors (add-log-current-defun))
          :around (neomoon-at-point--around))))

(defun neomoon-at-point--context-text (ctx)
  "CTX as the lines of the context block."
  (string-join
   (delq nil
         (list (format "buffer: %s" (plist-get ctx :buffer))
               (when-let* ((f (plist-get ctx :file)))
                 (format "file: %s:%d:%d" f (plist-get ctx :line) (plist-get ctx :column)))
               (format "mode: %s" (plist-get ctx :mode))
               (when-let* ((p (plist-get ctx :project))) (format "project: %s" p))
               (when-let* ((d (plist-get ctx :defun))) (format "defun: %s" d))
               (when (plist-get ctx :type)
                 (format "%s: %s" (plist-get ctx :type) (plist-get ctx :text)))
               (format "around:\n%s" (plist-get ctx :around))))
   "\n"))

(defun neomoon-at-point-message (question ctx)
  "QUESTION followed by CTX in a fenced block."
  (format "%s\n\n```text\n%s\n```" question (neomoon-at-point--context-text ctx)))

;;; Asking the manager

(defun neomoon-at-point--send (text)
  "Send TEXT to the manager as the user's message, through the compose box's Send.
The draft in the box is kept."
  (require 'claude-compose)
  (with-current-buffer (claude-compose--buffer)
    (let ((draft (claude-compose--input)))
      (claude-compose--set-input text)
      (unwind-protect (claude-compose-send)
        (claude-compose--set-input draft)))))

;;;###autoload
(defun neomoon-ask-at-point (&optional ctx)
  "Ask the manager a question about the thing at point.
CTX is its context, by default gathered here."
  (interactive)
  (let* ((ctx (or ctx (neomoon-at-point-context)))
         (q (read-string (format "Ask about %s: "
                                 (if (plist-get ctx :text)
                                     (truncate-string-to-width
                                      (car (split-string (plist-get ctx :text) "\n")) 40 nil nil "…")
                                   (plist-get ctx :buffer))))))
    (when (string-blank-p q) (user-error "No question"))
    (neomoon-at-point--send (neomoon-at-point-message q ctx))))

;;; Actions

(defconst neomoon-at-point-kinds
  '(embark describe-symbol find-definition open-url find-file explain ask-manager copy
    search-project shell)
  "The kinds of action a suggestion may name.
`embark' takes a command of the target's keymap.")

(defun neomoon-at-point-parse (string &optional commands)
  "The actions in STRING, the model's JSON answer, as plists.
Each is (:label :kind :arg).  Accepts a bare list or {\"actions\": [...]},
with prose or fences around.  An entry is dropped when its kind is not in
`neomoon-at-point-kinds', it lacks a label, or it is of kind `embark' and its
arg is not one of COMMANDS (symbols); such an arg becomes the command symbol."
  (let* ((json (neomoon-haiku-json string))
         (items (if (and (consp json) (consp (car json)) (symbolp (caar json)))
                    (alist-get 'actions json)
                  json)))
    (cl-loop for item in (and (listp items) items)
             for kind = (and (consp item) (stringp (alist-get 'kind item))
                             (intern-soft (alist-get 'kind item)))
             for label = (and (consp item) (alist-get 'label item))
             for arg = (let ((a (and (consp item) (alist-get 'arg item)))) (if (stringp a) a ""))
             for command = (and (eq kind 'embark) (car (memq (intern-soft arg) commands)))
             when (and (memq kind neomoon-at-point-kinds) (stringp label) (not (string-empty-p label))
                       (or (not (eq kind 'embark)) command))
             collect (list :label label :kind kind :arg (or command arg)))))

(defun neomoon-at-point--popup (name text)
  "Show TEXT in a side buffer NAME, without taking focus."
  (with-current-buffer (get-buffer-create name)
    (let ((inhibit-read-only t)) (erase-buffer) (insert text))
    (special-mode)
    (display-buffer (current-buffer) '(display-buffer-in-side-window (side . right)))))

(defun neomoon-at-point-run (action ctx)
  "Run ACTION (a plist of a kind other than `embark') on CTX."
  (let* ((text (plist-get ctx :text))
         (arg (plist-get action :arg))
         (arg (if (string-empty-p arg) text arg)))
    (pcase (plist-get action :kind)
      ('describe-symbol
       (let ((s (intern-soft arg)))
         (if s (describe-symbol s) (user-error "No such symbol: %s" arg))))
      ('find-definition (xref-find-definitions arg))
      ('open-url (browse-url arg))
      ('find-file (find-file arg))
      ('explain (neomoon-at-point--popup "*homun: explain*" (plist-get action :arg)))
      ('ask-manager (neomoon-ask-at-point ctx))
      ('copy (kill-new arg) (message "Copied"))
      ('search-project
       (let ((default-directory (or (plist-get ctx :project) default-directory)))
         (project-find-regexp (regexp-quote arg))))
      ('shell (neomoon-at-point--popup "*homun: command*"
                                     (concat "Suggested command (not run):\n\n" arg "\n"))))))

;;; Suggestions

(defvar neomoon-at-point--cache (make-hash-table :test #'equal)
  "Suggested actions by (TYPE . TEXT), for the session.")

(defun neomoon-at-point--commands (keymap)
  "The commands bound in KEYMAP and its prefix maps, at most 60."
  (let (commands)
    (cl-labels ((walk (map)
                  (map-keymap (lambda (_ b)
                                (cond ((keymapp b) (walk b))
                                      ((and (symbolp b) (commandp b)) (push b commands))))
                              map)))
      (when (keymapp keymap) (walk keymap)))
    (seq-take (delete-dups (nreverse commands)) 60)))

(defun neomoon-at-point--prompt (ctx commands)
  "The user turn asking for CTX's actions, listing its embark COMMANDS."
  (concat (neomoon-at-point--context-text ctx)
          (when commands
            (concat "\nembark commands for this target: "
                    (mapconcat #'symbol-name commands " ")))))

(defconst neomoon-at-point--system
  (concat "You suggest editor actions for the thing at point in Emacs. "
          "Answer with JSON only: {\"actions\":[{\"label\":..,\"kind\":..,\"arg\":..}]}, "
          "3 to 6 actions, labels under 30 characters. kind is one of: "
          "embark (arg: one of the listed embark commands, the best first), "
          "describe-symbol (arg: Emacs symbol), find-definition (arg: identifier), "
          "open-url (arg: URL), find-file (arg: path), explain (arg: a short "
          "explanation, at most 4 sentences), copy (arg: text), search-project "
          "(arg: literal string), shell (arg: a shell command to show, never run), "
          "ask-manager (arg: empty). Prefer one explain."))

(defun neomoon-at-point-suggest (ctx commands callback)
  "Ask for CTX's actions (embark COMMANDS allowed); call CALLBACK with them or nil.
Return the request's process, or nil when no call can be made here."
  (neomoon-haiku-request neomoon-at-point--system (neomoon-at-point--prompt ctx commands) 400
                       (lambda (text _error)
                         (funcall callback (and text (neomoon-at-point-parse text commands))))
                       "actions"))

;;; The AI section of embark

(defvar neomoon-at-point--ai-map nil
  "The AI section of the embark prompt in progress, or nil outside one.")

(defun neomoon-at-point--fill (map actions ctx)
  "Bind ACTIONS in MAP (the AI section) on keys 1 to 9; CTX for the safe kinds."
  (setcdr map (list "AI"))
  (if (null actions)
      (keymap-set map "1" (defalias (intern "ai: no suggestions") #'ignore))
    (cl-loop for a in actions for i from 1 to 9
             do (keymap-set
                 map (number-to-string i)
                 (if (eq (plist-get a :kind) 'embark)
                     (plist-get a :arg)
                   (let ((action a))
                     (defalias (intern (format "ai: %s" (plist-get a :label)))
                       (lambda () (interactive) (neomoon-at-point-run action ctx))
                       (format "%s (%s)" (plist-get a :label) (plist-get a :kind)))))))))

(defun neomoon-at-point--add-section (keymap)
  "KEYMAP, embark's action map, with the AI section on `neomoon-at-point-ai-key'."
  (if (not neomoon-at-point--ai-map) keymap
    (let ((section (make-sparse-keymap)))
      (keymap-set section neomoon-at-point-ai-key neomoon-at-point--ai-map)
      (make-composed-keymap (list section keymap)))))

;;;###autoload
(defun neomoon-dwim-at-point ()
  "`embark-act' with an AI section of suggested actions.
The section opens on `neomoon-at-point-ai-key'."
  (interactive)
  (unless (require 'embark nil t) (user-error "Embark is not installed"))
  (if (not (neomoon-haiku-available-p))
      (call-interactively #'embark-act)
    (let* ((ctx (neomoon-at-point-context))
           (key (cons (plist-get ctx :type) (plist-get ctx :text)))
           (commands (neomoon-at-point--commands
                      (ignore-errors (embark--raw-action-keymap (plist-get ctx :type)))))
           (map (make-sparse-keymap "AI"))
           (cached (gethash key neomoon-at-point--cache)))
      (if cached (neomoon-at-point--fill map cached ctx)
        (keymap-set map "1" (defalias (intern "ai: asking…")
                              (lambda () (interactive) (message "Still asking"))))
        (neomoon-at-point-suggest
                    ctx commands
                    (lambda (actions)
                      (when actions (puthash key actions neomoon-at-point--cache))
                      (neomoon-at-point--fill map actions ctx)
                      (message "AI actions on %s (%.2f s)" neomoon-at-point-ai-key
                               neomoon-haiku-last-latency))))
      (advice-add 'embark--action-keymap :filter-return #'neomoon-at-point--add-section)
      (unwind-protect
          (let ((neomoon-at-point--ai-map map)) (call-interactively #'embark-act))
        (advice-remove 'embark--action-keymap #'neomoon-at-point--add-section)))))

(provide 'neomoon-at-point)
;;; neomoon-at-point.el ends here
