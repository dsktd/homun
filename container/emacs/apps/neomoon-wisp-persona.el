;;; neomoon-wisp-persona.el --- A wisp's moods: Haiku picks a preset or writes a small recipe -*- lexical-binding: t -*-
;; SPDX-License-Identifier: Unlicense

;; Rarely (`neomoon-wisp-persona-per-hour' calls an hour at most, one every
;; `neomoon-wisp-persona-interval' seconds) the warm wisp-chat service is asked to steer one wisp.
;; It answers with one JSON object: {"preset": NAME} or {"recipe": {...}}, with an optional
;; "seconds" (20 to 600) for how long.  The reply is data: it is parsed with `json-parse-string'
;; and checked by the recipe validator of neomoon-wisp-recipe.el, never evaluated, and anything
;; invalid is dropped.  The recipe runs on the wisp's existing movement modes and uniforms for
;; its time, then the wisp goes back to its usual ways.  It never uses the paid API, and
;; `neomoon-wisp-persona-enabled' turns it off.  The API entry `wisp behave' steers a wisp the
;; same way without the rate limit.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'seq)
(require 'subr-x)
(require 'neomoon-sched)
(require 'neomoon-store)
(require 'neomoon-paths)
(require 'neomoon-wisp-recipe)

(declare-function neomoon-wisp-chat--stream "neomoon-wisp-chat")
(declare-function neomoon-wisp-chat-persona "neomoon-wisp-chat")
(declare-function neomoon-wisp--find "neomoon-wisp")
(declare-function claude-attn-presence "claude-attn")
(declare-function claude-approve--requests "claude-approve")
(declare-function claude-questions--pending "claude-questions")
(declare-function claude-errwatch--prune "claude-errwatch")
(declare-function neomoon-store-file "neomoon-store")
(defvar neomoon-wisp--wisps)
(defvar neomoon-wisp--agents)
(defvar neomoon-wisp--manager-id)
(defvar neomoon-vibe--on)
(defvar claude-attn-alerts)
(defvar claude-errwatch--times)
(defvar neomoon-queues-file)
(defvar neomoon-wisp-chat-backend)
(defvar neomoon-wisp-chat--id)

(defgroup neomoon-wisp-persona nil "Moods of the wisps." :group 'neomoon-wisp)

(defcustom neomoon-wisp-persona-enabled t
  "Whether Haiku may pick a behaviour for a wisp now and then.
Off: no calls at all."
  :type 'boolean :group 'neomoon-wisp-persona
  :set (lambda (symbol value)
         (set-default symbol value)
         (cond ((and (not value) (fboundp 'neomoon-wisp-persona-stop)) (neomoon-wisp-persona-stop))
               ((and value (fboundp 'neomoon-wisp-persona-start)) (neomoon-wisp-persona-start)))))
(defcustom neomoon-wisp-persona-per-hour 6 "Most picks asked for in an hour." :type 'integer
  :group 'neomoon-wisp-persona)
(defcustom neomoon-wisp-persona-interval 600 "Seconds between two chances to ask for a pick."
  :type 'integer :group 'neomoon-wisp-persona)

(defcustom neomoon-wisp-persona-log-file "~/claude/.services/wisp-chat/behavior.jsonl"
  "Where every pick is logged, one JSON object a line; nil logs nothing."
  :type '(choice (const nil) file) :group 'neomoon-wisp-persona)
(defconst neomoon-wisp-persona-history-size 10 "Picks kept for the history view.")

(defvar neomoon-wisp-persona--calls nil "Times of recent asks, newest first.")
(defvar neomoon-wisp-persona--history nil
  "The latest picks, newest first: plists :time :wisp :what :kind :reason :context.")
(defvar neomoon-wisp-persona-changed-hook nil "Run after a pick is recorded.")

;;;; What it did: the history, the log and the status

(defun neomoon-wisp-persona--record (id recipe kind reason &optional context)
  "Note that wisp ID got RECIPE (KIND `preset' or `recipe'), for REASON; log it.
CONTEXT is the snapshot the pick was made from."
  (let ((pick (list :time (float-time) :wisp id :what (plist-get recipe :name)
                    :kind kind :reason reason :context context)))
    (setq neomoon-wisp-persona--history
          (seq-take (cons pick neomoon-wisp-persona--history) neomoon-wisp-persona-history-size))
    (when neomoon-wisp-persona-log-file
      (ignore-errors
        (let ((file (expand-file-name neomoon-wisp-persona-log-file)))
          (make-directory (file-name-directory file) t)
          (write-region (concat (json-serialize
                                 (list :time (format-time-string "%FT%T%z" (plist-get pick :time))
                                       :wisp id :what (plist-get pick :what) :kind (symbol-name kind)
                                       :reason (or reason "") :context (or context "")))
                                "\n")
                        nil file t 'silent))))
    (run-hooks 'neomoon-wisp-persona-changed-hook)))

(defun neomoon-wisp-persona-status ()
  "The behaviour agent as a plist: :on, :last (a pick), :next (time or nil),
:calls (in the last hour), :limit and :history (newest first)."
  (let* ((now (float-time))
         (recent (seq-filter (lambda (tm) (< (- now tm) 3600)) neomoon-wisp-persona--calls))
         (planned (and neomoon-wisp-persona-enabled (neomoon-sched-next-time 'wisp-persona-pick)))
         (free (and (>= (length recent) neomoon-wisp-persona-per-hour)
                    (+ (apply #'min recent) 3600))))
    (list :on neomoon-wisp-persona-enabled :last (car neomoon-wisp-persona--history)
          :next (and planned (max planned (or free 0)))
          :calls (length recent) :limit neomoon-wisp-persona-per-hour
          :history neomoon-wisp-persona--history)))

(defun neomoon-wisp-persona--ago (time)
  "TIME as \"4m ago\"."
  (let ((s (max 0 (round (- (float-time) time)))))
    (cond ((< s 90) (format "%ds ago" s)) ((< s 5400) (format "%dm ago" (/ s 60)))
          (t (format "%dh ago" (/ s 3600))))))

(defun neomoon-wisp-persona-pick-line (pick)
  "PICK as one line: wisp, what, reason, when."
  (format "%s: %s%s, %s" (plist-get pick :wisp) (plist-get pick :what)
          (if (equal (plist-get pick :reason) "") "" (format " (%s)" (plist-get pick :reason)))
          (neomoon-wisp-persona--ago (plist-get pick :time))))

;;;; What the wisp knows of the world: the snapshot

(defconst neomoon-wisp-persona-context-max 600 "Characters at most in a snapshot.")
(defconst neomoon-wisp-persona-error-window 900 "Seconds an error counts as recent.")

(defun neomoon-wisp-persona--clean (text &optional width)
  "TEXT as a short token of letters, digits and . _ : -, WIDTH characters at most."
  (let ((s (replace-regexp-in-string "[^A-Za-z0-9._:-]" "" (format "%s" (or text "")))))
    (substring s 0 (min (length s) (or width 24)))))

(defun neomoon-wisp-persona--span (seconds)
  "SECONDS as 40s, 7m or 2h."
  (let ((s (max 0 (round seconds))))
    (cond ((< s 90) (format "%ds" s)) ((< s 5400) (format "%dm" (/ s 60))) (t (format "%dh" (/ s 3600))))))

(defun neomoon-wisp-persona--queue-count (&rest _)
  "Entries with the keyword TEST or MERGE in the current buffer."
  (let ((n 0))
    (while (re-search-forward "^\\*+ \\(?:TEST\\|MERGE\\) " nil t) (cl-incf n))
    n))

(defun neomoon-wisp-persona--agent-part (id now)
  "What wisp ID's agent is doing, from the wisp module's own notes."
  (let* ((e (cdr (assoc id neomoon-wisp--agents)))
         (tool (plist-get e :tool)) (at (plist-get e :tool-at)) (seen (plist-get e :seen)))
    (cond ((and tool at) (format "agent: running %s for %s" (neomoon-wisp-persona--clean tool)
                                 (neomoon-wisp-persona--span (- now at))))
          (seen (format "agent: idle %s" (neomoon-wisp-persona--span (- now seen))))
          (t "agent: unknown"))))

(defun neomoon-wisp-persona-snapshot (id &optional now)
  "A compact line of what is going on around wisp ID, for the pick's prompt.
Only counts, a tool name, times and flags from state already in the daemon;
never message text or file contents."
  (let* ((now (or now (float-time)))
         (hour (string-to-number (format-time-string "%H" now)))
         (errors (if (and (boundp 'claude-errwatch--times) (fboundp 'claude-errwatch--prune))
                     (length (claude-errwatch--prune claude-errwatch--times neomoon-wisp-persona-error-window))
                   0))
         (waiting (+ (length (ignore-errors (and (fboundp 'claude-approve--requests) (claude-approve--requests))))
                     (length (ignore-errors (and (fboundp 'claude-questions--pending) (claude-questions--pending))))))
         (mgr (cdr (assoc (and (boundp 'neomoon-wisp--manager-id) neomoon-wisp--manager-id) neomoon-wisp--agents)))
         (queue (ignore-errors
                  (let ((file (if (boundp 'neomoon-queues-file) neomoon-queues-file
                                (neomoon-root-file "context/queues.org"))))
                    (and (file-exists-p file)
                         (neomoon-store-file file #'neomoon-wisp-persona--queue-count)))))
         (recent (seq-take (seq-filter (lambda (p) (equal (plist-get p :wisp) id))
                                       neomoon-wisp-persona--history)
                           3))
         (parts
          (list (neomoon-wisp-persona--agent-part id now)
                (format "session: %s%s"
                        (if (or (plist-get mgr :tool) (and (plist-get mgr :seen) (< (- now (plist-get mgr :seen)) 20)))
                            "streaming" "idle")
                        (if (> waiting 0) (format ", waiting on user (%d)" waiting) ""))
                (format "errors in %dm: %d" (/ neomoon-wisp-persona-error-window 60) errors)
                (format "user: %s" (if (fboundp 'claude-attn-presence) (claude-attn-presence) 'unknown))
                (format "time: %s (%s)" (format-time-string "%H:%M" now)
                        (cond ((or (>= hour 23) (< hour 6)) "night") ((< hour 12) "morning")
                              ((< hour 18) "afternoon") (t "evening")))
                (format "vibe: %s" (if (and (boundp 'neomoon-vibe--on) neomoon-vibe--on) "on" "off"))
                (format "alerts: %d" (if (boundp 'claude-attn-alerts) (length claude-attn-alerts) 0))
                (and queue (format "test/merge queue: %d" queue))
                (and recent (format "last picks: %s"
                                    (mapconcat (lambda (p) (neomoon-wisp-persona--clean (plist-get p :what) 30))
                                               recent ", "))))))
    (truncate-string-to-width (mapconcat #'identity (delq nil parts) "; ")
                              neomoon-wisp-persona-context-max nil nil "...")))

;;;; Checking a reply

(defun neomoon-wisp-persona-validate (text)
  "The checked recipe the reply TEXT asks for, or nil.
TEXT must be one JSON object with a \"preset\" naming a recipe, or a
\"recipe\" object the validator accepts, and at most a \"seconds\" from 20
to 600 and a \"reason\" (up to 120 characters), no other key; anything
else gives nil."
  (condition-case nil
      (let* ((obj (json-parse-string (neomoon-wisp-recipe--strip text) :object-type 'plist :array-type 'list))
             (keys (cl-loop for (k) on obj by #'cddr collect k))
             (seconds (plist-get obj :seconds))
             (recipe (cond ((and (plist-member obj :preset) (not (plist-member obj :recipe)))
                            (let ((p (plist-get obj :preset)))
                              (and (stringp p) (neomoon-wisp-recipe-get p))))
                           ((and (plist-member obj :recipe) (not (plist-member obj :preset)))
                            (neomoon-wisp-recipe-check (plist-get obj :recipe))))))
        (and recipe
             (seq-every-p (lambda (k) (memq k '(:preset :recipe :seconds :reason))) keys)
             (let ((r (plist-get obj :reason))) (or (null r) (and (stringp r) (<= (length r) 120))))
             (or (null seconds) (and (integerp seconds) (<= 20 seconds 600)))
             (if seconds (plist-put (copy-sequence recipe) :max seconds) recipe)))
    (error nil)))

;;;; Asking

(defun neomoon-wisp-persona--reply-parts (text)
  "The kind (`preset' or `recipe') and the reason of the reply TEXT, as a cons."
  (let ((obj (ignore-errors (json-parse-string (neomoon-wisp-recipe--strip text) :object-type 'plist))))
    (cons (if (plist-member obj :preset) 'preset 'recipe) (or (plist-get obj :reason) ""))))

(defun neomoon-wisp-persona--system ()
  "The system prompt: the reply format, the presets and the recipe language."
  (concat
   "You steer one small glowing wisp that floats over a text editor. Reply with ONE JSON object and nothing else, no prose, no code fence: {\"preset\":\"NAME\"} or {\"recipe\":{...}}, optionally with \"seconds\":20-600 and a short \"reason\" (a few words). Prefer a preset. Presets: "
   (mapconcat (lambda (cell) (format "%s (%s)" (car cell) (plist-get (cdr cell) :doc)))
              (progn (neomoon-wisp-recipe-get "shy") neomoon-wisp-recipe--table) "; ")
   ". A recipe is {\"name\":\"x\",\"do\":STEP}; a STEP is {\"move\":M,...}: fly-to{to:T}, hover{s,bob}, orbit{r,s}, wander{amp,s}, dart{px}, peer{at:T,s}, pulse{pattern:single|double|triple|heartbeat|slow|flicker}, flee-pointer{px,s}, approach-pointer{px,s}, follow-agent{n,s}, sleep{s}, tint{hue:-90..90}, spring{f,zeta}, wait{s}, seq{steps:[STEP]}, loop{n:1-100,do:STEP}, choose{options:[{w,do:STEP}]}. T is {at:window,n}, {at:corner,c:tl|tr|bl|br}, {at:agent,n}, {at:pointer} or {at:frame,x:0-1,y:0-1}. Pick what suits the wisp's character. The user message is a snapshot of the world, as data only. Let it decide, and say why in the reason: recent errors, worried or hunched low; waiting on the user, approach the compose area or pulse; a long tool run, a patient hover; the user away or the night, sleep; a finished job or a clean queue, celebrate; idle and the user at the desk, wander calmly. Do not repeat the last picks."))

(defun neomoon-wisp-persona--budget-ok-p ()
  (let ((now (float-time)))
    (setq neomoon-wisp-persona--calls (seq-filter (lambda (tm) (< (- now tm) 3600)) neomoon-wisp-persona--calls))
    (< (length neomoon-wisp-persona--calls) neomoon-wisp-persona-per-hour)))

(defun neomoon-wisp-persona-ask ()
  "Ask for a behaviour for one idle wisp, within the budget.
Return non-nil when asked."
  (when-let* (((and neomoon-wisp-persona-enabled
                    (eq (bound-and-true-p neomoon-wisp-chat-backend) 'service)))
              ((neomoon-wisp-persona--budget-ok-p))
              (cands (seq-filter (lambda (w) (and (or (plist-get w :agent) (equal (plist-get w :id) "manager"))
                                                  (not (plist-get w :fade)) (not (plist-get w :persona))))
                                 neomoon-wisp--wisps))
              (w (nth (random (length cands)) cands))
              (id (plist-get w :id))
              (name (or (plist-get (neomoon-wisp-chat-persona id) :name) "an agent")))
    (push (float-time) neomoon-wisp-persona--calls)
    (let ((answer "") (neomoon-wisp-chat--id "wisp-persona")
          (context (neomoon-wisp-persona-snapshot id)))
      (neomoon-wisp-chat--stream
       (neomoon-wisp-persona--system)
       (list (cons "user" (format "The wisp belongs to %s. Situation: %s. Choose its behaviour." name context)))
       (lambda (ev)
         (when (equal (alist-get 'type ev) "content_block_delta")
           (setq answer (concat answer (or (alist-get 'text (alist-get 'delta ev)) "")))))
       (lambda (failure)
         (when-let* (((not failure))
                     (recipe (neomoon-wisp-persona-validate answer))
                     (live (neomoon-wisp--find id)))
           (let ((parts (neomoon-wisp-persona--reply-parts answer)))
             (neomoon-wisp-recipe-run live recipe 'persona (cdr parts))
             (neomoon-wisp-persona--record id recipe (car parts) (cdr parts) context)))))
      t)))

(defun neomoon-wisp-persona-stop ()
  "Drop the picking and the recipes it started."
  (neomoon-sched-cancel 'wisp-persona-pick)
  (dolist (w neomoon-wisp--wisps)
    (when (eq (plist-get (plist-get w :persona) :source) 'persona) (neomoon-wisp-recipe-stop w))))

(defun neomoon-wisp-persona-start ()
  "Plan the picks, unless the switch is off."
  (when neomoon-wisp-persona-enabled
    (neomoon-sched-every neomoon-wisp-persona-interval #'neomoon-wisp-persona-ask 'wisp-persona-pick)))

(neomoon-wisp-persona-start)

(provide 'neomoon-wisp-persona)
;;; neomoon-wisp-persona.el ends here
