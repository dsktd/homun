;;; claude-approve.el --- Approve the manager's permission prompts from the transcript -*- coding: utf-8; lexical-binding: t -*-

;; A PermissionRequest hook (`homund approve', or the session broker for a headless role) writes
;; a request file into `claude-approve-dir'/requests/ and waits for the answer; the record names
;; the tool, its input, the cwd, the worktree root, the agent and the risk class homund gave it.
;; Every pending request is one card of the one `approve' system scene on the Stage: a box (for
;; Deny selected), a risk dot, the agent, the command, Deny; the expander shows
;; where, why, the diff or code and a cheap preview (made off the redraw path).  The scene is a
;; function of the pending requests (`claude-approve-render'), so a card exists exactly while
;; its request is pending: answered here, in the terminal or by the phone, or past its window,
;; it goes at the next look.  A press writes `deny' (or an AskUserQuestion's answers) to
;; answers/ID (temp file, then rename) and appends one line to journal.jsonl.
;;
;; Deny only: every process in a container can write answers/, so the hook ignores an allow
;; there and a card has no Allow; it says to allow in the terminal (design/ask, step 0).
;;
;; Input safety: the scene is displayed, never selected, and no key decides anything: every
;; decision is a button.  A new card shows dim text in place of its buttons for
;; `claude-approve-guard' seconds and ignores presses meanwhile (per request id, not per
;; redraw).
;;
;; The phone draws the very same scene: the root carries the requests as data and a remote
;; Neomoon rebuilds it with its own clock, so the guard runs on the device too; its presses go
;; to the gateway through `claude-approve-answer-function'.
;;
;; Nothing here runs while nothing waits: a change in requests/ or in the event log (file
;; notifications) asks for a look, and looks repeat every `claude-approve-interval' only while
;; a request or a terminal dialog is pending (a request also goes stale by time alone).
;;
;; No neomoon-api entry answers a card, and `ui_click' refuses these cards, on purpose.

(require 'neomoon-paths)
(require 'neomoon-sched)
(require 'cl-lib)
(require 'filenotify)
(require 'json)
(require 'claude-identity)
(require 'claude-transcript)
(require 'subr-x)
(require 'neomoon-stage-store)
(require 'widgetry-selection)
(require 'neomoon-data)
(require 'neomoon-store)
(defvar neomoon-stage-actions)
(defvar claude-events--items)
(defvar claude-events-dir)

(defvar claude-approve-dir (neomoon-service-file "approve/")
  "Directory of the hook's requests/ and Emacs's answers/.")

(defvar claude-approve-interval 1
  "Seconds between looks at the requests while something is pending, and from a new
event to the look it asks for.")

(defvar claude-approve-delay 0.1 "Seconds from a change in requests/ to the look at it.")

(defvar claude-approve-timeout 60
  "Seconds a request is good for when it does not say (the hook's default window).")

(defvar claude-approve-changed-hook nil
  "Functions called after the scene was made to show the pending requests.")
(defvar claude-approve--timer nil "When the next look at the requests is due (a time), or nil.")
(defvar claude-approve--watch nil
  "The watch on requests/; nil when it could not be set, and looks then never stop.")
(defvar claude-approve--answers-watch nil "The watch on answers/.")
(defvar claude-approve--events-watch nil "The watch on the event log's directory.")

(defun claude-approve--requests ()
  "The pending requests, oldest first, as alists (id tool summary since)."
  (let ((dir (expand-file-name "requests/" claude-approve-dir)) requests)
    (when (file-directory-p dir)
      (dolist (file (directory-files dir t "\\`[0-9]+-[0-9]+\\.json\\'"))
        (when-let* ((json (ignore-errors
                            (with-temp-buffer
                              (insert-file-contents file)
                              (json-parse-buffer :object-type 'alist)))))
          ;; A hook killed before it could remove its file leaves it for good
          (when (claude-approve--stale-p json) (ignore-errors (delete-file file)))
          (unless (or (claude-approve--stale-p json)
                      (file-exists-p (expand-file-name (alist-get 'id json)
                                                       (expand-file-name "answers/" claude-approve-dir))))
            (push json requests)))))
    (nreverse requests)))

(defun claude-approve--stale-p (request &optional now)
  "Non-nil when REQUEST is older than its window: the hook has given up."
  (let ((since (alist-get 'since request))
        (timeout (alist-get 'timeout request)))
    (and (numberp since)
         (> (- (or now (float-time)) since)
            (if (numberp timeout) timeout claude-approve-timeout)))))

(defun claude-approve--terminal-wait ()
  "Non-nil when a dialog waits for an answer in the terminal: the event log's
newest permission or elicitation notice has no tool result or stop after it."
  (when (boundp 'claude-events--items)
    (let ((waiting nil) (settled nil))
      ;; Newest first: stop at the first event that decides it
      (cl-loop for item in claude-events--items
               for event = (plist-get item :event)
               until (or waiting settled)
               do (cond ((member event '("PostToolUse" "PostToolUseFailure" "Stop" "StopFailure"
                                         "UserPromptSubmit" "SessionStart" "SessionEnd"))
                         (setq settled t))
                        ((and (equal event "Notification")
                              (member (plist-get item :kind)
                                      '("permission_prompt" "elicitation_dialog")))
                         (setq waiting t))))
      waiting)))

(defvar claude-approve-answer-function nil
  "When non-nil, a function of ID and VERDICT that answers instead of the spool (a
remote Neomoon).")

(defvar claude-approve--pending)
(defvar claude-approve--failed)
(defvar neomoon-approve--refused)

(defun claude-approve--journal (id answer &optional via)
  "Append the one journal line of ANSWER to request ID, given VIA (default
neomoon-desktop)."
  (let ((file (expand-file-name "journal.jsonl" claude-approve-dir))
        (summary (alist-get 'summary (cl-find id claude-approve--pending
                                              :key (lambda (r) (alist-get 'id r)) :test #'equal))))
    (make-directory claude-approve-dir t)
    (write-region (concat (json-serialize `(:time ,(format-time-string "%FT%TZ" nil t) :id ,id
                                            :answer ,answer :via ,(or via "neomoon-desktop")
                                            :summary ,(truncate-string-to-width (or summary "") 120)))
                          "\n")
                  nil file t 'silent)))

(defun claude-approve-deny-with (reason)
  "The deny verdict that tells the session REASON."
  (json-serialize (list :behavior "deny" :message reason)))

(defun claude-approve-answer (id verdict &optional auto)
  "Answer request ID with VERDICT, \"deny\" or a JSON decision (an
AskUserQuestion's answers, `claude-approve-deny-with' a reason).  There is no
allow: it is the terminal's (design/ask, step 0).
AUTO: the answer is auto-deny's, not the user's, and is journaled so."
  (when (equal verdict "allow")
    (let* ((request (cl-find id claude-approve--pending :key (lambda (r) (alist-get 'id r)) :test #'equal))
           (why (format "Cannot allow here: %s" (neomoon-approve-allow-text request))))
      ;; On the card too: the echo area alone went unseen
      (puthash id why neomoon-approve--refused)
      (claude-approve--redraw)
      (user-error "%s" why)))
  (unless (and (or (equal verdict "deny")
                   (and (stringp verdict) (string-match-p "\\`{\"behavior\":\"\\(allow\\|deny\\)\"" verdict)))
               (string-match-p "\\`[0-9]+-[0-9]+\\'" id))
    (error "Bad answer"))
  (if claude-approve-answer-function
      (funcall claude-approve-answer-function id verdict)
    (let* ((dir (expand-file-name "answers/" claude-approve-dir))
           (file (expand-file-name id dir)))
      ;; An Emacs that may not write answers/ (it is read-only outside the editor's container)
      ;; must say so where the user looks, not in *Messages*, and keep the card
      (condition-case err
          (neomoon-data-write-atomic file verdict t)
        (file-error
         (puthash id (error-message-string err) claude-approve--failed)
         (claude-approve--redraw)
         (user-error "Answer not delivered: %s is not writable here" dir)))
      (cond (auto (claude-approve--journal id "deny" "auto"))
            (t (claude-approve--journal id (if (equal verdict "deny") verdict "answers"))))))
  (claude-approve--answered id))

(defun claude-approve--cleanup (_requests)
  "Delete answers whose request file is gone (the hook took it, or never wrote it)."
  (let ((dir (expand-file-name "answers/" claude-approve-dir)))
    (when (file-directory-p dir)
      (dolist (file (directory-files dir t "\\`[0-9]+-[0-9]+\\'"))
        (unless (file-exists-p (expand-file-name (concat (file-name-nondirectory file) ".json")
                                                 (expand-file-name "requests/" claude-approve-dir)))
          (ignore-errors (delete-file file)))))))

(defvar claude-approve--picks (make-hash-table :test 'equal)
  "Request id -> alist (question . label) chosen so far on an AskUserQuestion card.")

(defun claude-approve--send-answers (id questions)
  "Answer the AskUserQuestion request ID with the picks made for QUESTIONS."
  (let ((picks (gethash id claude-approve--picks)))
    (if (< (length picks) (length questions))
        (user-error "Answer every question first")
      (claude-approve-answer
       id (json-serialize
           `(:behavior "allow"
             :updatedInput (:answers ,(let ((h (make-hash-table :test 'equal)))
                                        (pcase-dolist (`(,q . ,label) picks) (puthash q label h))
                                        h))))
      )
      (remhash id claude-approve--picks))))

(defun claude-approve--pick (id question label multiple questions)
  "Record LABEL as the answer to QUESTION on card ID; send at once when that
finishes it."
  (let* ((picks (gethash id claude-approve--picks))
         (old (cdr (assoc question picks)))
         (new (if (and multiple old) (concat old ", " label) label)))
    (puthash id (cons (cons question new) (assoc-delete-all question picks)) claude-approve--picks)
    (if (and (not multiple) (= (length questions) 1))
        (claude-approve--send-answers id questions)
      (message "%s: %s" question new))))

(defun claude-approve--diff (request)
  "The unified-style diff REQUEST asks for (an edit or a write), or nil."
  (let ((input (alist-get 'input request)))
    (pcase (alist-get 'tool request)
      ((or "Edit" "MultiEdit")
       (when (or (alist-get 'old_string input) (alist-get 'new_string input))
         (concat (format "%s\n" (or (alist-get 'file_path input) ""))
                 (claude-approve--prefixed "-" (alist-get 'old_string input))
                 (claude-approve--prefixed "+" (alist-get 'new_string input)))))
      ("Write"
       (concat (format "%s\n" (or (alist-get 'file_path input) ""))
               (claude-approve--prefixed "+" (alist-get 'content input)))))))

(defun claude-approve--prefixed (mark text)
  (mapconcat (lambda (l) (concat mark l "\n")) (split-string (or text "") "\n") ""))

;;; Code shown on the card: formatted and fontified for reading; the request is untouched.

(defvar claude-approve-pp-limit 20000 "Longest Elisp text pretty-printed; longer is shown as written.")

(defun claude-approve--break-shell (command)
  "COMMAND with a line break after each top-level && || | ; (outside quotes).
Display only."
  (let ((out nil) (quote-char nil) (i 0) (n (length command)))
    (while (< i n)
      (let* ((c (aref command i))
             (len (if (and (memq c '(?& ?|)) (< (1+ i) n) (eq (aref command (1+ i)) c)) 2 1)))
        (cond
         ((eq c ?\\) (push (substring command i (min n (+ i 2))) out) (setq i (+ i 2)))
         (quote-char (when (eq c quote-char) (setq quote-char nil)) (push (string c) out) (cl-incf i))
         ((memq c '(?' ?\")) (setq quote-char c) (push (string c) out) (cl-incf i))
         ((and (memq c '(?& ?| ?\;)) (< (+ i len) n) (eq (aref command (+ i len)) ?\s))
          (push (concat (substring command i (+ i len)) "\n  ") out)
          (setq i (+ i len 1)))
         (t (push (string c) out) (cl-incf i)))))
    (apply #'concat (nreverse out))))

(defun claude-approve--pp (text)
  "TEXT of Elisp pretty-printed form by form; TEXT itself when too long or
unreadable."
  (or (and (<= (length text) claude-approve-pp-limit)
           (condition-case nil
               (let ((pos 0) forms)
                 (while (string-match-p "[^ \t\n]" (substring text pos))
                   (let ((r (read-from-string text pos)))
                     (push (string-trim-right (pp-to-string (car r))) forms)
                     (setq pos (cdr r))))
                 (and forms (string-join (nreverse forms) "\n")))
             (error nil)))
      text))

(defun claude-approve--code (request)
  "The code REQUEST asks to run as (TEXT . MODE), formatted for reading, or nil."
  (let* ((input (alist-get 'input request))
         (shell (alist-get 'command input))
         (elisp (or (alist-get 'code input) (alist-get 'expression input) (alist-get 'form input))))
    (cond ((stringp shell) (cons (claude-approve--break-shell shell) 'sh-mode))
          ((stringp elisp) (cons (claude-approve--pp elisp) 'emacs-lisp-mode)))))

(defun claude-approve--faced (string)
  "STRING with its `font-lock-face' copied to `face', for the Stage text."
  (let ((s (copy-sequence string)) (pos 0))
    (while (< pos (length s))
      (let ((next (next-single-property-change pos 'font-lock-face s (length s)))
            (face (get-text-property pos 'font-lock-face s)))
        (when face (put-text-property pos next 'face face s))
        (setq pos next)))
    s))

(defun claude-approve--code-text (request)
  "The fontified display text of REQUEST's code, all of it, or nil."
  (when-let* ((code (claude-approve--code request)))
    (let ((claude-transcript-fontify-limit most-positive-fixnum))
      (claude-approve--faced (claude-transcript--fontify (car code) (cdr code))))))

;;; Risk: the class the hook wrote (homund's `risk' module); a request without one is unclassified

(defun claude-approve--risk (request)
  "The risk class of REQUEST as a symbol; `unknown' when the hook named none."
  (pcase (alist-get 'risk request)
    ("read-only" 'read-only) ("writes" 'writes) ("network" 'network)
    ("outside" 'outside) ("destructive" 'destructive) (_ 'unknown)))

(defun claude-approve--explain (class)
  "The canned plain-language line of CLASS (templates, no model)."
  (pcase class
    ('destructive "destructive: deletes or overwrites for good; nothing goes to a trash.")
    ('outside "outside worktree: touches a path outside the agent's worktree, where git does not track it.")
    ('network "network: sends or fetches data over the network.")
    ('writes "writes: changes files inside the worktree; git can show and undo it.")
    ('read-only "read-only: only reads.")
    (_ "unclassified: the hook named no risk class.")))

(defun claude-approve--dot-face (class)
  (pcase class ((or 'destructive 'outside 'unknown) "err") ('network "warn") ('writes "ok") (_ "dim")))

;;; Previews: cheap and read-only, made off the redraw path, kept per request

(defvar claude-approve-preview-timeout 3 "Seconds a preview command may run.")
(defvar claude-approve--previews (make-hash-table :test 'equal)
  "Request id -> its preview text, or `pending' while it is made.")

(defun claude-approve--preview-done (id text)
  (when (gethash id claude-approve--previews)
    (puthash id (if (string-empty-p (string-trim text)) "(nothing)" (string-trim-right text))
             claude-approve--previews)
    (claude-approve--redraw)))

(defun claude-approve--preview-start (request)
  "Start making REQUEST's preview: the files an rm's globs match, the commits a
push sends."
  (let* ((id (alist-get 'id request))
         (cmd (alist-get 'command (alist-get 'input request)))
         (dir (file-name-as-directory (or (alist-get 'cwd request) "/"))))
    (cond
     ((and (stringp cmd) (string-match "\\`rm \\(?:-[a-zA-Z]+ \\)*\\([^;&|$`]*\\)\\'" cmd))
      (puthash id 'pending claude-approve--previews)
      (let ((globs (split-string (match-string 1 cmd))))
        (run-at-time 0 nil
                     (lambda ()
                       (let* ((default-directory dir)
                              (files (seq-take (mapcan #'file-expand-wildcards globs) 1000)))
                         (claude-approve--preview-done
                          id (format "would delete %d: %s" (length files)
                                     (string-join (seq-take files 8) " "))))))))
     ((and (stringp cmd) (string-prefix-p "git push" cmd) (file-directory-p dir))
      (puthash id 'pending claude-approve--previews)
      (let* ((buf (generate-new-buffer " *approve-preview*"))
             (proc (let ((default-directory dir))
                     (make-process :name "approve-preview" :buffer buf :noquery t
                                   :command '("git" "log" "--oneline" "-20" "@{u}..")
                                   :sentinel (lambda (p _)
                                               (unless (process-live-p p)
                                                 (claude-approve--preview-done
                                                  id (with-current-buffer buf (buffer-string)))
                                                 (kill-buffer buf)))))))
        (run-at-time claude-approve-preview-timeout nil
                     (lambda () (when (process-live-p proc) (delete-process proc)))))))))

(defun claude-approve--preview (request)
  "The preview text of REQUEST so far, or nil."
  (let ((p (gethash (alist-get 'id request) claude-approve--previews)))
    (if (eq p 'pending) "…" p)))

;;; State: the pending requests drawn, and per request id its card's view

(defvar claude-approve-guard 1.0 "Seconds a new card ignores presses.")

(defconst claude-approve-scene-id "approve" "The one scene of the approval queue.")

(defvar claude-approve--pending nil
  "The pending requests the scene draws, oldest first: the one source of the cards.")
(defvar claude-approve--ticker nil "The auto-allowed requests line, or nil.")
(defvar claude-approve--waiting nil "Non-nil while a dialog waits in the terminal.")
(defvar claude-approve--shown (make-hash-table :test 'equal) "Request id -> time its card appeared.")
(defvar claude-approve--open nil "Request ids whose card is expanded.")
(defvar claude-approve--failed (make-hash-table :test 'equal)
  "Request id -> why its answer could not be written; the card says so.")
;; Declared early: `claude-approve-answer' (above) uses it
(defvar neomoon-approve--refused (make-hash-table :test 'equal)
  "Request id -> why an allow was refused; shown on the card.")
(defvar claude-approve--selection
  (widgetry-selection-create nil (lambda (_) (claude-approve--redraw)))
  "Which queued requests are ticked for the bulk Deny.")
(defvar claude-approve--doomed nil
  "Nil, or (TIME . IDS): the requests pending when auto-deny was switched on.
They are denied at TIME unless answered or the switch is taken back first.")

;; What a card says about allowing, true for the request's role (the manager when it names none)
(defun neomoon-approve-allow-text (request)
  "What REQUEST's card says about allowing it, true for its role's mode.
An `ask' id: the host popup.  A headless role cannot be allowed at all (the
broker turns an allow into a deny); a terminal one is allowed there."
  (let* ((role (or (alist-get 'role request) "manager"))
         (mode (or (neomoon-store-file (neomoon-service-file (format "%s/session-mode" role))
                                       (lambda () (string-trim (buffer-string))))
                   "terminal")))
    (cond ((alist-get 'ask request) "allow in the host popup (neom sign)")
          ((equal mode "headless")
           (format "allowing needs the terminal: neom role mode %s terminal" role))
          (t "allow in the terminal"))))

(defun claude-approve--ask-p (request) (equal (alist-get 'tool request) "AskUserQuestion"))

(defun claude-approve-armed-p (id &optional now)
  "Non-nil once the card of request ID has been up for `claude-approve-guard'."
  (when-let* ((since (gethash id claude-approve--shown)))
    (>= (- (or now (float-time)) since) claude-approve-guard)))

(defun claude-approve--find (id)
  (cl-find id claude-approve--pending :key (lambda (r) (alist-get 'id r)) :test #'equal))

;;; The scene

(defconst claude-approve-agent-width 12)
(defconst claude-approve-command-width 56)

(defun claude-approve--id (id suffix)
  "The node id of REQUEST ID's button SUFFIX."
  (format "approve-%s-%s" id suffix))

(declare-function claude-agent--subagent "claude-agent")
(defvar claude-approve--descriptions (make-hash-table :test #'equal)
  "Agent id to the description it was spawned with, once found.")

(defun claude-approve--description (id)
  "The spawn description of subagent ID from its meta file, or nil."
  (when (and (stringp id) (not (string-empty-p id)))
    (or (gethash id claude-approve--descriptions)
        (when-let* ((found (and (fboundp 'claude-agent--subagent)
                                (ignore-errors (claude-agent--subagent id))))
                    (text (plist-get found :description))
                    ((and (stringp text) (not (string-empty-p text)))))
          (puthash id text claude-approve--descriptions)))))

(defun claude-approve--agent (request)
  "Who asks: the subagent's description, else its name or type, else main."
  (let ((agent (alist-get 'agent request)) (name (alist-get 'agent_name request)))
    (cond ((and (listp agent) (claude-approve--description (alist-get 'id agent))))
          ((and (stringp name) (not (string-empty-p name))) name)
          ((and (listp agent) (alist-get 'type agent) (not (string-empty-p (alist-get 'type agent))))
           (alist-get 'type agent))
          ((stringp agent) agent)
          (t "main"))))

(defvar claude-approve-narrow-chars 70
  "A frame narrower than this many columns gets the narrow card: the tool and
command wrapped to the width, each button on a line of its own.")

(defun claude-approve--narrow-p ()
  "Non-nil when the frame is under `claude-approve-narrow-chars' columns."
  (< (frame-width) claude-approve-narrow-chars))

(defun claude-approve--wrap (string width)
  "STRING cut into lines of at most WIDTH columns, joined by newlines."
  (let (lines)
    (while (> (string-width string) width)
      (let ((head (truncate-string-to-width string width)))
        (push head lines)
        (setq string (substring string (length head)))))
    (string-join (nreverse (cons string lines)) "\n")))

(defun claude-approve--oneline (request)
  "REQUEST as one line: the command fontified, else the tool and its subject.
In a narrow frame the line is whole, for the card to wrap."
  (let* ((input (alist-get 'input request)) (cmd (alist-get 'command input))
         (file (alist-get 'file_path input)) (root (alist-get 'root request)))
    (truncate-string-to-width
     (cond ((stringp cmd)
            (claude-approve--faced (claude-transcript--fontify (string-replace "\n" " " cmd) 'sh-mode)))
           ((stringp file) (format "%s %s" (alist-get 'tool request)
                                   (if (stringp root) (file-relative-name file root) file)))
           (t (format "%s %s" (alist-get 'tool request)
                      (string-replace "\n" " " (or (alist-get 'summary request) "")))))
     (if (claude-approve--narrow-p) most-positive-fixnum claude-approve-command-width) nil nil "…")))

(defun claude-approve--line (request)
  "The summary text of REQUEST's card: risk dot, agent, the one line."
  (let ((class (claude-approve--risk request)))
    (concat (propertize "●" 'face (pcase (claude-approve--dot-face class)
                                    ("err" 'error) ("warn" 'warning) ("ok" 'success) (_ 'shadow)))
            " " (propertize (truncate-string-to-width (claude-approve--agent request)
                                                      claude-approve-agent-width nil ?\s "…")
                            'face 'shadow)
            " " (claude-approve--oneline request))))

(defun claude-approve--details (request)
  "The nodes under REQUEST's expanded card: where, why, the hold notice, preview."
  (let* ((id (alist-get 'id request)) (class (claude-approve--risk request))
         (diff (claude-approve--diff request)) (code (and (not diff) (claude-approve--code-text request)))
         (preview (claude-approve--preview request))
         (dim (lambda (key text) `((type . "text") (id . ,(format "%s-%s" key id)) (face . "dim")
                                   (text . ,(concat "    " text))))))
    `(,(funcall dim "where" (string-join (delq nil (list (and (alist-get 'cwd request)
                                                              (abbreviate-file-name (alist-get 'cwd request)))
                                                         (alist-get 'description (alist-get 'input request))
                                                         (alist-get 'summary request)))
                                         " · "))
      ,(funcall dim "explain" (claude-approve--explain class))
      ,@(when diff `(((type . "diffview") (id . ,(format "diff-%s" id)) (diff . ,diff))))
      ,@(when code `(((type . "text") (id . ,(format "code-%s" id)) (text . ,code))))
      ,@(when preview (list (funcall dim "preview" (string-replace "\n" "\n    " preview)))))))

(defun claude-approve--ask-nodes (id request)
  "The question text and option buttons of the AskUserQuestion REQUEST."
  (cl-loop for q in (append (alist-get 'questions (alist-get 'input request)) nil) for i from 0
           append `(((type . "text") (id . ,(format "q%d-%s" i id)) (face . "accent")
                     (text . ,(format "    %s%s" (alist-get 'question q)
                                      (if (eq t (alist-get 'multiSelect q)) " (several)" ""))))
                    ((type . "row") (id . ,(format "o%d-%s" i id))
                     (children . ,(cl-loop for o in (append (alist-get 'options q) nil) for j from 0
                                           collect (neomoon-stage-button
                                                    (claude-approve--id id (format "q%d-%d" i j))
                                                    (alist-get 'label o)
                                                    :tag (format " %s " (alist-get 'label o)))))))))

(defun claude-approve--card-narrow (request now)
  "REQUEST's card in a narrow frame: the head, the wrapped line, a button a line."
  (let* ((id (alist-get 'id request)) (ask (claude-approve--ask-p request))
         (armed (claude-approve-armed-p id now))
         (multi (cl-some (lambda (q) (eq t (alist-get 'multiSelect q)))
                         (alist-get 'questions (alist-get 'input request))))
         (text (lambda (key face s) `((type . "text") (id . ,(format "%s-%s" key id)) (face . ,face) (text . ,s)))))
    `(((type . "row") (id . ,(format "head-%s" id))
       (children
        ,@(if ask `(((type . "text") (id . ,(format "nobox-%s" id)) (text . "  ")))
            `(((type . "widget") (kind . "check") (id . ,(format "approve-%s-tick" id))
               (value . ,(if (widgetry-selection-selected-p claude-approve--selection id) t :false)))))
        ,(neomoon-stage-button (claude-approve--id id "open") (if (member id claude-approve--open) "▾" "▸"))))
      ,(funcall text "line" nil (claude-approve--wrap (claude-approve--line request) (- (frame-width) 2)))
      ,@(when (member id (cdr claude-approve--doomed))
          (list (funcall text "doom" "warn" (format "auto-deny in %ds"
                                                    (max 0 (ceiling (- (car claude-approve--doomed) now)))))))
      ,@(cond ((not armed) (list (funcall text "wait" "dim" (if ask "Decline" "Deny"))))
              (ask (append (when multi (list (neomoon-stage-button (claude-approve--id id "send") "Send" :role 'primary)))
                           (list (neomoon-stage-button (claude-approve--id id "deny") "Decline" :role 'danger))))
              (t (list (funcall text "term" "dim" (neomoon-approve-allow-text request))
                       (neomoon-stage-button (claude-approve--id id "deny") "Deny" :role 'danger))))
      ,@(when-let* ((why (gethash id claude-approve--failed)))
          (list (funcall text "failed" "err" (format "Not delivered: %s. Use the terminal." why))))
      ,@(when-let* ((why (gethash id neomoon-approve--refused)))
          (list (funcall text "refused" "err" why)))
      ,@(when (and ask armed) (claude-approve--ask-nodes id request))
      ,@(when (member id claude-approve--open) (claude-approve--details request))
      ((type . "text") (id . ,(format "gap-%s" id)) (text . "")))))

(defun claude-approve--card (request now)
  "The nodes of REQUEST's card: one line, the question or details, a blank after."
  (if (claude-approve--narrow-p)
      (claude-approve--card-narrow request now)
    (claude-approve--card-wide request now)))

(defun claude-approve--card-wide (request now)
  "REQUEST's card on one line, for a wide frame."
  (let* ((id (alist-get 'id request)) (ask (claude-approve--ask-p request))
         (armed (claude-approve-armed-p id now))
         (multi (cl-some (lambda (q) (eq t (alist-get 'multiSelect q)))
                         (alist-get 'questions (alist-get 'input request)))))
    `(((type . "row") (id . ,(format "head-%s" id))
       (children
        ,@(if ask `(((type . "text") (id . ,(format "nobox-%s" id)) (text . "  ")))
            `(((type . "widget") (kind . "check") (id . ,(format "approve-%s-tick" id))
               (value . ,(if (widgetry-selection-selected-p claude-approve--selection id) t :false)))))
        ,(neomoon-stage-button (claude-approve--id id "open") (if (member id claude-approve--open) "▾" "▸"))
        ((type . "text") (id . ,(format "line-%s" id)) (text . ,(claude-approve--line request)))
        ,@(when (member id (cdr claude-approve--doomed))
            `(((type . "text") (id . ,(format "doom-%s" id)) (face . "warn")
               (text . ,(format " auto-deny in %ds "
                                (max 0 (ceiling (- (car claude-approve--doomed) now))))))))
        ,@(cond ((not armed)
                 `(((type . "text") (id . ,(format "wait-%s" id)) (face . "dim")
                    (text . ,(if ask " Decline " " Deny ")))))
                (ask (append (when multi (list (neomoon-stage-button (claude-approve--id id "send") "Send"
                                                                     :role 'primary)))
                             (list (neomoon-stage-button (claude-approve--id id "deny") "Decline"
                                                         :role 'danger))))
                (t `(((type . "text") (id . ,(format "term-%s" id)) (face . "dim")
                      (text . ,(format " %s " (neomoon-approve-allow-text request))))
                     ,(neomoon-stage-button (claude-approve--id id "deny") "Deny" :role 'danger))))))
      ,@(when-let* ((why (gethash id claude-approve--failed)))
          `(((type . "text") (id . ,(format "failed-%s" id)) (face . "err")
             (text . ,(format "    Not delivered: %s. This Emacs cannot answer; use the terminal." why)))))
      ,@(when-let* ((why (gethash id neomoon-approve--refused)))
          `(((type . "text") (id . ,(format "refused-%s" id)) (face . "err") (text . ,(concat "    " why)))))
      ,@(when (and ask armed) (claude-approve--ask-nodes id request))
      ,@(when (member id claude-approve--open) (claude-approve--details request))
      ((type . "text") (id . ,(format "gap-%s" id)) (text . "")))))

(defun claude-approve-scene (requests &optional now waiting ticker)
  "The scene root of the queue of REQUESTS: a header, one card each, the ticker.
WAITING says a dialog waits in the terminal; TICKER is the auto-allowed line.
The root carries REQUESTS, WAITING and TICKER as data, so the phone builds the
same scene with its own clock."
  (let* ((sel claude-approve--selection)
         (queue (cl-remove-if #'claude-approve--ask-p requests)))
    (widgetry-selection-set-ids sel (mapcar (lambda (r) (alist-get 'id r)) queue))
    `((type . "col") (requests . ,(vconcat requests)) (waiting . ,(if waiting t :false))
      (ticker . ,(or ticker ""))
      (children
       ((type . "text") (id . "title") (face . "title")
        (text . ,(format "Permissions: %d waiting" (length requests))))
       ,@(when waiting
           '(((type . "text") (id . "waiting") (face . "warn") (text . "Waiting for an answer in the terminal"))))
       ,@(when queue
           `(((type . "row") (id . "header")
              (children
               ((type . "widget") (kind . "check") (id . "approve-all")
                (value . ,(pcase (widgetry-selection-state sel) ('all t) ('some "some") (_ :false))))
               ((type . "text") (id . "count") (face . "dim") (text . ,(widgetry-selection-summary sel)))
               ,@(unless (eq (widgetry-selection-state sel) 'none)
                   (list (neomoon-stage-button "approve-sel-deny" "Deny selected" :role 'danger)))))))
       ((type . "text") (id . "gap") (text . ""))
       ,@(cl-loop for r in requests append (claude-approve--card r now))
       ,@(when (and ticker (not (string-empty-p ticker)))
           `(((type . "text") (id . "ticker") (face . "dim") (text . ,ticker))))))))

;;; Presses: every decision is a button, guarded per card; no key decides

(defun claude-approve--guarded (id fn)
  "FN, unless the card of request ID is still in its guard time or gone."
  (lambda (&rest args)
    (cond ((not (claude-approve--find id)) (message "claude-approve: %s is no longer pending" id))
          ((not (claude-approve-armed-p id)) (message "claude-approve: press on %s ignored, card just appeared" id))
          (t (apply fn args)))))

(defun claude-approve--bulk (verdict)
  "Answer every ticked, armed request with VERDICT."
  (dolist (id (copy-sequence (widgetry-selection-selected claude-approve--selection)))
    (if (claude-approve-armed-p id) (claude-approve-answer id verdict)
      (message "claude-approve: %s skipped, card just appeared" id))))

(defun claude-approve--toggle-open (id)
  (setq claude-approve--open (if (member id claude-approve--open) (remove id claude-approve--open)
                               (cons id claude-approve--open)))
  (when-let* (((member id claude-approve--open))
              (r (claude-approve--find id))
              ((not (gethash id claude-approve--previews))))
    (claude-approve--preview-start r))
  (claude-approve--redraw))

(defun claude-approve--actions (request)
  "Alist of button node id to the function a press of it calls, for REQUEST."
  (let* ((id (alist-get 'id request))
         (questions (append (alist-get 'questions (alist-get 'input request)) nil))
         (key (lambda (suffix) (format "approve-%s-%s" id suffix)))
         (guard (lambda (fn) (claude-approve--guarded id fn))))
    (append
     `((,(funcall key "open") . ,(lambda () (claude-approve--toggle-open id)))
       (,(funcall key "tick") . ,(lambda (&rest _) (widgetry-selection-toggle claude-approve--selection id)))
       (,(funcall key "deny") . ,(funcall guard (lambda () (claude-approve-answer id "deny")))))
     (when questions
       (cons (cons (funcall key "send") (funcall guard (lambda () (claude-approve--send-answers id questions))))
               (cl-loop for q in questions for i from 0
                        append (cl-loop for o in (append (alist-get 'options q) nil) for j from 0
                                        collect (let ((text (alist-get 'question q)) (label (alist-get 'label o))
                                                      (multiple (eq t (alist-get 'multiSelect q))))
                                                  (cons (funcall key (format "q%d-%d" i j))
                                                        (funcall guard (lambda () (claude-approve--pick
                                                                                   id text label multiple
                                                                                   questions))))))))))))

(defun claude-approve--arm ()
  "Make the buttons of exactly the pending cards and the header answer."
  (maphash (lambda (k _) (when (string-prefix-p "approve-" k) (remhash k neomoon-stage-actions)))
           neomoon-stage-actions)
  (dolist (r claude-approve--pending)
    (pcase-dolist (`(,node . ,fn) (claude-approve--actions r))
      (puthash node fn neomoon-stage-actions)))
  (when claude-approve--pending
    (puthash "approve-all" (lambda (&rest _) (widgetry-selection-toggle-all claude-approve--selection))
             neomoon-stage-actions)
    (puthash "approve-sel-deny" (lambda () (claude-approve--bulk "deny")) neomoon-stage-actions)))

(defun claude-approve--tint (scene)
  "Tint the lines of the ticked cards (`neomoon-stage-render-functions')."
  (when (equal (neomoon-stage-scene-id scene) claude-approve-scene-id)
    (remove-overlays (point-min) (point-max) 'widgetry-selection-tint t)
    (dolist (id (widgetry-selection-selected claude-approve--selection))
      (save-excursion
        (goto-char (point-min))
        (when (text-property-search-forward 'neomoon-stage-node (format "line-%s" id) t)
          (widgetry-selection-tint (line-beginning-position) (min (point-max) (1+ (line-end-position)))))))))

(add-hook 'neomoon-stage-render-functions #'claude-approve--tint)

;;; Drawing: the scene is a function of the pending requests, so a card exists iff its request does

(defun claude-approve--flash ()
  "Flash the mode line once, and refresh the for-you pill, for a new request."
  (unless noninteractive
    (when (fboundp 'neomoon-for-you-pill-update) (ignore-errors (neomoon-for-you-pill-update)))
    (invert-face 'mode-line)
    (run-at-time 0.2 nil #'invert-face 'mode-line)))

(defun claude-approve--display-tty ()
  "Show the card in a full-width bottom window: a side window overflows a terminal."
  (unless noninteractive
    (let ((buf (or (get-buffer (neomoon-stage-buffer-name claude-approve-scene-id))
                   (neomoon-stage-render (neomoon-stage-scene claude-approve-scene-id)))))
      ;; Selected: a button of an unfocused window only takes the window on its first tap
      (when-let* ((window (or (get-buffer-window buf t)
                              (display-buffer buf '((display-buffer-reuse-window display-buffer-at-bottom)
                                                    (window-height . 0.5))))))
        (select-window window)))))

(defun claude-approve-render (requests &optional waiting ticker)
  "Make the scene show exactly REQUESTS (and the terminal WAITING line, the
TICKER); close it when there is neither.  The desktop calls it with the spool, a
remote Neomoon with what the gateway carried."
  (let* ((now (float-time)) (ids (mapcar (lambda (r) (alist-get 'id r)) requests))
         (open (gethash claude-approve-scene-id neomoon-stage-scenes))
         (seen (mapcar (lambda (r) (alist-get 'id r)) claude-approve--pending)))
    (setq claude-approve--pending requests claude-approve--waiting waiting claude-approve--ticker ticker
          claude-approve--open (seq-intersection claude-approve--open ids))
    ;; A request just arrived: its card opens at once; only the user's press folds it.
    (dolist (r requests)
      (let ((id (alist-get 'id r)))
        (unless (member id seen)
          (push id claude-approve--open)
          (unless (gethash id claude-approve--previews) (claude-approve--preview-start r)))))
    (dolist (table (list claude-approve--shown claude-approve--previews claude-approve--picks
                         claude-approve--failed neomoon-approve--refused))
      (dolist (k (hash-table-keys table)) (unless (member k ids) (remhash k table))))
    (dolist (id ids) (unless (gethash id claude-approve--shown) (puthash id now claude-approve--shown)))
    (claude-approve--arm)
    (if (or requests waiting)
        (let ((root (claude-approve-scene requests now waiting ticker)))
          (unless (and open (equal root (neomoon-stage-scene-root open)))
            (neomoon-stage-show "approve" claude-approve-scene-id
                              (format "Permissions (%d)" (length requests)) root "system")
            ;; A request is blocking its agent: its card takes a window once, when the id first
            ;; appears (never again on a redraw), and every new request flashes the mode line.
            (when (cl-find-if-not (lambda (id) (member id seen)) ids)
              (claude-approve--flash)
              (unless (or open (bound-and-true-p neomoon-layout-phone))
                (if (display-graphic-p)
                    (neomoon-stage-display claude-approve-scene-id)
                  (claude-approve--display-tty)))))
          ;; Redraw when the youngest card's guard ends, to swap its dim text for buttons
          (when-let* ((wait (cl-loop for id in ids for left = (- (+ (gethash id claude-approve--shown)
                                                                    claude-approve-guard)
                                                                 now)
                                     when (> left 0) maximize left)))
            (neomoon-sched-cancel 'approve-guard)
            (neomoon-sched-after-idle 0 #'claude-approve--redraw 'approve-guard :wait (+ wait 0.05))))
      (when open (neomoon-stage-close "approve" claude-approve-scene-id)))
    (run-hooks 'claude-approve-changed-hook)))

(defun claude-approve--redraw ()
  "Draw the scene again from the requests it has, for a change of view only."
  (claude-approve-render claude-approve--pending claude-approve--waiting claude-approve--ticker))

(defun claude-approve--answered (id)
  "Request ID was answered here: its card goes at once."
  (if claude-approve-answer-function
      (claude-approve-render (cl-remove id claude-approve--pending :key (lambda (r) (alist-get 'id r))
                                        :test #'equal)
                             claude-approve--waiting claude-approve--ticker)
    (claude-approve--draw)))

(defvar claude-approve-ticker-window 600 "Seconds an auto-answered request stays on the ticker.")

(defun claude-approve--ticker-text (&optional now)
  "The ticker of the newest requests the hook answered itself in the last
`claude-approve-ticker-window' seconds, or nil."
  (let* ((file (expand-file-name "journal.jsonl" claude-approve-dir))
         (size (file-attribute-size (file-attributes file)))
         (since (- (or now (float-time)) claude-approve-ticker-window))
         (rows nil))
    (when size
      (with-temp-buffer
        (insert-file-contents file nil (max 0 (- size 16384)) size)
        (dolist (line (split-string (buffer-string) "\n" t))
          (when-let* ((row (ignore-errors (json-parse-string line :object-type 'alist)))
                      ((equal (alist-get 'via row) "auto"))
                      (time (neomoon-data-iso-time (alist-get 'time row)))
                      ((> time since)))
            (push (format "%s%s %s" (if (equal (alist-get 'answer row) "deny") "denied " "")
                          (alist-get 'agent row "") (alist-get 'summary row ""))
                  rows)))))
    (when rows
      (concat "auto: " (mapconcat (lambda (s) (truncate-string-to-width s 40 nil nil "…"))
                                  (seq-take rows 5) " · ")))))

(defvar claude-approve-use-file (neomoon-service-file "editor/use")
  "The file naming the Neomoon daemon in use: gnu, neomacs (slot a) or b.")

(declare-function neomoon-slot-active-p "neomoon-slot")

(defun claude-approve--owner-p ()
  "Non-nil when this daemon draws the queue: GNU Emacs and Neomacs share the scene
store, so only the one the user uses draws it, or both would redraw each other."
  (let ((use (if (file-readable-p claude-approve-use-file)
                 (string-trim (neomoon-data-slurp claude-approve-use-file))
               "gnu")))
    (if (fboundp 'neomacs-surface-create)
        ;; A Neomacs slot draws it only while it is the active one (neomoon-slot.el)
        (and (member use '("neomacs" "b"))
             (or (not (fboundp 'neomoon-slot-active-p)) (neomoon-slot-active-p)))
      (not (member use '("neomacs" "b"))))))

(defun claude-approve--draw ()
  "Make the Stage show exactly the pending requests, in the one queue scene."
  (unless (or claude-approve-answer-function ; a remote Neomoon shows what the gateway sends
              (not (claude-approve--owner-p)))
    (claude-approve--draw-1)))

(defun claude-approve--draw-1 ()
  (let* ((requests (claude-approve--requests))
         (ids (mapcar (lambda (r) (alist-get 'id r)) requests))
         (waiting (and (not ids) (claude-approve--terminal-wait))))
    (claude-approve--cleanup requests)
    (dolist (r requests)
      (unless (gethash (alist-get 'id r) claude-approve--shown)
        (message "%s asks permission: %s %s" (claude-approve--agent r) (alist-get 'tool r)
                 (truncate-string-to-width (or (alist-get 'summary r) "") 60))))
    (claude-approve-render requests waiting (and ids (claude-approve--ticker-text)))
    ;; No polling: the hook removes its request file when it gives up, and the watches see that.
    ;; Look again only when requests/ is not watched.
    (unless (file-notify-valid-p claude-approve--watch)
      (claude-approve--look-in claude-approve-interval))))

;;; Markers in answers/ the hook reads (deny only: an allow there would be any agent's)

(defun claude-approve--marker-sync (name var value op where &optional text)
  "Make the marker answers/NAME exist iff VAR is non-nil, or VALUE when the
variable watcher calls for a global `set' (OP); a let or a buffer-local WHERE
changes nothing.  TEXT is the marker's contents (default empty)."
  (let ((marker (expand-file-name (concat "answers/" name) claude-approve-dir))
        (on (if op (and (eq op 'set) value) (default-value var))))
    ;; answers/ is writable in the editor container only: elsewhere the marker stays
    (condition-case err
        (cond ((or where (memq op '(let unlet defvaralias))))
              (on (make-directory (file-name-directory marker) t)
                  (write-region (or text "") nil marker nil 'silent))
              ((file-exists-p marker) (delete-file marker)))
      (file-error (message "claude-approve: %s stays as it is: %s" name (error-message-string err))))))

(defun claude-approve--auto-deny-sync (&optional _symbol value op where)
  "Make the marker answers/auto-deny match `claude-approve-auto-deny'.
Switching it on by a global `set' inside a command asks the reason first, so
every path (board, Settings page, `setopt') asks once; other callers use the
last or default reason."
  (when (and (eq op 'set) value (not where) (not (default-value 'claude-approve-auto-deny))
             (not noninteractive) this-command)
    (claude-approve-read-auto-deny-why))
  (claude-approve--marker-sync "auto-deny" 'claude-approve-auto-deny value op where
                               (claude-approve--auto-deny-why)))

(defconst claude-approve-auto-deny-default-why
  "The user is away; don't wait for approvals — report back instead"
  "The reason agents are told when auto-deny is switched on without one.")

(defvar claude-approve--auto-deny-last nil "The reason last given for auto-deny.")

(defun claude-approve--auto-deny-why ()
  "The reason for the marker: the last given, else the default.
One line, at most 200 characters."
  (let ((why (string-trim (replace-regexp-in-string "[\n\r]+" " " (or claude-approve--auto-deny-last "")))))
    (truncate-string-to-width (if (string-empty-p why) claude-approve-auto-deny-default-why why) 200)))

(defun claude-approve-auto-deny-reason-text ()
  "The reason in the marker answers/auto-deny, or nil when it is off or holds none."
  (let ((file (expand-file-name "answers/auto-deny" claude-approve-dir)))
    (when (file-exists-p file)
      (let ((text (string-trim (with-temp-buffer
                                 (insert-file-contents file nil 0 1000)
                                 (buffer-string)))))
        (and (not (string-empty-p text)) text)))))

(defun claude-approve-read-auto-deny-why ()
  "Ask why auto-deny goes on and remember it.
Empty input keeps the last or default reason."
  (let* ((default (claude-approve--auto-deny-why))
         (input (read-string (format-prompt "Why? (agents see this)" default) nil nil default)))
    (setq claude-approve--auto-deny-last
          (if (string-empty-p (string-trim input)) default input))))

(defvar claude-approve-auto-deny-reason)

(defun claude-approve--auto-deny-answer-text ()
  "What an auto-denied request is told: the reason when there is one."
  (if-let* ((why (claude-approve-auto-deny-reason-text)))
      (concat "Auto-denied: " why)
    claude-approve-auto-deny-reason))

(defun claude-approve-auto-deny-on-p ()
  "Whether the hook auto-denies: read from the marker file, the one the hook reads."
  (file-exists-p (expand-file-name "answers/auto-deny" claude-approve-dir)))

(defun claude-approve--follow-markers ()
  "Set auto-deny from its marker, the truth the hook reads, writing nothing:
only a later change of the setting writes the marker."
  (remove-variable-watcher 'claude-approve-auto-deny #'claude-approve--auto-deny-sync)
  (set-default 'claude-approve-auto-deny (claude-approve-auto-deny-on-p))
  (add-variable-watcher 'claude-approve-auto-deny #'claude-approve--auto-deny-sync))

(defcustom claude-approve-auto-deny nil
  "Non-nil: the PermissionRequest hook denies every request at once, telling the
agent to use an MCP tool or report which one it needs.  Calls that are
read-only or on the allowlist never reach the hook, so they are unaffected.
Each denial is journaled `via \"auto\"'.  Takes effect once the installed homund
has the marker (an image build)."
  :type 'boolean :group 'claude)
(put 'claude-approve-auto-deny 'risky-local-variable t)

(defconst claude-approve-auto-deny-reason
  "Auto-denied by the user's setting: use an MCP tool for this (the homun emacs MCP tools, or other MCP servers listed in your tools), or, if none fits, stop and report which MCP tool you need (name, inputs, what it should do) so Tally can request one."
  "What an auto-denied request is told: AUTO_DENY of homund's approve.rs.")

(defvar claude-approve-auto-deny-grace 15
  "Seconds the requests pending at the switch to auto-deny stay answerable.")

(defun claude-approve--doom-tick (&optional now)
  "At the time of `claude-approve--doomed' deny what is left of its requests.
Before it, redraw their countdown and look again in a second."
  (neomoon-sched-cancel 'approve-doom)
  (pcase claude-approve--doomed
    ((guard (not (claude-approve-auto-deny-on-p))) (setq claude-approve--doomed nil))
    ((and `(,time . ,ids) (guard (>= (or now (float-time)) time)))
     (setq claude-approve--doomed nil)
     ;; The spool says what is still unanswered; the hook denies what came after the switch
     (dolist (request (claude-approve--requests))
       (when (member (alist-get 'id request) ids)
         (with-demoted-errors "claude-approve: %S"
           (claude-approve-answer (alist-get 'id request)
                                  (claude-approve-deny-with (claude-approve--auto-deny-answer-text)) t)))))
    (`(,_ . ,_)
     (neomoon-sched-after-idle 0 #'claude-approve--doom-tick 'approve-doom :wait 1)))
  (claude-approve--redraw))

(defun claude-approve-set-auto-deny (value)
  "Turn auto-deny on or off (VALUE) and redraw the queue's toggle.
On: the requests pending now are denied after `claude-approve-auto-deny-grace'
seconds; off takes that back."
  (setq claude-approve-auto-deny (and value (not (eq value :false)) t))
  ;; Where the marker could not be written the setting did not change
  (claude-approve--follow-markers)
  (let ((ids (and claude-approve-auto-deny (not claude-approve-answer-function)
                  (mapcar (lambda (r) (alist-get 'id r)) (claude-approve--requests)))))
    (setq claude-approve--doomed
          (and ids (cons (+ (float-time) claude-approve-auto-deny-grace) ids))))
  (claude-approve--doom-tick))

;;; Permission cooldown: the hook denies a subagent that keeps prompting (homund cooldown.rs)

(defvar claude-approve-cooldown)
(defvar claude-approve-cooldown-burst)
(defvar claude-approve-cooldown-window)
(defvar claude-approve-cooldown-seconds)

(defun claude-approve--cooldown-set (symbol value)
  "Set SYMBOL to VALUE and write answers/cooldown.json, the file the hook reads.
Where answers/ is not writable the setting stays in Emacs only (a message)."
  (set-default symbol value)
  (when (boundp 'claude-approve-cooldown-emacs)
    (condition-case err
        (let ((file (expand-file-name "answers/cooldown.json" claude-approve-dir)))
          (make-directory (file-name-directory file) t)
          (write-region (json-serialize
                         `(:enabled ,(if claude-approve-cooldown t :false)
                           :burst ,claude-approve-cooldown-burst
                           :window ,claude-approve-cooldown-window
                           :cooldown ,claude-approve-cooldown-seconds
                           :emacs ,claude-approve-cooldown-emacs))
                        nil file nil 'silent))
      (file-error (message "claude-approve: cooldown settings stay as they are: %s"
                           (error-message-string err))))))

(defgroup claude-approve-cooldown nil "Permission cooldown." :group 'claude)

(defcustom claude-approve-cooldown t
  "Non-nil: a subagent that raised `claude-approve-cooldown-burst' prompts
within `claude-approve-cooldown-window' seconds is denied, without asking you,
for `claude-approve-cooldown-seconds', told to use the typed MCP tools, batch
its work or report back.  The Manager's own session is never limited.  Each
denial is in the event log (PermissionCooldown) and the approval journal."
  :type 'boolean :set #'claude-approve--cooldown-set :group 'claude-approve-cooldown)

(defcustom claude-approve-cooldown-burst 3
  "Prompts one subagent may raise within the window before its cooldown starts."
  :type 'natnum :set #'claude-approve--cooldown-set :group 'claude-approve-cooldown)

(defcustom claude-approve-cooldown-window 600
  "Seconds the prompts of a subagent are counted over."
  :type 'natnum :set #'claude-approve--cooldown-set :group 'claude-approve-cooldown)

(defcustom claude-approve-cooldown-seconds 600
  "Seconds a subagent's prompts are denied once its burst is used."
  :type 'natnum :set #'claude-approve--cooldown-set :group 'claude-approve-cooldown)

(defcustom claude-approve-cooldown-emacs 1
  "Raw emacsclient prompts one subagent may raise within the window.
The next one is denied."
  :type 'natnum :set #'claude-approve--cooldown-set :group 'claude-approve-cooldown)

(defun claude-approve--look-in (seconds)
  "Look at the requests in SECONDS, unless a look is due before that."
  (let ((at (+ (float-time) seconds)))
    (unless (and claude-approve--timer (<= claude-approve--timer at))
      (neomoon-sched-cancel 'approve-look)
      (setq claude-approve--timer at)
      (neomoon-sched-after-idle 0 (lambda () (setq claude-approve--timer nil)
                                    (with-demoted-errors "claude-approve: %S"
                                      (claude-approve--draw)))
                                'approve-look :wait seconds))))

(defun claude-approve--watch-dir (dir delay)
  "Look at the requests DELAY seconds after a change in DIR; the watch, or nil."
  (ignore-errors
    (file-notify-add-watch dir '(change) (lambda (_) (claude-approve--look-in delay)))))

;;;###autoload
(defun claude-approve-start ()
  "Watch for permission requests."
  (interactive)
  (neomoon-sched-cancel 'approve-look)
  (setq claude-approve--timer nil)
  (mapc #'file-notify-rm-watch (list claude-approve--watch claude-approve--answers-watch
                         claude-approve--events-watch))
  (let ((requests (expand-file-name "requests/" claude-approve-dir))
        (answers (expand-file-name "answers/" claude-approve-dir)))
    (ignore-errors (make-directory requests t))
    (ignore-errors (make-directory answers t))
    (setq claude-approve--watch
          (claude-approve--watch-dir requests claude-approve-delay)
          claude-approve--answers-watch
          (claude-approve--watch-dir answers claude-approve-delay)
          claude-approve--events-watch
          (claude-approve--watch-dir (bound-and-true-p claude-events-dir) claude-approve-interval)))
  (claude-approve--follow-markers)
  ;; Scenes of the old one-scene-per-request cards, left in the store
  (dolist (sid (hash-table-keys neomoon-stage-scenes))
    (when (string-match-p "\\`approve-[0-9]+-[0-9]+\\'" sid) (ignore-errors (neomoon-stage-close "approve" sid))))
  (claude-approve--look-in claude-approve-delay))

(claude-approve-start)
(provide 'claude-approve)
;;; claude-approve.el ends here
