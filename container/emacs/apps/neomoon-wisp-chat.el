;;; neomoon-wisp-chat.el --- Talk to an agent through its wisp: a floating box and a fast Haiku -*- lexical-binding: t -*-
;; SPDX-License-Identifier: Unlicense

;; A right-click on the manager's wisp (or an agent's board row or transcript name) opens a small floating child frame beside it: one input
;; line and a short reply area.  RET sends, C-g or ESC closes.  The answer streams from the
;; wisp-chat service (a warm Haiku session on the subscription, over a unix socket) or, with
;; `neomoon-wisp-chat-backend' set to `api', from the Anthropic Messages API (model
;; `neomoon-wisp-chat-model'), through a `curl' process, so Emacs never waits.  For the API the key is read from `neomoon-wisp-chat-key-file' and goes to curl on its standard input
;; only (never on a command line or into a buffer).
;;
;; The system prompt is built per agent from `neomoon-wisp-chat-persona': who it is, what is
;; running (the board), the tail of its transcript and the budget line.  The manager's persona is
;; in `neomoon-wisp-chat-personas'; any other role session gets one from the host's role registry
;; (name, pronouns, job and identity text, all supplied at runtime) and its main transcript, and a
;; subagent one from its type, its brief and the tail of its own transcript.
;; The model is conversational and read only: when real work is asked for it ends its answer with
;; the line `[[WORK]]' and the box offers a button that forwards the user's message to the manager's
;; compose queue.  The history is short and per session; calls are rate limited and the box shows
;; what the session has cost (an estimate from the token counts and `neomoon-wisp-chat-prices').

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'seq)
(require 'neomoon-paths)
(require 'neomoon-popup)
(require 'neomoon-button)

(declare-function neomoon-wisp--find "neomoon-wisp")
(declare-function claude-compose--enqueue "claude-compose-queue")
(declare-function claude-compose--wire "claude-compose")
(declare-function claude-compose--main-file "claude-compose")
(declare-function claude-board--tasks "claude-board")
(declare-function claude-board--mains "claude-board")
(declare-function claude-agent--subagent "claude-agent")
(declare-function neomoon-tools--roles "neomoon-tools")
(declare-function claude-role-name "claude-identity")
(declare-function neomoon-usage-data "neomoon-usage")
(declare-function neomoon-facelift-colour "neomoon-facelift")
(defvar neomoon-wisp--frame)
(defvar neomoon-wisp-talk-functions)

(defgroup neomoon-wisp-chat nil "Chat through a wisp." :group 'neomoon)

(defcustom neomoon-wisp-chat-backend 'service
  "Where the answers come from.
`service': the wisp-chat service, a warm Haiku session on the subscription,
reached over the unix socket `neomoon-wisp-chat-socket' (costs nothing per
call).  `api': the Anthropic Messages API with a key, billed per token."
  :type '(choice (const :tag "Warm subscription session" service) (const :tag "Anthropic API" api)))
(defcustom neomoon-wisp-chat-socket nil
  "Unix socket of the wisp-chat service.
Nil is its `socket' under the services directory."
  :type '(choice (const nil) file))
(defcustom neomoon-wisp-chat-model "claude-haiku-5-5" "The model that answers (backend `api')." :type 'string)
(defcustom neomoon-wisp-chat-key-file "~/.config/anthropic/api.key"
  "File with the API key, one line." :type 'file)
(defcustom neomoon-wisp-chat-api "https://api.anthropic.com/v1/messages" "The endpoint." :type 'string)
(defcustom neomoon-wisp-chat-identity-glob "~/.claude/projects/*/memory/identity-*.md"
  "Files, as a glob, of which the first is the manager's identity text." :type 'string)
(defcustom neomoon-wisp-chat-max-tokens 400 "Longest answer." :type 'integer)
(defcustom neomoon-wisp-chat-history-turns 6 "Exchanges kept per session." :type 'integer)
(defcustom neomoon-wisp-chat-transcript-bytes 8000 "Bytes of transcript tail in the prompt (about 2k tokens)."
  :type 'integer)
(defcustom neomoon-wisp-chat-min-interval 2.0 "Seconds between two calls." :type 'number)
(defcustom neomoon-wisp-chat-per-hour 40 "Most calls in an hour." :type 'integer)
(defcustom neomoon-wisp-chat-prices '(1.0 . 5.0)
  "Estimated USD per million tokens, (INPUT . OUTPUT).
Check the console before trusting it."
  :type '(cons number number))

(defvar neomoon-wisp-chat-personas
  '(("manager" :name "the manager" :identity neomoon-wisp-chat--manager-identity
     :transcript claude-compose--main-file))
  "Per wisp id: a plist of :name, :identity and :transcript.
:identity is a function returning text, :transcript one returning the agent's
transcript file.")

;;;; Who an id is

(defun neomoon-wisp-chat--role-key (id)
  "The role key of ID, or nil.
ID is a role key or the session id of a role's main transcript."
  (let ((keys (mapcar (lambda (r) (symbol-name (car r))) (ignore-errors (neomoon-tools--roles)))))
    (if (member id keys) id
      (when (fboundp 'claude-board--mains)
        (when-let* ((main (seq-find (lambda (m) (equal (file-name-base (or (plist-get m :transcript) "")) id))
                                    (ignore-errors (claude-board--mains))))
                    (key (format "%s" (plist-get main :role)))
                    ((member key keys)))
          key)))))

(defun neomoon-wisp-chat--role-text (key)
  "What the registry says of role KEY: pronouns, job and identity text."
  (let ((role (alist-get (intern key) (ignore-errors (neomoon-tools--roles)))))
    (string-join
     (delq nil (mapcar (lambda (f) (let ((v (alist-get (car f) role)))
                                     (and (stringp v) (not (string-empty-p v)) (format (cdr f) v))))
                       '((pronouns . "Pronouns: %s.") (job . "Your job: %s") (identity . "%s"))))
     "\n")))

(defun neomoon-wisp-chat--role-persona (id)
  "A persona for the role session ID names, from the registry, or nil."
  (when-let* ((key (neomoon-wisp-chat--role-key id)))
    (list :name (claude-role-name key) :warm key
          :identity (lambda () (neomoon-wisp-chat--role-text key))
          :transcript (lambda ()
                        (when-let* ((main (seq-find (lambda (m) (equal (format "%s" (plist-get m :role)) key))
                                                    (claude-board--mains))))
                          (plist-get main :transcript))))))

(defun neomoon-wisp-chat--brief (file)
  "The first user message of transcript FILE, its brief, cut short."
  (when (and file (file-readable-p file))
    (with-temp-buffer
      (insert-file-contents file nil 0 12000)
      (when-let* ((rec (ignore-errors (json-parse-string (buffer-substring (point-min) (pos-eol))
                                                          :object-type 'alist :array-type 'list)))
                  (content (alist-get 'content (alist-get 'message rec)))
                  (text (if (stringp content) content
                          (mapconcat #'neomoon-wisp-chat--block (and (listp content) content) " "))))
        (truncate-string-to-width (string-trim text) 1200 nil nil "…")))))

(defun neomoon-wisp-chat--subagent-persona (id)
  "A persona for the subagent ID, or nil.
It has the agent's type, brief and own transcript."
  (when-let* (((require 'claude-agent nil t))
              (sub (ignore-errors (claude-agent--subagent (string-remove-prefix "agent-" id)))))
    (let ((type (or (plist-get sub :type) "agent")) (file (plist-get sub :transcript)))
      (list :name (format "a %s subagent" type) :warm "subagent"
            :identity (lambda ()
                        (string-join
                         (delq nil (list (format "You are a subagent of type %s%s, currently %s."
                                                 type (if-let* ((m (plist-get sub :model))) (format " (model %s)" m) "")
                                                 (plist-get sub :state))
                                         (when-let* ((d (plist-get sub :description))) (format "Your task: %s" d))
                                         (when-let* ((b (neomoon-wisp-chat--brief file)))
                                           (format "Your brief:\n%s" b))))
                         "\n"))
            :transcript (lambda () file)))))

(defun neomoon-wisp-chat-persona (id)
  "The persona plist for agent ID, or nil when there is no chat with it.
The table `neomoon-wisp-chat-personas' first, then a role session, then
a subagent."
  (or (cdr (assoc id neomoon-wisp-chat-personas))
      (neomoon-wisp-chat--role-persona id)
      (neomoon-wisp-chat--subagent-persona id)))

;;;; Prompt

(defun neomoon-wisp-chat--manager-identity ()
  (when-let* ((file (car (file-expand-wildcards (expand-file-name neomoon-wisp-chat-identity-glob)))))
    (with-temp-buffer (insert-file-contents file nil 0 4000) (buffer-string))))

(defun neomoon-wisp-chat--block (block)
  "One content BLOCK as text: its words, or a short note of the tool it calls."
  (pcase (alist-get 'type block)
    ("text" (or (alist-get 'text block) ""))
    ("tool_use"
     (if-let* ((name (alist-get 'name block)))
         (let* ((in (alist-get 'input block))
                (target (seq-some (lambda (k) (let ((v (alist-get k in))) (and (stringp v) v)))
                                  '(file_path command pattern description prompt))))
           (format "[tool %s%s]" name
                   (if target
                       (concat " " (truncate-string-to-width
                                    (replace-regexp-in-string "[ \t\n]+" " " target) 80 nil nil "…"))
                     "")))
       ""))
    (_ "")))

(defun neomoon-wisp-chat--tail (file)
  "The last turns of the transcript FILE as plain lines, within the byte budget."
  (when (and file (file-readable-p file))
    (let (lines)
      (with-temp-buffer
        (let* ((size (file-attribute-size (file-attributes file)))
               (start (max 0 (- size (* 4 neomoon-wisp-chat-transcript-bytes)))))
          (insert-file-contents file nil start size)
          (when (> start 0) (forward-line 1)))
        (while (not (eobp))
          (when-let* ((rec (ignore-errors (json-parse-string (buffer-substring (pos-bol) (pos-eol))
                                                              :object-type 'alist :array-type 'list)))
                      (msg (alist-get 'message rec))
                      (role (alist-get 'role msg))
                      ((member role '("user" "assistant")))
                      (content (alist-get 'content msg))
                      (text (if (stringp content) content
                              (mapconcat #'neomoon-wisp-chat--block (and (listp content) content) " "))))
            (unless (string-empty-p (string-trim text))
              (push (format "%s: %s" role (truncate-string-to-width (string-trim text) 400 nil nil "…"))
                    lines)))
          (forward-line 1)))
      (let ((out "") (budget neomoon-wisp-chat-transcript-bytes))
        (cl-dolist (l lines out)            ; newest first
          (when (> (+ (length out) (length l)) budget) (cl-return out))
          (setq out (concat l "\n" out)))))))

(defun neomoon-wisp-chat--board ()
  (when (fboundp 'claude-board--tasks)
    (let ((rows (ignore-errors (claude-board--tasks))))
      (if rows
          (mapconcat (lambda (r) (format "- %s %s (%s)" (or (plist-get r :kind) "task")
                                         (or (plist-get r :desc) (plist-get r :id) "")
                                         (or (plist-get r :state) "running")))
                     (seq-take rows 12) "\n")
        "nothing is running"))))

(defun neomoon-wisp-chat--budget ()
  (when-let* ((d (and (fboundp 'neomoon-usage-data) (ignore-errors (neomoon-usage-data))))
              ((numberp (plist-get d :five))))
    (format "Plan usage: %s%% of the 5h window, %s%% of the 7d window."
            (plist-get d :five) (plist-get d :seven))))

(defun neomoon-wisp-chat-system (id)
  "The system prompt for the agent behind wisp ID."
  (let* ((p (neomoon-wisp-chat-persona id))
         (identity (and (plist-get p :identity) (funcall (plist-get p :identity))))
         (file (and (plist-get p :transcript) (ignore-errors (funcall (plist-get p :transcript))))))
    (string-join
     (delq nil
           (list (format "You are %s, speaking through your wisp, a small floating chat box. Answer in at most three short sentences, plainly."
                         (or (plist-get p :name) "an agent"))
                 (and identity (concat "Who you are:\n" identity))
                 (or (plist-get p :instructions)
                     "You are read only here: you cannot run tools or change anything. If the user asks for real work (code, files, commands, anything to be done), say briefly that you will pass it on and end your answer with the line [[WORK]].")
                 (concat "Running now:\n" (or (neomoon-wisp-chat--board) "unknown"))
                 (neomoon-wisp-chat--budget)
                 (when-let* ((tail (neomoon-wisp-chat--tail file)))
                   (concat "Recent conversation (newest last):\n" tail))))
     "\n\n")))

;;;; Transport

(defvar neomoon-wisp-chat--calls nil "Times of recent calls, newest first.")
(defvar neomoon-wisp-chat--history nil "Alist wisp id -> list of (ROLE . TEXT), oldest first.")
(defvar neomoon-wisp-chat--cost 0.0 "Estimated USD spent this session.")
(defvar neomoon-wisp-chat--id nil "The wisp id of the call being made (the service keeps a session per id).")

(defun neomoon-wisp-chat--rate-error ()
  "A reason a call may not be made now, or nil."
  (let ((now (float-time)))
    (setq neomoon-wisp-chat--calls (seq-filter (lambda (tm) (< (- now tm) 3600)) neomoon-wisp-chat--calls))
    (cond ((and neomoon-wisp-chat--calls
                (< (- now (car neomoon-wisp-chat--calls)) neomoon-wisp-chat-min-interval))
           "Slow down a moment.")
          ((>= (length neomoon-wisp-chat--calls) neomoon-wisp-chat-per-hour)
           (format "%d messages an hour is the limit." neomoon-wisp-chat-per-hour)))))

(defun neomoon-wisp-chat--sse (state chunk on-event)
  "Feed CHUNK to the SSE parser STATE (a cons holding the unparsed rest).
Call ON-EVENT with each decoded `data:' object (an alist)."
  (let ((all (concat (car state) chunk)) (start 0))
    (while (string-match "\n" all start)
      (let ((line (substring all start (match-beginning 0))))
        (setq start (match-end 0))
        (when (string-prefix-p "data: " line)
          (when-let* ((obj (ignore-errors (json-parse-string (substring line 6) :object-type 'alist))))
            (funcall on-event obj)))))
    (setcar state (substring all start))))

(defun neomoon-wisp-chat--stream (system messages on-event on-done)
  "Stream an answer from the backend `neomoon-wisp-chat-backend' names.
Arguments and return as for `neomoon-wisp-chat--stream-api'.  Replaced by tests."
  (if (eq neomoon-wisp-chat-backend 'api)
      (neomoon-wisp-chat--stream-api system messages on-event on-done)
    (neomoon-wisp-chat--stream-service system messages on-event on-done)))

(defun neomoon-wisp-chat--stream-service (system messages on-event on-done)
  "Ask the wisp-chat service for the last of MESSAGES under SYSTEM.
The service keeps the conversation warm, so only the newest user text goes; it
answers with the same SSE events as the API.  Return the process."
  (let* ((body (make-temp-file "wisp-chat" nil ".json"))
         (state (list ""))
         (errbuf (generate-new-buffer " *wisp-chat-err*")))
    (set-file-modes body #o600)
    (let ((coding-system-for-write 'utf-8-unix))
      (write-region (json-serialize `((id . ,(or neomoon-wisp-chat--id "manager")) (system . ,system)
                                      (text . ,(cdar (last messages)))))
                    nil body nil 'silent))
    (make-process
     :name "wisp-chat" :noquery t :connection-type 'pipe :coding 'utf-8
     :command (list "curl" "-sN" "--max-time" "60" "--unix-socket"
                    (expand-file-name (or neomoon-wisp-chat-socket (neomoon-service-file "wisp-chat/socket")))
                    "--data-binary" (concat "@" body) "http://wisp-chat/chat")
     :filter (lambda (_p s) (neomoon-wisp-chat--sse state s on-event))
     :stderr errbuf
     :sentinel (lambda (p _e)
                 (unless (process-live-p p)
                   (ignore-errors (delete-file body))
                   (kill-buffer errbuf)
                   (funcall on-done (and (/= (process-exit-status p) 0)
                                         (format "wisp-chat service unreachable (curl %d)"
                                                 (process-exit-status p)))))))))

(defun neomoon-wisp-chat--stream-api (system messages on-event on-done)
  "Call the API with SYSTEM and MESSAGES, streaming.
ON-EVENT gets each SSE object, ON-DONE the error string or nil.
Return the process.  Replaced by tests."
  (let* ((key (string-trim (with-temp-buffer
                             (insert-file-contents (expand-file-name neomoon-wisp-chat-key-file))
                             (buffer-string))))
         (body (make-temp-file "wisp-chat" nil ".json"))
         (state (list ""))
         (errbuf (generate-new-buffer " *wisp-chat-err*"))
         (proc nil))
    (set-file-modes body #o600)
    (let ((coding-system-for-write 'utf-8-unix))
      (write-region (json-serialize `((model . ,neomoon-wisp-chat-model)
                                      (max_tokens . ,neomoon-wisp-chat-max-tokens)
                                      (stream . t) (system . ,system)
                                      (messages . ,(vconcat (mapcar (lambda (m) `((role . ,(car m)) (content . ,(cdr m))))
                                                                    messages)))))
                    nil body nil 'silent))
    (setq proc (make-process
                :name "wisp-chat" :noquery t :connection-type 'pipe :coding 'utf-8
                :command (list "curl" "-sN" "--max-time" "60" "-K" "-")
                :filter (lambda (_p s) (neomoon-wisp-chat--sse state s on-event))
                :stderr errbuf
                :sentinel (lambda (p _e)
                            (unless (process-live-p p)
                              (ignore-errors (delete-file body))
                              (kill-buffer errbuf)
                              (funcall on-done (and (/= (process-exit-status p) 0)
                                                    (format "curl failed (%d)" (process-exit-status p))))))))
    ;; The key and the call's options go over stdin, never onto the command line.
    (process-send-string proc (format "url = \"%s\"\nheader = \"x-api-key: %s\"\nheader = \"anthropic-version: 2023-06-01\"\nheader = \"content-type: application/json\"\ndata-binary = \"@%s\"\n"
                                      neomoon-wisp-chat-api key body))
    (process-send-eof proc)
    proc))

;;;; Asking

(defun neomoon-wisp-chat--price (in out)
  "Estimated USD of IN input and OUT output tokens; nothing on the subscription."
  (if (eq neomoon-wisp-chat-backend 'service) 0.0
    (/ (+ (* in (car neomoon-wisp-chat-prices)) (* out (cdr neomoon-wisp-chat-prices))) 1e6)))

(defun neomoon-wisp-chat-ask (id text on-delta on-done)
  "Ask the agent of wisp ID TEXT.
ON-DELTA gets the answer so far on each piece; ON-DONE the final text, an error
string or nil, and the cost of this call.  Return the process, or nil when
refused (ON-DONE has then been called with the reason)."
  (if-let* ((why (neomoon-wisp-chat--rate-error)))
      (progn (funcall on-done nil why 0.0) nil)
    (push (float-time) neomoon-wisp-chat--calls)
    (let* ((hist (alist-get id neomoon-wisp-chat--history nil nil #'equal))
           (messages (append hist (list (cons "user" text))))
           (answer "") (in 0) (out 0) (err nil)
           (neomoon-wisp-chat--id (or (plist-get (neomoon-wisp-chat-persona id) :warm) id)))
      (neomoon-wisp-chat--stream
       (neomoon-wisp-chat-system id) messages
       (lambda (ev)
         (pcase (alist-get 'type ev)
           ("content_block_delta"
            (setq answer (concat answer (or (alist-get 'text (alist-get 'delta ev)) "")))
            (funcall on-delta answer))
           ("message_start" (setq in (or (alist-get 'input_tokens (alist-get 'usage (alist-get 'message ev))) 0)))
           ("message_delta" (setq out (or (alist-get 'output_tokens (alist-get 'usage ev)) out)))
           ("error" (setq err (or (alist-get 'message (alist-get 'error ev)) "the API refused")))))
       (lambda (failure)
         (let ((cost (neomoon-wisp-chat--price in out)) (problem (or err failure)))
           (cl-incf neomoon-wisp-chat--cost cost)
           (unless (or problem (string-empty-p answer))
             (setf (alist-get id neomoon-wisp-chat--history nil nil #'equal)
                   (last (append messages (list (cons "assistant" answer)))
                        (* 2 neomoon-wisp-chat-history-turns))))
           (funcall on-done answer problem cost)))))))

(defun neomoon-wisp-chat-work-p (answer)
  "Non-nil when ANSWER asks for the message to be forwarded."
  (string-match-p "^\\[\\[WORK\\]\\]\\s-*\\'" (string-trim-right answer)))

(defun neomoon-wisp-chat-clean (answer)
  "ANSWER without its [[WORK]] marker."
  (string-trim (replace-regexp-in-string "\\[\\[ACT\\]\\]\\(?:.\\|\n\\)*" ""
                                         (replace-regexp-in-string "\\[\\[WORK\\]\\]" "" answer))))

(defun neomoon-wisp-chat-forward (text &optional id)
  "Put TEXT into the manager's compose queue.
For an agent other than the manager (ID) the message says whom it was meant for."
  (require 'claude-compose)
  (let ((who (and id (not (equal id "manager")) (plist-get (neomoon-wisp-chat-persona id) :name))))
    (claude-compose--enqueue
     (claude-compose--wire (if who (format "(Said to %s, id %s, in its wisp chat) %s" who id text) text) nil))))

;;;; The box

(defvar neomoon-wisp-chat--frame nil "The one open box (a child frame), or nil.")
(defvar neomoon-wisp-chat--from nil "The window that was selected when the box opened.")
(defvar neomoon-wisp-chat--anchor nil "Where the box sits, fixed at opening.")
(defvar-local neomoon-wisp-chat--wisp nil "The id of the agent this box talks to.")
(defvar-local neomoon-wisp-chat--input nil "Marker where the input line starts.")
(defvar-local neomoon-wisp-chat--last nil "The last message sent, for the forward button.")
(defvar-local neomoon-wisp-chat--busy nil)

(defvar neomoon-wisp-chat-mode-map
  (let ((m (make-sparse-keymap)))
    (define-key m (kbd "RET") #'neomoon-wisp-chat-send)
    (define-key m (kbd "S-<return>") #'newline)
    (define-key m (kbd "M-RET") #'newline)
    (define-key m (kbd "C-g") #'neomoon-wisp-chat-close)
    (define-key m (kbd "C-c s") #'neomoon-wisp-chat-switch)
    (define-key m (kbd "<escape>") #'neomoon-wisp-chat-close)
    m))

(defcustom neomoon-wisp-chat-width 52 "Columns of the box." :type 'integer)
(defcustom neomoon-wisp-chat-min-lines 5 "Fewest lines of the box." :type 'integer)
(defcustom neomoon-wisp-chat-max-lines 18 "Most lines of the box; a longer reply scrolls." :type 'integer)

(define-derived-mode neomoon-wisp-chat-mode fundamental-mode "Wisp"
  "Mode of the wisp's chat box." (setq-local cursor-type 'bar truncate-lines nil))

(declare-function evil-local-mode "evil")
(declare-function evil-insert-state "evil-states")
(declare-function evil-local-set-key "evil-core")

(defun neomoon-wisp-chat--evil ()
  "In the box, with evil on: insert state, and the box's keys in every state."
  (when (bound-and-true-p evil-mode)
    (evil-local-mode 1)
    (dolist (state '(insert normal motion emacs))
      (dolist (k '(("RET" . neomoon-wisp-chat-send) ("<escape>" . neomoon-wisp-chat-close)
                   ("C-g" . neomoon-wisp-chat-close) ("S-<return>" . newline)
                   ("C-c s" . neomoon-wisp-chat-switch)))
        (evil-local-set-key state (kbd (car k)) (cdr k))))
    (evil-insert-state)))

(defun neomoon-wisp-chat--colour (name fallback)
  (or (and (fboundp 'neomoon-facelift-colour) (neomoon-facelift-colour name)) fallback))

(defun neomoon-wisp-chat--draw (reply &optional note work)
  "Redraw the reply area above the input line with REPLY.
Add a dim NOTE and, when WORK, a forward button."
  (let ((inhibit-read-only t) (input (buffer-substring-no-properties neomoon-wisp-chat--input (point-max))))
    (erase-buffer)
    (insert (propertize (or reply "Ask me anything.") 'face `(:foreground ,(neomoon-wisp-chat--colour 'text "#e8eaed"))) "\n")
    (when work
      (neomoon-button-insert "Send to the manager" 'primary
                             (lambda ()
                               (neomoon-wisp-chat-forward neomoon-wisp-chat--last neomoon-wisp-chat--wisp)
                               (neomoon-wisp-chat--draw "Sent." (format-message "$%.4f this session" neomoon-wisp-chat--cost))))
      (insert "\n"))
    (when note
      (insert (propertize (concat note "\n") 'face `(:foreground ,(neomoon-wisp-chat--colour 'dim "#a3a9b3") :height 0.85))))
    (insert (propertize "› " 'face `(:foreground ,(neomoon-wisp-chat--colour 'you "#ff9e4a")) 'rear-nonsticky t))
    (put-text-property (point-min) (point) 'read-only t)
    (setq neomoon-wisp-chat--input (copy-marker (point)))
    (insert input)
    (goto-char (point-max))
    (neomoon-wisp-chat--fit)))

(defun neomoon-wisp-chat-send ()
  "Send the input line."
  (interactive)
  (let ((text (string-trim (buffer-substring-no-properties neomoon-wisp-chat--input (point-max))))
        (buf (current-buffer)))
    (cond ((string-empty-p text))
          (neomoon-wisp-chat--busy (message "Still answering"))
          (t
           (setq neomoon-wisp-chat--last text neomoon-wisp-chat--busy t)
           (delete-region neomoon-wisp-chat--input (point-max))
           (neomoon-wisp-chat--draw "…" nil)
           (condition-case e
               (neomoon-wisp-chat-ask
                neomoon-wisp-chat--wisp text
                (lambda (so-far) (when (buffer-live-p buf)
                                   (with-current-buffer buf (neomoon-wisp-chat--draw (neomoon-wisp-chat-clean so-far)))))
                (lambda (answer problem cost)
                  (when (buffer-live-p buf)
                    (with-current-buffer buf
                      (setq neomoon-wisp-chat--busy nil)
                      (neomoon-wisp-chat--draw
                       (if problem (format "Could not answer: %s" problem) (neomoon-wisp-chat-clean answer))
                       (concat (when-let* (((not problem))
                                           (after (plist-get (neomoon-wisp-chat-persona neomoon-wisp-chat--wisp) :after)))
                                 (when-let* ((done (funcall after answer))) (concat done "\n")))
                               (format "$%.4f this call, $%.4f this session (estimate)" cost neomoon-wisp-chat--cost))
                       (and answer (not problem) (neomoon-wisp-chat-work-p answer)))))))
             (error (setq neomoon-wisp-chat--busy nil)
                    (neomoon-wisp-chat--draw (format "Could not ask: %s" (error-message-string e)))))))))

(defun neomoon-wisp-chat--place (frame anchor)
  "Move child FRAME beside ANCHOR (X . Y), wholly inside its parent."
  (let* ((parent (frame-parent frame))
         (w (frame-pixel-width frame)) (h (frame-pixel-height frame))
         (pw (frame-pixel-width parent)) (ph (frame-pixel-height parent))
         (x (if (<= (+ (car anchor) 24 w 8) pw) (+ (car anchor) 24) (- (car anchor) w 24)))
         (y (+ (cdr anchor) 24)))
    (set-frame-position frame (max 8 (min x (- pw w 8))) (max 8 (min y (- ph h 8))))))

(defun neomoon-wisp-chat--fit ()
  "Size the box to its text (up to the cap), keep it on screen, show the end."
  (when (and (frame-live-p neomoon-wisp-chat--frame)
             (eq (window-buffer (frame-root-window neomoon-wisp-chat--frame)) (current-buffer)))
    (let* ((win (frame-root-window neomoon-wisp-chat--frame))
           (lines (max neomoon-wisp-chat-min-lines
                       (min neomoon-wisp-chat-max-lines
                            (1+ (count-screen-lines (point-min) (point-max) nil win))))))
      (unless (= lines (frame-height neomoon-wisp-chat--frame))
        (set-frame-size neomoon-wisp-chat--frame neomoon-wisp-chat-width lines)
        (when neomoon-wisp-chat--anchor
          (neomoon-wisp-chat--place neomoon-wisp-chat--frame neomoon-wisp-chat--anchor)))
      (set-window-point win (point-max))
      (with-selected-window win (goto-char (point-max)) (recenter -1)))))

(defun neomoon-wisp-chat--outside-click ()
  "Close the box on a mouse click that lands outside it."
  (when (and (frame-live-p neomoon-wisp-chat--frame) (mouse-event-p last-input-event))
    (let ((win (posn-window (event-start last-input-event))))
      (unless (and (windowp win) (eq (window-frame win) neomoon-wisp-chat--frame))
        (neomoon-wisp-chat-close nil)))))

(defun neomoon-wisp-chat-close (&optional restore)
  "Close the box; unless RESTORE is nil give focus back to where it came from.
Interactively focus is always restored."
  (interactive '(t))
  (remove-hook 'pre-command-hook #'neomoon-wisp-chat--outside-click)
  (let ((frame neomoon-wisp-chat--frame) (from neomoon-wisp-chat--from))
    (setq neomoon-wisp-chat--frame nil neomoon-wisp-chat--from nil neomoon-wisp-chat--anchor nil)
    (when (frame-live-p frame) (delete-frame frame))
    (when (and restore (window-live-p from))
      (select-frame-set-input-focus (window-frame from))
      (select-window from))))

(defvar neomoon-wisp-chat--before-scribe nil "The agent the box showed before the Scribe.")

(defun neomoon-wisp-chat-switch ()
  "Switch this box between the Scribe and the agent it was opened for (C-c s)."
  (interactive)
  (require 'neomoon-scribe)
  (let ((id neomoon-wisp-chat--wisp))
    (neomoon-wisp-chat-open
     (if (equal id "scribe") (or neomoon-wisp-chat--before-scribe "manager")
       (setq neomoon-wisp-chat--before-scribe id) "scribe"))))

(defun neomoon-wisp-chat--origin (id)
  "Pixel position (X . Y) in the wisps' frame of wisp ID, where the box anchors."
  (let ((w (and (fboundp 'neomoon-wisp--find) (neomoon-wisp--find id))))
    (or (and w (plist-get w :to)) '(40 . 40))))

(defun neomoon-wisp-chat--last-reply (id)
  "The last answer kept in the history of ID, or nil."
  (cdr (seq-find (lambda (m) (equal (car m) "assistant"))
                 (reverse (alist-get id neomoon-wisp-chat--history nil nil #'equal)))))

(defun neomoon-wisp-chat--make-frame ()
  (make-frame `((parent-frame . ,(if (frame-live-p neomoon-wisp--frame) neomoon-wisp--frame (selected-frame)))
                (left . 8) (top . 8) (width . ,neomoon-wisp-chat-width) (height . ,neomoon-wisp-chat-min-lines)
                (minibuffer . nil) (undecorated . t) (no-other-frame . t) (internal-border-width . 10)
                (child-frame-border-width . 1) (alpha-background . 92) (menu-bar-lines . 0)
                (tool-bar-lines . 0) (tab-bar-lines . 0) (vertical-scroll-bars . nil)
                (background-color . ,(neomoon-wisp-chat--colour 'surf "#1f2228"))
                (border-color . ,(neomoon-wisp-chat--colour 'line "#2c3038"))
                ,@(neomoon-popup-parameters))))

(defun neomoon-wisp-chat-open (id)
  "Open the chat box beside the wisp ID, or focus it when it is open.
One box at a time: a box for another agent is closed first."
  (when (neomoon-wisp-chat-persona id)
    (if (and (frame-live-p neomoon-wisp-chat--frame)
             (equal id (buffer-local-value 'neomoon-wisp-chat--wisp
                                           (window-buffer (frame-root-window neomoon-wisp-chat--frame)))))
        (progn (select-frame-set-input-focus neomoon-wisp-chat--frame)
               (select-window (frame-root-window neomoon-wisp-chat--frame)))
      (let ((from (if (and neomoon-wisp-chat--frame (window-live-p neomoon-wisp-chat--from))
                      neomoon-wisp-chat--from
                    (selected-window)))
            (buf (get-buffer-create (format " *wisp-chat:%s*" id))))
        (neomoon-wisp-chat-close nil)
        (setq neomoon-wisp-chat--from from
              neomoon-wisp-chat--anchor (neomoon-wisp-chat--origin id))
        (with-current-buffer buf
          (neomoon-wisp-chat-mode)
          (setq neomoon-wisp-chat--wisp id neomoon-wisp-chat--busy nil)
          (let ((inhibit-read-only t)) (erase-buffer))
          (setq neomoon-wisp-chat--input (point-min-marker))
          (neomoon-wisp-chat--evil)
          (neomoon-wisp-chat--draw (neomoon-wisp-chat--last-reply id)
                                   (format "$%.4f this session" neomoon-wisp-chat--cost)))
        (setq neomoon-wisp-chat--frame (neomoon-wisp-chat--make-frame))
        (let ((win (frame-root-window neomoon-wisp-chat--frame)))
          (set-window-buffer win buf)
          (set-window-dedicated-p win t)
          (select-frame-set-input-focus neomoon-wisp-chat--frame)
          (select-window win)
          (with-current-buffer buf (neomoon-wisp-chat--fit)))
        (add-hook 'pre-command-hook #'neomoon-wisp-chat--outside-click)))))

(add-hook 'neomoon-wisp-talk-functions #'neomoon-wisp-chat-open)

;;;; Right-click anywhere an agent is named

(defvar claude-board-row-map)
(defvar claude-transcript-mode-map)
(declare-function neomoon-wisp-help-here "neomoon-wisp-help")

(defun neomoon-wisp-chat-talk (id)
  "Open the chat box with agent ID, or say there is none yet."
  (if (neomoon-wisp-chat-persona id)
      (neomoon-wisp-chat-open id)
    (message "No chat with %s yet" id)))

(defun neomoon-wisp-chat-board-row (event)
  "Right-click on a board row: talk to its agent.
Left-click stays plain point movement."
  (interactive "e")
  (mouse-set-point event)
  (let* ((task (and (fboundp 'claude-board--task-at-point) (claude-board--task-at-point)))
         (role (plist-get task :role)))
    (neomoon-wisp-chat-talk (if role (format "%s" role) (or (plist-get task :id) "agent")))))

(defun neomoon-wisp-chat-transcript (event)
  "Right-click in a transcript.
On an agent's name heading talk to the agent, else the help gesture."
  (interactive "e")
  (let* ((pos (posn-point (event-start event)))
         (face (and (integerp pos) (<= (point-min) pos) (< pos (point-max))
                    (get-text-property pos 'face))))
    (if (and face (memq 'claude-transcript-claude-name (ensure-list face)))
        (neomoon-wisp-chat-talk "manager")
      (when (fboundp 'neomoon-wisp-help-here) (neomoon-wisp-help-here event)))))

(with-eval-after-load 'claude-board
  (define-key claude-board-row-map [down-mouse-3] #'neomoon-wisp-chat-board-row)
  (define-key claude-board-row-map [mouse-3] #'ignore))
(with-eval-after-load 'claude-transcript
  (define-key claude-transcript-mode-map [down-mouse-3] #'neomoon-wisp-chat-transcript)
  (define-key claude-transcript-mode-map [mouse-3] #'ignore))

(provide 'neomoon-wisp-chat)
;;; neomoon-wisp-chat.el ends here
