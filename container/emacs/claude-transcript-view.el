;;; claude-transcript-view.el --- The transcript as keyed nodes on neomoon-view -*- coding: utf-8; lexical-binding: t -*-

;; SPDX-License-Identifier: Unlicense

;;; Commentary:

;; The node engine of the transcript, its only one.  The model
;; (claude-transcript-model.el) turns the entries into nodes; this file draws them with
;; `neomoon-view': one printer per node kind, a static render, an append that enters only the new
;; nodes, a redraw of the node whose signature changed, trim, follow and load-earlier.
;;
;; A fold is a table of node key -> open or closed, kept by this buffer and never by the text: a
;; closed node prints its heading only, no invisible text.  A closed turn (a prompt) also leaves
;; out the nodes of its turn.  The default is closed for tools, thinking and notes.

;;; Code:

(require 'cl-lib)
(require 'neomoon-apps)
(require 'neomoon-view)
(require 'seq)
(require 'subr-x)
(require 'claude-transcript)
(require 'claude-transcript-model)
(require 'claude-transcript-tail)
(require 'claude-transcript-viewport)
(require 'neomoon-unread)

(defvar claude-transcript-fade-inhibit)
(defvar claude-transcript--code-memo)
(declare-function claude-transcript--plan-start-watch "claude-transcript")
(declare-function claude-transcript-widget-version "claude-transcript-widgets")
(declare-function claude-transcript--logged-item "claude-transcript")
(declare-function claude-transcript--item-state "claude-transcript")
(declare-function neomoon-remote-history-button "claude-remote")

(defvar claude-transcript-view--model nil "The model of the entries drawn.")
(defvar claude-transcript-view--folds nil "Hash of node key to `open' or `closed'.")
(defvar claude-transcript-view--more nil "Non-nil when turns before the first one exist.")
(defvar claude-transcript-view--runs nil
  "Hash of tool node key to (ROLE OPEN SUMMARY) for the calls of a settled run.")
(dolist (var '(claude-transcript-view--model claude-transcript-view--folds claude-transcript-view--more
               claude-transcript-view--runs))
  (make-variable-buffer-local var))

(defvar claude-transcript--widget-versions)
(defvar claude-transcript--widget-message)
(defvar claude-transcript--widget-refs)
(defvar claude-transcript--widget-blocks)
(defvar claude-transcript--widget-lines)
(defvar claude-transcript--own-message)
(defvar claude-transcript--full)
(defvar claude-transcript--mode-line-process)
(declare-function claude-transcript--filter-substring "claude-transcript-widgets")
(declare-function claude-transcript--source-only "claude-transcript-widgets")
(declare-function claude-compose-seen "claude-compose")
(declare-function neomoon-layout-tail "neomoon-layout")

;;;; Folds

(defun claude-transcript-view--bodyless-p (node)
  "Non-nil when NODE has nothing but a heading."
  (and (eq (claude-transcript-node-kind node) 'note)
       (let ((d (claude-transcript-node-data node)))
         (or (eq (plist-get d :kind) 'noop)
             (and (eq (plist-get d :kind) 'finish)
                  (not (string-search "<agent-message" (or (plist-get d :text) ""))))))))

(defun claude-transcript-view--open-p (node)
  "Whether NODE shows its body: the fold table, else the default of its kind."
  (pcase (gethash (claude-transcript-node-key node) claude-transcript-view--folds)
    ('open t)
    ('closed nil)
    (_ (or (not (memq (claude-transcript-node-kind node) '(think tool note)))
           (claude-transcript-view--bodyless-p node)))))

;;;; Tool blocks

(defcustom neomoon-transcript-tools 'summary
  "Which tool calls the transcript shows.
`summary': a row each, the run before a reply folded into one row; `running':
only while they run (a failed one stays as a row); `all'; `none'.  The Activity
box keeps the full history."
  :type '(choice (const summary) (const running) (const all) (const none)) :group 'claude)

(defcustom claude-transcript-view-tool-stale 1800
  "Seconds after which a call with no result no longer counts as running
unless the session is live and its turn is open."
  :type 'number :group 'claude)

(defcustom claude-transcript-view-agent-stale 7200
  "Seconds after which a background Agent call whose finish note never came,
with later turns in the conversation, counts as interrupted."
  :type 'number :group 'claude)

(defvar claude-transcript-view-live-function
  (lambda ()
    (and (fboundp 'claude-compose--main-file-p)
         (claude-compose--main-file-p claude-transcript--file)
         (bound-and-true-p claude-compose--session)
         (claude-transcript-model-working claude-compose--session)
         t))
  "Called with no arguments: non-nil when this transcript is a live session
with its turn still open.")

(defun claude-transcript-view-tool-state (data)
  "The state of the tool node DATA: `running', `failed', `interrupted' or `done'.
A call with no result runs only while nothing came after it and it is recent
(`claude-transcript-view-tool-stale') or the session is live with an open turn.
A background Agent runs until its finish note, unless later turns passed it by
more than `claude-transcript-view-agent-stale'."
  (let* ((result (plist-get data :result))
         (time (plist-get data :time))
         (age (if time (- (float-time) time) 0))
         (later (plist-get data :later)))
    (cond ((alist-get 'is_error result) 'failed)
          ((not result)
           (if (and (not later)
                    (or (< age claude-transcript-view-tool-stale)
                        (funcall claude-transcript-view-live-function)))
               'running
             'interrupted))
          ((and (equal (plist-get data :name) "Agent") (not (plist-get data :finish))
                (string-prefix-p "Async agent launched"
                                 (claude-transcript--text-of (alist-get 'content result))))
           (if (and later (> age claude-transcript-view-agent-stale)) 'interrupted 'running))
          (t 'done))))

(defun claude-transcript-view-tool-shown (data)
  "How the tool node DATA shows: nil hidden, `row' its closed row, t as folded."
  (pcase (cons neomoon-transcript-tools (claude-transcript-view-tool-state data))
    (`(,(or 'all 'summary) . interrupted) 'row)
    (`(,(or 'all 'summary) . ,_) t)
    ('(running . running) t)
    ('(running . failed) 'row)))

;;;; Runs of tool rows
;;
;; With `summary', the tool rows before a reply of their turn are a run.  From two calls on, the
;; reply folds the run into one row, drawn by its first call; its fold is (run FIRST-KEY).

(defun claude-transcript-view--run-summary (calls)
  "The summary row text of the tool nodes CALLS."
  (let (counts)
    (dolist (node calls)
      (cl-incf (alist-get (car (last (split-string (or (plist-get (claude-transcript-node-data node) :name) "tool") "__")))
                          counts 0 nil #'equal)))
    (format "%d commands: %s" (length calls)
            (mapconcat (lambda (c) (format "%d %s" (cdr c) (car c))) (reverse counts) ", "))))

(defun claude-transcript-view--runs-refresh ()
  "Work out the runs again; return the keys of tool nodes whose run changed."
  (let ((old claude-transcript-view--runs) (new (make-hash-table :test #'equal)) run changed)
    (when (eq neomoon-transcript-tools 'summary)
      (dolist (node (claude-transcript-model-node-list claude-transcript-view--model))
        (let ((d (claude-transcript-node-data node)))
          (pcase (claude-transcript-node-kind node)
            ('prompt (setq run nil))
            ('tool (when (claude-transcript-view-tool-shown d) (push node run)))
            ('text (when (and (cdr run) (not (string-blank-p (or (plist-get d :text) ""))))
                     (let* ((calls (nreverse run))
                            (open (eq 'open (gethash (list 'run (claude-transcript-node-key (car calls)))
                                                     claude-transcript-view--folds))))
                       (puthash (claude-transcript-node-key (car calls))
                                (list 'head open (claude-transcript-view--run-summary calls)) new)
                       (dolist (n (cdr calls))
                         (puthash (claude-transcript-node-key n) (list 'member open) new))))
                   (unless (string-blank-p (or (plist-get d :text) "")) (setq run nil)))))))
    (dolist (table (list old new))
      (when table
        (maphash (lambda (key _) (unless (equal (and old (gethash key old)) (gethash key new))
                                   (cl-pushnew key changed :test #'equal)))
                 table)))
    (setq claude-transcript-view--runs new)
    changed))

(defun claude-transcript-view--run-head-p (node)
  "Non-nil when NODE draws the summary row of a run."
  (eq (car (and claude-transcript-view--runs
                (gethash (claude-transcript-node-key node) claude-transcript-view--runs)))
      'head))

(defun claude-transcript-view--run-toggle (node)
  "Open or close the run NODE heads; non-nil when it heads one."
  (when (claude-transcript-view--run-head-p node)
    (let ((key (list 'run (claude-transcript-node-key node))))
      (puthash key (if (eq (gethash key claude-transcript-view--folds) 'open) 'closed 'open)
               claude-transcript-view--folds))
    (mapc #'claude-transcript-view-redraw (claude-transcript-view--runs-refresh))
    t))

;;;; Node list

(defun claude-transcript-view--extra (node)
  "What NODE is drawn from besides the model: widget answers, its outbox tick."
  (let ((d (claude-transcript-node-data node)))
    (pcase (claude-transcript-node-kind node)
      ('text (list (claude-transcript-widget-version (cadr (claude-transcript-node-key node)))
                   (neomoon-apps-first 'live-texts (or (plist-get d :text) ""))))
      ('prompt (and (not (plist-get d :command)) (bound-and-true-p claude-compose--outbox)
                    (when-let* ((m (claude-transcript--logged-item (plist-get d :text))))
                      (claude-transcript--item-state m)))))))

(defvar-local neomoon-transcript-view--unread-drawn nil
  "The uuid of the reply above which the unread divider was last drawn, or nil.")

(defun neomoon-transcript-view--first-text-key (uuid)
  "The key of the first text node of the entry UUID in the model, or nil."
  (seq-some (lambda (i)
              (let ((key (list 'text uuid i)))
                (and (claude-transcript-model-node claude-transcript-view--model key) key)))
            (number-sequence 0 9)))

(defun neomoon-transcript-view--unread-p (key)
  "Whether the unread divider goes above the node KEY."
  (and (eq (car-safe key) 'text) claude-transcript--file
       (let ((uuid (neomoon-unread-divider claude-transcript--file)))
         (and uuid (equal (cadr key) uuid)
              (equal key (neomoon-transcript-view--first-text-key uuid))))))

(defun neomoon-transcript-view--unread-changed (file)
  "Draw the divider of the transcripts of FILE again where it moved or went."
  (dolist (buffer (buffer-list))
    (when (and (local-variable-p 'claude-transcript--file buffer)
               (equal (buffer-local-value 'claude-transcript--file buffer) file))
      (with-current-buffer buffer
        (when claude-transcript-view--model
          (let ((old neomoon-transcript-view--unread-drawn)
                (new (neomoon-unread-divider file)))
            (setq neomoon-transcript-view--unread-drawn new)
            (dolist (uuid (delq nil (delete-dups (list old new))))
              (when-let* ((key (neomoon-transcript-view--first-text-key uuid)))
                (claude-transcript-view-redraw key)))))))))

(add-hook 'neomoon-unread-changed-functions #'neomoon-transcript-view--unread-changed)

(defun neomoon-transcript-goto-unread ()
  "Go to the first reply that arrived while the transcript was out of sight."
  (interactive)
  (let* ((uuid (and claude-transcript--file (neomoon-unread-divider claude-transcript--file)))
         (key (and uuid claude-transcript-view--model (neomoon-transcript-view--first-text-key uuid)))
         (region (and key (neomoon-view-region key))))
    (unless region (user-error "Nothing unread"))
    (goto-char (car region))
    (when (search-forward "── unread ──" (cdr region) t) (beginning-of-line))
    (dolist (window (get-buffer-window-list nil nil t))
      (set-window-point window (point)))))

(defun claude-transcript-view--entry (node seen)
  "The neomoon-view node (KEY SIGNATURE DATA) of model NODE.
SEEN is non-nil when a prompt was drawn before it."
  (let* ((d (claude-transcript-node-data node))
         (open (claude-transcript-view--open-p node))
         (pad (if (eq (claude-transcript-node-kind node) 'prompt)
                  (and (plist-get d :named-p) (not (plist-get d :command)) seen)
                (plist-get d :pad-p)))
         (key (claude-transcript-node-key node))
         (unread (and (neomoon-transcript-view--unread-p key) t))
         (run (and claude-transcript-view--runs (eq (car-safe key) 'tool)
                   (gethash key claude-transcript-view--runs))))
    (when unread (setq neomoon-transcript-view--unread-drawn (cadr key)))
    (list key
          (list (claude-transcript-node-signature node) open pad claude-transcript--speaker
                (claude-transcript-view--extra node)
                (and (eq (car-safe key) 'tool) (member (cadr key) claude-transcript--full) t)
                (and (eq (car-safe key) 'tool) (cons (claude-transcript-view-tool-shown d) (claude-transcript-view-tool-state d)))
                run unread)
          (list :node node :open open :pad pad :unread unread :run run))))

(defun claude-transcript-view--seen-p (node)
  "Whether a prompt comes before NODE in the model."
  (let ((model claude-transcript-view--model))
    (seq-some (lambda (n) (eq (claude-transcript-node-kind n) 'prompt))
              (cdr (memq node (claude-transcript-model-nodes model))))))

(defun claude-transcript-view--hidden-p (node)
  "Whether the turn of NODE is closed."
  (when-let* ((parent (claude-transcript-node-parent node))
              (prompt (claude-transcript-model-node claude-transcript-view--model parent)))
    (not (claude-transcript-view--open-p prompt))))

(defun claude-transcript-view--head ()
  "The node of the heading."
  (list 'head (list claude-transcript--file claude-transcript-view--more)
        (list :head (cons claude-transcript--file claude-transcript-view--more))))

(defun claude-transcript-view--list ()
  "The neomoon-view nodes of the buffer: the heading, then the model's nodes.
Only the nodes near a window are drawn; the others are placeholders
\(claude-transcript-viewport.el)."
  (let (pairs seen hidden)
    (claude-transcript-view--runs-refresh)
    (dolist (node (claude-transcript-model-node-list claude-transcript-view--model))
      (if (eq (claude-transcript-node-kind node) 'prompt)
          (progn (setq hidden (not (claude-transcript-view--open-p node)))
                 (push (cons node seen) pairs)
                 (setq seen t))
        (unless hidden (push (cons node seen) pairs))))
    (nconc (list (claude-transcript-view--head))
           (claude-transcript-viewport-shape (nreverse pairs) #'claude-transcript-view--entry)
           (claude-transcript-tail-nodes))))

;;;; Printers

(defun claude-transcript-view--heading (string)
  "Insert the heading STRING as a line."
  (insert string)
  (unless (string-suffix-p "\n" string) (insert "\n")))

(defun claude-transcript-view--body (string kind)
  "Insert the body STRING with the bar of KIND."
  (claude-transcript--decorating kind
    (insert string)
    (unless (string-suffix-p "\n" string) (insert "\n"))))

(defvar claude-transcript-view--split nil
  "Non-nil while a streaming reply is drawn: the rest of the message is drawn in
two parts, so a later delta redraws only the last one.  The message leaves the
span of the last part here (`claude-transcript-view--draw-rest').")

(defun claude-transcript-view--closed-p (text)
  "Non-nil when no code fence of TEXT is left open at its end."
  (let ((start 0))
    (while (string-match claude-transcript--fence-regexp text start)
      (setq start (match-end 0)))
    (not (string-match-p "^[ \t]*```" (substring text start)))))

(defun claude-transcript-view--boundary (text)
  "The index in TEXT after a blank line where drawing may restart, or 0.
Nothing drawn before it depends on what follows: no fence, table or paragraph
reaches across it."
  (let ((i (- (length text) 2)) (tries 6) (found nil))
    (while (and (>= i 1) (> tries 0) (not found))
      (when (and (eq (aref text i) ?\n) (eq (aref text (1+ i)) ?\n))
        (if (claude-transcript-view--closed-p (substring text 0 (+ i 2)))
            (setq found (+ i 2))
          (cl-decf tries)))
      (cl-decf i))
    (or found 0)))

(defun claude-transcript-view--draw-rest (rest from)
  "Insert REST from index FROM, drawn in two parts split at a boundary.
Return the span of the last part: (:offset INDEX :start MARKER :end MARKER
:blocks N :lines N), the widget counters as they stand where it starts."
  (let* ((tail (substring rest from)) (b (claude-transcript-view--boundary tail)))
    (unless (zerop b) (insert (claude-transcript--fmt-markdown (substring tail 0 b))))
    (let ((span (list :offset (+ from b) :start (copy-marker (point))
                      :blocks claude-transcript--widget-blocks :lines claude-transcript--widget-lines)))
      (insert (claude-transcript--fmt-markdown (substring tail b)))
      (plist-put span :end (copy-marker (point))))))

(defun claude-transcript-view--rest-of (text)
  "The rest of TEXT after its first line, as `--message' draws it, or nil."
  (let ((lines (split-string (string-trim (claude-transcript-tail-strip text)) "\n")))
    (and (cdr lines) (string-join (cdr lines) "\n"))))

(defun claude-transcript-view--message (name face header time text open first-face mark named)
  "Insert the TEXT of a message, under a name row when NAMED.
The body follows only when OPEN.  Rest as `claude-transcript--insert-message'."
  (let* ((claude-transcript--widget-refs (and claude-transcript--widget-message
                                              (claude-transcript--link-refs text)))
         (claude-transcript--widget-blocks 0)
         (claude-transcript--widget-lines 0)
         (claude-transcript--own-message t)
         (start (point))
         (lines (split-string (string-trim text) "\n"))
         (first (let ((md (claude-transcript--fmt-markdown (claude-transcript--fmt-line (car lines) most-positive-fixnum))))
                  (when first-face (add-face-text-property 0 (length md) first-face t md)) md))
         (fenced (or (string-prefix-p "```" (car lines)) (eq 0 (string-match claude-transcript--table-regexp (string-trim text)))))
         (followed (and (not named) (not fenced))))
    (if followed
        (claude-transcript-view--heading
         (concat first (if mark (claude-transcript--after-name mark) "")))
      (claude-transcript-view--heading
       (claude-transcript--row
        (concat (let ((label (copy-sequence name)))
                  (add-face-text-property 0 (length label) face t label)
                  label)
                (claude-transcript--after-name (if mark (concat time " " mark) time))
                "\n")
        header)))
    (when open
      (unless followed
        (insert (if fenced (claude-transcript--fmt-markdown (string-join lines "\n")) first) "\n"))
      (when (and (cdr lines) (not (and (not followed) fenced)))
        (if claude-transcript-view--split
            (setq claude-transcript-view--split
                  (claude-transcript-view--draw-rest (string-join (cdr lines) "\n") 0))
          (insert (claude-transcript--fmt-markdown (string-join (cdr lines) "\n"))))
        (insert "\n")))
    (put-text-property start (1+ start) 'claude-transcript-author
                       (cons (substring-no-properties name) (not followed)))
    (when (and open claude-transcript--widget-message)
      (claude-transcript--widgets-make start (point))
      (neomoon-apps-run 'text-items claude-transcript--widget-message start (point)))))

(defun claude-transcript-view--receipt (state)
  "Show the receipt STATE after the last character before point."
  (when-let* ((glyph (claude-transcript--receipt-glyph state))
              (end (save-excursion (skip-chars-backward "\n") (point)))
              ((> end (point-min))))
    (overlay-put (make-overlay (1- end) end nil t nil) 'after-string
                 (propertize (concat " " glyph) 'face 'claude-transcript-note
                             'help-echo (format "%s" state)))))

(defun claude-transcript-view--prompt (node open)
  "Insert the prompt NODE; its body when OPEN."
  (let* ((d (claude-transcript-node-data node))
         (entry (plist-get d :entry)) (text (plist-get d :text)) (command (plist-get d :command)))
    (if command
        (claude-transcript--decorating 'you
          (pcase-let ((`(,title ,note . ,rows) command))
            (claude-transcript-view--heading
             (propertize title 'face 'neomoon-stage-title
                         'help-echo (string-replace "\n" " " (string-trim text))))
            (when open
              (insert (claude-transcript--card (append (and note (list (list note "done")))
                                                       (mapcar (lambda (row) (list row "done")) rows)))))))
      (let* ((raw (claude-transcript--text-of (claude-transcript--content-of entry)))
             (parts (claude-transcript--pasted-split text))
             (cal (claude-transcript--cal-source-p (or (claude-transcript--channel-of raw) "-"))))
        (claude-transcript--decorating 'you
          (claude-transcript-view--message
           (claude-transcript--device-label (plist-get d :device))
           'claude-transcript-you-name 'claude-transcript-you-header
           (claude-transcript--fmt-time (alist-get 'timestamp entry))
           (claude-transcript--pasted-prose parts) open
           'claude-transcript-you-prompt (and cal (claude-transcript--logged-tick text))
           (plist-get d :named-p))
          (claude-transcript-view--receipt (plist-get d :receipt))
          (when open (claude-transcript-view--pastes parts)))))))

(defun claude-transcript-view--pastes (parts)
  "Insert the pasted PARTS of a message as labelled blocks."
  (dolist (part parts)
    (when (consp part)
      (let ((count (length (split-string (cdr part) "\n"))))
        (claude-transcript-view--heading
         (propertize (format "pasted · %d line%s" count (if (= count 1) "" "s"))
                     'face 'claude-transcript-code-label))
        (insert (propertize (concat (cdr part) "\n") 'face 'claude-transcript-code))))))

(defun claude-transcript-view--note (heading face body kind open)
  "Insert a note: HEADING in FACE, then BODY (a string) when OPEN, bars of KIND."
  (claude-transcript--decorating kind
    (claude-transcript-view--heading (propertize heading 'face face))
    (when open
      (claude-transcript-view--body (concat (string-trim-right body) "\n") kind))))

(defun claude-transcript-view--tool (node open)
  "Insert the tool call NODE; its input and result when OPEN."
  (let* ((d (claude-transcript-node-data node))
         (id (cadr (claude-transcript-node-key node)))
         (one (lambda (value) (let ((h (make-hash-table :test #'equal))) (when value (puthash id value h)) h)))
         (claude-transcript--tools (claude-transcript-model-tools claude-transcript-view--model))
         (claude-transcript--results (funcall one (plist-get d :result)))
         (claude-transcript--finishes (funcall one (plist-get d :finish)))
         (claude-transcript--agent-of (funcall one (plist-get d :agent-id))))
    (claude-transcript--decorating 'tool
      (claude-transcript-view--heading
       (concat (claude-transcript--fmt-tool (plist-get d :name) (plist-get d :input) id)
               (and (eq (claude-transcript-view-tool-state d) 'interrupted)
                    (propertize " ⏹ interrupted" 'face 'claude-transcript-note)))))
    (when open
      (claude-transcript-view--body (claude-transcript--fmt-result id) 'result))))

(defun claude-transcript-view--other (node open)
  "Insert the note NODE of a summary, a system line, a hand-off or a finish."
  (let* ((d (claude-transcript-node-data node)) (entry (plist-get d :entry))
         (text (plist-get d :text)) (kind (plist-get d :kind))
         (claude-transcript--tools (claude-transcript-model-tools claude-transcript-view--model)))
    (pcase kind
      ('noop (claude-transcript--decorating 'claude
               (insert (propertize claude-transcript-noop-display 'face 'claude-transcript-note) "\n")))
      ('summary (claude-transcript-view--note "Summary: compacted context" 'claude-transcript-note
                                              (claude-transcript--strip-hidden text) 'note open))
      ('tagged (claude-transcript-view--note (claude-transcript--tagged-heading text)
                                             'claude-transcript-note text 'note open))
      ('system (let ((line (or (claude-transcript--compact-line entry) (alist-get 'content entry) "")))
                 (claude-transcript-view--note
                  (concat "System: " (alist-get 'subtype entry) "  " (claude-transcript--fmt-line line 80))
                  'claude-transcript-note line 'note open)))
      ('finish (if (string-search "<agent-message" text)
                   (claude-transcript-view--note (claude-transcript--fmt-note text)
                                                 'claude-transcript-note text 'note open)
                 (claude-transcript--decorating 'note
                   (claude-transcript-view--heading
                    (propertize (claude-transcript--shell-row entry) 'face 'claude-transcript-note)))))
      (_ (claude-transcript-view--note (claude-transcript--fmt-note text) 'claude-transcript-note
                                       text 'note open)))))

(defun claude-transcript-view--print (data)
  "Insert the node of DATA, a plist :node :open :pad (or :head) from `--entry'."
  (if-let* ((printer (plist-get data :printer)))
      (funcall printer data)
   (if-let* ((head (plist-get data :head)))
      (insert (propertize (file-name-base (car head)) 'face 'magit-section-heading)
              "  " (file-name-nondirectory (directory-file-name (file-name-directory (car head))))
              (or (if (cdr head)
                      (concat "\n" (neomoon-button (format "Load %d earlier turns" claude-transcript-tail-turns)
                                                   'secondary #'claude-transcript--button-load-earlier)
                              "  " (neomoon-button "Load all" 'secondary (lambda () (claude-transcript-refresh most-positive-fixnum))))
                    (and (fboundp 'neomoon-remote-history-button) (neomoon-remote-history-button (car head))))
                  "")
              "\n")
    (let* ((node (plist-get data :node)) (open (plist-get data :open))
           (d (claude-transcript-node-data node))
           (run (plist-get data :run))
           (shown (or (not (eq (claude-transcript-node-kind node) 'tool))
                      (and (claude-transcript-view-tool-shown d)
                           (not (and (eq (car run) 'member) (not (cadr run))))))))
      ;; A hidden tool prints nothing: its redraw empties its own region only
      (when (and shown (plist-get data :pad)) (insert "\n"))
      (when (plist-get data :unread)
        (insert (propertize "  ── unread ──\n" 'face 'neomoon-transcript-unread-divider)))
      (pcase (claude-transcript-node-kind node)
        ('prompt (claude-transcript-view--prompt node open))
        ('text (claude-transcript--decorating 'claude
                 (let ((claude-transcript--widget-message (cadr (claude-transcript-node-key node))))
                   ;; an app may draw the message with its answers attached (point `text-draw')
                   (let ((draw (lambda ()
                                 (claude-transcript-view--message
                                  (claude-transcript-speaker)
                                  'claude-transcript-claude-name 'claude-transcript-claude-header
                                  (claude-transcript--fmt-time (alist-get 'timestamp (plist-get d :entry)))
                                  (claude-transcript-tail-strip (plist-get d :text)) open nil nil
                                  (plist-get d :named-p)))))
                     (if-let* ((fn (car (neomoon-apps-fns 'text-draw))))
                         (funcall fn (claude-transcript-node-key node) claude-transcript--widget-message
                                  draw (and open (plist-get d :answers))
                                  (lambda (text)
                                    (claude-transcript-view--message
                                     (claude-transcript-speaker)
                                     'claude-transcript-claude-name 'claude-transcript-claude-header
                                     "" (claude-transcript-tail-strip text) open nil nil nil)))
                       (funcall draw))))))
        ('think (claude-transcript-view--note "Thinking" 'claude-transcript-note (plist-get d :text)
                                              'note open))
        ('tool (when shown
                (when (eq (car run) 'head)
                  (claude-transcript--decorating 'tool
                    (claude-transcript-view--heading
                     (propertize (concat (if (cadr run) "▾ " "▸ ") (nth 2 run)) 'face 'claude-transcript-note))))
                (unless (and (eq (car run) 'head) (not (cadr run)))
                  (claude-transcript-view--tool node (and open (eq shown t))))))
        (_ (claude-transcript-view--other node open)))))))

;;;; Dump markers

(defun claude-transcript-view--section (node)
  "The old section type and value of NODE, as (TYPE . VALUE), for the goldens."
  (let* ((key (claude-transcript-node-key node)) (d (claude-transcript-node-data node)))
    (pcase (claude-transcript-node-kind node)
      ('prompt (cons "turn" (cadr key)))
      ('text (cons "text" (format "%s/%d" (cadr key) (nth 2 key))))
      ('think (cons "thinking" (format "%s/%d" (cadr key) (nth 2 key))))
      ('tool (cons "tool" (cadr key)))
      (_ (pcase (plist-get d :kind)
           ('noop (cons "text" "noop"))
           ('summary (cons "summary" (cadr key)))
           ('system (cons "system" (cadr key)))
           ('finish (cons (if (claude-transcript-view--bodyless-p node) "shell" "note") (cadr key)))
           (_ (cons "note" (cadr key))))))))

(defun claude-transcript-view-markers ()
  "The node markers of the buffer, (POSITION . STRING), for `neomoon-golden-dump'."
  (cons (cons (point-min) "⟦root - open⟧")
        (cl-loop for entry in (cdr neomoon-view--last)
                 for node = (plist-get (nth 2 entry) :node)
                 for start = (car (neomoon-view-region (car entry)))
                 for (type . value) = (if node (claude-transcript-view--section node)
                                        (cons (format "%s" (or (car-safe (car entry)) (car entry)))
                                              (or (car-safe (cdr-safe (car entry))) "-")))
                 collect (cons (save-excursion (goto-char start) (skip-chars-forward "\n") (point))
                               (format "⟦%s %s %s⟧" type value
                                       (if (or (not node) (claude-transcript-view--open-p node))
                                           "open" "closed"))))))

;;;; Folding

(defun claude-transcript-view--redraw (node)
  "Draw the model NODE again, in place; a placeholder waits until it turns real."
  (unless (claude-transcript-viewport-placeholder-p (claude-transcript-node-key node))
    (neomoon-view-update (claude-transcript-view--entry node (claude-transcript-view--seen-p node)))))

(defun claude-transcript-view-redraw (key)
  "Draw the node KEY again, in place."
  (when-let* ((node (claude-transcript-model-node claude-transcript-view--model key)))
    (claude-transcript-view--redraw node)))

(defun claude-transcript-view-fold (key open)
  "Open the node KEY when OPEN, else close it."
  (when-let* ((node (claude-transcript-model-node claude-transcript-view--model key)))
    (puthash key (if open 'open 'closed) claude-transcript-view--folds)
    (if (eq (claude-transcript-node-kind node) 'prompt)
        (neomoon-view-draw (claude-transcript-view--list) #'claude-transcript-view--print)
      (claude-transcript-view--redraw node))))

;;;; The node API
;;
;; What the consumers use instead of magit-section: the node at point, its text, its fold and
;; the motions.  A node is a model node.

(defun claude-transcript-view-node-at (&optional pos)
  "The model node at POS (default point), or nil.
The heading and the tail nodes are none."
  (when-let* ((key (neomoon-view-key-at (or pos (point)))))
    (claude-transcript-model-node claude-transcript-view--model key)))

(defun claude-transcript-view-node-start (node)
  "Where NODE starts, past its blank line, or nil when it is not drawn."
  (when-let* ((region (neomoon-view-region (claude-transcript-node-key node))))
    (save-excursion (goto-char (car region)) (skip-chars-forward "\n" (cdr region)) (point))))

(defun claude-transcript-view-node-parent (node)
  "The prompt node of the turn of NODE, or nil."
  (and-let* ((key (claude-transcript-node-parent node)))
    (claude-transcript-model-node claude-transcript-view--model key)))

(defun claude-transcript-view-node-foldable-p (node)
  "Whether NODE has a body to fold.
A tool call, thinking or a note with more than a heading."
  (or (claude-transcript-view--run-head-p node)
      (and (memq (claude-transcript-node-kind node) '(think tool note))
           (not (claude-transcript-view--bodyless-p node)))))

(defun claude-transcript-view-node-text (node)
  "The text of NODE with its body, folded or not, without drawn widgets.
A prompt gives its message alone."
  (if (eq (claude-transcript-node-kind node) 'prompt)
      (plist-get (claude-transcript-node-data node) :text)
    (let* ((model claude-transcript-view--model) (speaker claude-transcript--speaker)
           (data (plist-put (copy-sequence (nth 2 (claude-transcript-view--entry node nil))) :run nil)))
      (with-temp-buffer
        (setq claude-transcript-view--model model claude-transcript--speaker speaker)
        (claude-transcript-view--print (plist-put (plist-put data :open t) :pad nil))
        (string-trim (claude-transcript--source-only (point-min) (point-max)))))))

(defun claude-transcript-view-node-toggle (node)
  "Open NODE when it is closed, else close it; a run's summary row folds the run."
  (or (claude-transcript-view--run-toggle node)
      (claude-transcript-view-fold (claude-transcript-node-key node)
                               (not (claude-transcript-view--open-p node)))))

(defun claude-transcript-view-toggle ()
  "Open or close the node at point."
  (interactive)
  (claude-transcript-view-node-toggle
   (or (claude-transcript-view-node-at) (user-error "Nothing to fold here"))))

(defun claude-transcript-view-fold-all (open)
  "Open every node that folds when OPEN, else close them; draw once."
  (dolist (node (claude-transcript-model-node-list claude-transcript-view--model))
    (when (claude-transcript-view-node-foldable-p node)
      (puthash (claude-transcript-node-key node) (if open 'open 'closed) claude-transcript-view--folds)))
  (neomoon-view-draw (claude-transcript-view--list) #'claude-transcript-view--print))

(defun claude-transcript-view-cycle ()
  "Close every node when one is open, else open them all.
As `magit-section-cycle-global'."
  (interactive)
  (claude-transcript-view-fold-all
   (not (seq-some (lambda (n) (and (claude-transcript-view-node-foldable-p n)
                                   (claude-transcript-view--open-p n)))
                  (claude-transcript-model-node-list claude-transcript-view--model)))))

(defun claude-transcript-view--starts ()
  "The start of each drawn model node, in order."
  (cl-loop for entry in (cdr neomoon-view--last)
           for node = (plist-get (nth 2 entry) :node)
           for start = (and node (claude-transcript-view-node-start node))
           when start collect start))

(defun claude-transcript-view-node-next (&optional count)
  "Go to the start of the next node, COUNT times (back when negative)."
  (interactive "p")
  (let* ((count (or count 1)) (here (point))
         (starts (claude-transcript-view--starts))
         (ahead (if (> count 0) (seq-filter (lambda (s) (> s here)) starts)
                  (nreverse (seq-filter (lambda (s) (< s here)) starts)))))
    (if-let* ((target (or (nth (1- (abs count)) ahead) (car (last ahead)))))
        (goto-char target)
      (user-error (if (> count 0) "No next node" "No previous node")))))

(defun claude-transcript-view-turn-region (prompt)
  "The region (START . END) the turn of the PROMPT node draws.
It ends at the next prompt."
  (let* ((nodes (claude-transcript-model-node-list claude-transcript-view--model))
         (next (seq-find (lambda (n) (eq (claude-transcript-node-kind n) 'prompt))
                         (cdr (memq prompt nodes)))))
    (cons (or (claude-transcript-view-node-start prompt) (point-max))
          (or (and next (claude-transcript-view-node-start next)) (point-max)))))

(defun claude-transcript-view-reveal-turn (prompt)
  "Open the PROMPT node and every node of its turn that folds; draw once."
  (let ((key (claude-transcript-node-key prompt)))
    (puthash key 'open claude-transcript-view--folds)
    (dolist (node (claude-transcript-model-node-list claude-transcript-view--model))
      (when (and (equal (claude-transcript-node-parent node) key)
                 (claude-transcript-view-node-foldable-p node))
        (puthash (claude-transcript-node-key node) 'open claude-transcript-view--folds)))
    (neomoon-view-draw (claude-transcript-view--list) #'claude-transcript-view--print)))

(defun claude-transcript-view-node-prev (&optional count)
  "Go to the start of the previous node, COUNT times."
  (interactive "p")
  (claude-transcript-view-node-next (- (or count 1))))

(defun claude-transcript-view-node-up ()
  "Go to the prompt of the turn of the node at point, else to the top."
  (interactive)
  (let ((node (claude-transcript-view-node-at)))
    (goto-char (or (and node (not (eq (claude-transcript-node-kind node) 'prompt))
                        (and-let* ((parent (claude-transcript-view-node-parent node)))
                          (claude-transcript-view-node-start parent)))
                   (point-min)))))

;;;; Render, append, trim

(defun claude-transcript-view--prepare (entries)
  "Side effects of ENTRIES the model does not make: seen messages, widget answers."
  (dolist (entry entries)
    (when (eq (claude-transcript--kind-of entry) 'prompt)
      (let* ((raw (claude-transcript--text-of (claude-transcript--content-of entry)))
             (text (claude-transcript--unwrap-channel raw)))
        (when (and (claude-transcript--cal-source-p (or (claude-transcript--channel-of raw) "-"))
                   (fboundp 'claude-compose-seen))
          (claude-compose-seen text))
        (when (and (not (claude-transcript--local-command text))
                   (claude-transcript--widget-click-p text))
          (claude-transcript--widget-record text))))))

(defun claude-transcript-view--render-all (turns)
  "Draw the last TURNS turns of the file afresh; the folds stay."
  (let* ((gc-cons-threshold (max gc-cons-threshold (* 64 1024 1024)))
         (read (claude-transcript--tail-read claude-transcript--file turns)))
    (setq claude-transcript--turns turns
          claude-transcript--offset (cadr read)
          claude-transcript-view--more (nth 2 read)
          claude-transcript-view--model (claude-transcript-model-create))
    (neomoon-apps-run 'view-reset)
    (claude-transcript-view--prepare (car read))
    (claude-transcript-model-ingest claude-transcript-view--model (car read))
    (when (fboundp 'claude-touch) (claude-touch))
    (claude-transcript--plan-start-watch)
    (claude-transcript-tail-plan-refresh)
    (when (claude-transcript-stream--buffer-p) (claude-transcript-stream-follow))
    (neomoon-view-draw (claude-transcript-view--list) #'claude-transcript-view--print)
    (mapc #'neomoon-layout-tail (claude-transcript--stuck-windows))
    (claude-transcript-viewport-sync)))

(defun claude-transcript-view-render (turns &optional force)
  "Draw the last TURNS turns; a buffer already showing them reads only the new."
  (if (and (not force) claude-transcript-view--model
           (not (claude-transcript-model-stale-p claude-transcript-view--model)) (equal turns claude-transcript--turns)
           (<= claude-transcript--offset
               (or (file-attribute-size (file-attributes claude-transcript--file)) -1)))
      (claude-transcript-view--update (current-buffer))
    (claude-transcript-view--render-all turns)))

(defun claude-transcript-view-refresh (&optional turns force)
  "Draw the session again, as `claude-transcript-refresh'."
  (claude-transcript-view-render (or turns claude-transcript-tail-turns) force))

(defun claude-transcript-view--trim ()
  "Drop the oldest turns while more than `claude-transcript--turns' show.
A turn that a window shows is kept until it scrolls away."
  (let ((model claude-transcript-view--model) done)
    (while (and (not done) claude-transcript--turns
                (> (claude-transcript-model-turn-count model) claude-transcript--turns))
      (let* ((second (seq-find (lambda (n) (eq (claude-transcript-node-kind n) 'prompt))
                               (cdr (claude-transcript-model-node-list model))))
             (cut (and second (car (neomoon-view-region (claude-transcript-node-key second))))))
        (if (or (not cut)
                (seq-some (lambda (w) (< (window-start w) cut)) (get-buffer-window-list nil nil t)))
            (setq done t)
          (claude-transcript-model-drop-first-turn model)
          (neomoon-view-draw (claude-transcript-view--list) #'claude-transcript-view--print))))))

(defvar claude-transcript-view-entered-hook nil
  "Functions called, in the transcript buffer, with the (BEG . END) regions of
the reply texts that just entered it whole.  An app that follows where text
lands uses it (the Manager's wisp, for a reply that did not stream).")

(defvar claude-transcript-view-prompted-hook nil
  "Functions called with the (BEG . END) regions of prompts that just entered.
The Manager's wisp reads a sent message through it.")

(defun claude-transcript-view--insert-entries (entries)
  "Add ENTRIES: new nodes enter at the end, changed ones draw again in place."
  (claude-transcript--keeping-windows
   (claude-transcript--message-count entries)
   (lambda ()
     (claude-transcript-view--prepare entries)
     (pcase-let* ((`(,new . ,dirty)
                   (claude-transcript-model-ingest claude-transcript-view--model entries))
                  (runs (claude-transcript-view--runs-refresh)))
       (when-let* ((shown (seq-remove #'claude-transcript-view--hidden-p new)))
         ;; A reply its stream showed does not fade in, and reuses the stream's code blocks
         (let* ((streamed (memq claude-transcript-stream--state '(streaming done)))
                (claude-transcript-fade-inhibit streamed)
                (claude-transcript--code-memo (and streamed claude-transcript-stream--memo)))
           (neomoon-view-enter (mapcar (lambda (node)
                                       (claude-transcript-view--entry
                                        node (claude-transcript-view--seen-p node)))
                                     shown)
                             (car (claude-transcript-tail--have))))
         (pcase-dolist (`(,kind . ,hook) '((text . claude-transcript-view-entered-hook)
                                           (prompt . claude-transcript-view-prompted-hook)))
           (when-let* ((regions (delq nil (mapcar
                                           (lambda (node)
                                             (and (eq (claude-transcript-node-kind node) kind)
                                                  (neomoon-view-region (claude-transcript-node-key node))))
                                           shown))))
             (run-hook-with-args hook regions))))
       (dolist (key (append runs dirty)) (claude-transcript-view-redraw key))
       (claude-transcript-view--trim)
       (claude-transcript-viewport-settle-later)
       (claude-transcript-stream-landed)
       (claude-transcript-tail-sync)))))

(defvar-local claude-transcript-view--widgets-synced nil
  "Hash of message uuid to the answer count drawn by the last widgets sync.")

(defun claude-transcript-view-widgets-sync ()
  "Draw again the messages whose widgets were answered since they were drawn.
Their signature holds the number of answers: an unanswered one stays as it is.
Only a message whose count moved since the last sync is drawn again."
  (when claude-transcript-view--model
    (let ((done (or claude-transcript-view--widgets-synced
                    (setq claude-transcript-view--widgets-synced (make-hash-table :test #'equal)))))
      (maphash (lambda (uuid count)
                 (unless (eql count (gethash uuid done))
                   (puthash uuid count done)
                   (dotimes (i 10) (claude-transcript-view-redraw (list 'text uuid i)))))
               claude-transcript--widget-versions))))

(defun claude-transcript-view--update (buffer)
  "Add the lines written to the file of BUFFER since it was last read."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (let ((size (file-attribute-size (file-attributes claude-transcript--file))))
        (cond
         ((not size))
         ((< size claude-transcript--offset) (claude-transcript-view-refresh claude-transcript--turns t))
         ((> size claude-transcript--offset)
          (let ((read (claude-transcript--entries-read claude-transcript--file claude-transcript--offset)))
            (setq claude-transcript--offset (cdr read))
            (claude-transcript-view--insert-entries (car read)))))))))

;;;; The mode

(define-derived-mode claude-transcript-mode special-mode "Transcript"
  "Major mode for a Claude Code session transcript, drawn as keyed nodes.
RET visit, C-c C-w copy the code block, gs search, gr refresh, TAB fold,
SPC m f follow, SPC m w copy, ? help; while a send failed also C-c C-r retry
and C-c C-d drop (the header names the keys)."
  (claude-transcript--no-mode-line)
  (neomoon-clock-register 'claude-transcript-compact #'claude-transcript--compact-tick 1)
  (add-hook 'write-contents-functions #'claude-transcript--write-source nil t)
  (add-hook 'after-change-major-mode-hook #'claude-transcript--no-mode-line 90 t)
  (claude-transcript--set-header "Transcript")
  (claude-transcript--no-hl-line)
  (add-hook 'after-change-major-mode-hook #'claude-transcript--no-hl-line 90 t)
  (setq mode-line-process claude-transcript--mode-line-process)
  (setq truncate-lines nil word-wrap t)
  (setq-local nobreak-char-display nil bidi-paragraph-direction 'left-to-right bidi-inhibit-bpa t)
  (add-to-invisibility-spec 'claude-transcript-markup)
  (claude-transcript-emphasis-remap)
  (setq-local font-lock-fontify-region-function #'ignore
              font-lock-unfontify-region-function #'ignore
              revert-buffer-function (lambda (&rest _) (claude-transcript-refresh nil t))
              imenu-create-index-function #'claude-transcript-imenu-index
              outline-search-function #'claude-transcript--outline-search
              outline-level (lambda () 1)
              claude-transcript--meta (make-hash-table :test #'equal)
              claude-transcript-view--folds (make-hash-table :test #'equal))
  (dolist (fn (neomoon-apps-fns 'view-entered))
    (add-hook 'neomoon-view-entered-functions fn nil t))
  (claude-transcript-viewport-enable)
  (setq claude-transcript-follow (if claude-transcript-follow-preference 'on 'off))
  (add-hook 'post-command-hook #'claude-transcript--follow-check nil t)
  (add-hook 'kill-buffer-hook #'claude-transcript--unwatch nil t))

;;;; The living conversation (claude-living.el), opt-in

(defcustom neomoon-living nil
  "Non-nil: the transcript is a living document.  Insert state (or e) edits its
messages as a draft, C-c C-c sends the edits, C-c C-k drops them; the manager's
\"revise <id>: <text>\" lines revise its own entries in place."
  :type 'boolean :group 'claude)

(defun neomoon-living--apply (&optional _symbol value operation _where)
  "Turn the living app's mode on or off as VALUE says (a variable watcher)."
  (unless (memq operation '(makunbound let unlet))
    (let ((on (if operation value neomoon-living)))
      (when (or on (featurep 'claude-living))
        (neomoon-apps-run 'living-mode (if on 1 -1))))))

(add-variable-watcher 'neomoon-living #'neomoon-living--apply)

(require 'neomoon-structs)
(defun claude-transcript-view--struct-changed (name)
  "Draw every transcript buffer afresh when the model's struct NAME changed shape."
  (when (memq name '(claude-transcript-model claude-transcript-node))
    (dolist (buf (buffer-list))
      (with-current-buffer buf
        (when (and (derived-mode-p 'claude-transcript-mode) (bound-and-true-p claude-transcript-view--model))
          (setq claude-transcript-view--model nil)
          (neomoon-sched-guard 'claude-transcript-view-refresh (claude-transcript-view-refresh nil t)))))))
(add-hook 'neomoon-struct-changed-functions #'claude-transcript-view--struct-changed)

(provide 'claude-transcript-view)
(when neomoon-living (neomoon-living--apply))
;;; claude-transcript-view.el ends here
