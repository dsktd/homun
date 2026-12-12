;;; claude-transcript-read.el --- Reading and classifying the entries of a session file -*- coding: utf-8; lexical-binding: t -*-

;; SPDX-License-Identifier: Unlicense

;;; Commentary:

;; Entries, content and text, kinds, channel and device, tag headings, finish parsing and the split of local commands and pastes. No buffer state.
;; Split from claude-transcript.el.

;;; Code:

(require 'claude-transcript-faces)
(require 'neomoon-paths)
(require 'ansi-color)
(require 'cl-lib)
(require 'json)
(require 'seq)
(require 'subr-x)

(defvar claude-transcript-noop-display)
(declare-function claude-transcript--noop-p "claude-transcript")
(declare-function claude-transcript--tag-how "claude-transcript")

;;;; Reading

(defconst claude-transcript--used-re
  "{\"type\":\"\\(?:assistant\\|user\\|system\\|attachment\\)\""
  "A line starting like this is a record the view uses.
Claude Code writes its other records (queue operations, API request blobs,
titles, modes) with `type' first and no message, so a line that starts with
`{\"type\":\"' but not like this is skipped unparsed; the message records start
with their parent id.")

(defun claude-transcript--entries-read (file offset &optional limit align)
  "Return (ENTRIES . OFFSET) for the complete lines of FILE after OFFSET.

OFFSET is a byte offset.  The returned offset is the end of the last
complete line, so a line still being written is read next time.

When LIMIT is non-nil, read at most LIMIT bytes.  When ALIGN is non-nil
and OFFSET is not 0, OFFSET may be inside a line: the rest of it is skipped."
  (with-temp-buffer
    (insert-file-contents-literally file nil offset (and limit (+ offset limit)))
    (goto-char (point-max))
    (if (not (search-backward "\n" nil t))
        (cons nil offset)
      (let ((end (1+ (point)))
            (base offset)               ; the byte offset of the buffer's first byte
            (entries nil))
        (delete-region end (point-max))
        (when (and align (> offset 0))
          (goto-char (point-min))
          (if (search-forward "\n" nil t)
              (progn (cl-incf base (1- (point)))
                     (delete-region (point-min) (point)))
            (erase-buffer)))
        (goto-char (point-min))
        (decode-coding-region (point-min) (point-max) 'utf-8)
        (goto-char (point-min))
        (while (progn (skip-chars-forward " \t\n") (not (eobp)))
          ;; A bad line is skipped, so the offset still moves past it
          (let ((line (point))
                (eol (line-end-position)))
            (if (and (looking-at "{\"type\":\"")
                     (not (looking-at claude-transcript--used-re)))
                (forward-line 1)        ; bookkeeping of Claude Code the view never draws
            (condition-case nil
                ;; Narrowed to the line: Neomacs's `json-parse-buffer' copies
                ;; all the accessible text after point, quadratic over a session
                (dolist (entry (claude-transcript--hook-messages
                                (save-restriction
                                  (narrow-to-region line eol)
                                  (json-parse-buffer :object-type 'alist :null-object nil
                                                     :false-object nil))))
                  (push (claude-transcript--stub-entry entry file base line eol) entries))
              (error (goto-char line) (forward-line 1))))))
        (cons (nreverse entries) (+ offset (1- end)))))))

(defun claude-transcript--hook-messages (entry)
  "Return ENTRY as a list of entries.
A hook's added context or a queued command (a message that arrived mid-turn)
that carries the user's channel messages becomes one user entry per message,
as if the channel had delivered them."
  (let ((attachment (alist-get 'attachment entry)))
    (if (not (and (equal (alist-get 'type entry) "attachment")
                  (member (alist-get 'type attachment)
                          '("hook_additional_context" "queued_command"))))
        (list entry)
      (let* ((content (or (alist-get 'content attachment) (alist-get 'prompt attachment) ""))
             ;; A string, or a vector of strings or text blocks (headless -p queues blocks)
             (text (if (stringp content)
                       content
                     (mapconcat (lambda (s) (if (stringp s) s (or (alist-get 'text s) "")))
                                content "")))
             (start 0)
             (index 0)
             messages)
        (while (string-match "<channel source=\"\\([^\"]*\\)\"[^>]*>\\(?:.\\|\n\\)*?</channel>"
                             text start)
          (setq start (match-end 0))
          (when (claude-transcript--cal-source-p (match-string 1 text))
            (push `((type . "user")
                    (uuid . ,(format "%s-%d" (alist-get 'uuid entry) index))
                    (timestamp . ,(alist-get 'timestamp entry))
                    (message . ((role . "user") (content . ,(match-string 0 text)))))
                  messages)
            (setq index (1+ index))))
        (or (nreverse messages) (list entry))))))

(defun claude-transcript--content-of (entry)
  "Return the message content of ENTRY."
  (alist-get 'content (alist-get 'message entry)))

(defun claude-transcript--reply-p (entry kind)
  "Non-nil when the assistant ENTRY, of KIND, says something (or is the salute)."
  (or (eq kind 'noop)
      (seq-some (lambda (b) (and (equal (alist-get 'type b) "text")
                                 (not (string-blank-p (or (alist-get 'text b) "")))))
                (claude-transcript--content-of entry))))

(defun claude-transcript--blocks-of (content type)
  "Return the blocks of CONTENT of TYPE."
  (and (vectorp content)
       (seq-filter (lambda (block) (equal (alist-get 'type block) type)) content)))

(defun claude-transcript--text-of (content)
  "Return the text of CONTENT, a string or a vector of blocks."
  (if (stringp content)
      content
    (string-join
     (delq nil (mapcar (lambda (block)
                         (let ((type (alist-get 'type block)))
                           (cond ((equal type "text") (alist-get 'text block))
                                 ((equal type "image") "[image]"))))
                       content))
     "\n")))

;; Claude Code's own records, stored with the user's role but never typed by them, are XML-ish:
;; one tag wraps the whole text.  `claude-transcript-tag-renderers' says what each tag is drawn as.
(defconst claude-transcript--notice-re
  "\\`[ \n]*Scheduler alarms now arrive as "
  "System notices that carry no marker of their own: a dim info line, not You.")

(defun claude-transcript--tag-text (text tag)
  "Return the text inside <TAG>...</TAG> in TEXT, trimmed, or nil."
  (and (string-match (format "<%s>\\(\\(?:.\\|\n\\)*?\\)</%s>" tag tag) text)
       (string-trim (match-string 1 text))))

(defun claude-transcript--command-heading (text)
  "Return the one dim line for the slash-command record TEXT."
  (if-let* ((out (claude-transcript--tag-text text "local-command-stdout")))
      (concat "⌘ → " (claude-transcript--fmt-line (ansi-color-filter-apply out) 100))
    (string-trim
     (concat "⌘ " (or (claude-transcript--tag-text text "command-name") "")
             " " (or (claude-transcript--tag-text text "command-args") "")))))

(defun claude-transcript--shell-tag-heading (text)
  "Return the one dim line for a !-command record TEXT (bash-input, bash-stdout)."
  (if-let* ((cmd (claude-transcript--tag-text text "bash-input")))
      (concat "$ " (claude-transcript--fmt-line cmd 100))
    (let ((out (or (claude-transcript--tag-text text "bash-stdout") "")))
      (concat "→ " (claude-transcript--fmt-line (ansi-color-filter-apply out) 100)))))

;; A reminder that is only attribution or tool-availability boilerplate is not worth a line
(defconst claude-transcript--boilerplate-re
  (concat "\\`[ \n]*\\(?:Attribution for git commits\\|The following \\(?:deferred \\)?tools\\|"
          "The following skills\\|<total_tokens>\\|The task tools haven't\\|"
          "Concise output style\\|Tools are now available\\)")
  "Start of a <system-reminder> body that is hidden.")

(defun claude-transcript--notification-heading (text)
  "Return the one dim line of the task notification TEXT: its status and summary."
  (let ((finish (claude-transcript--parse-finish text)))
    (concat "⋯ task " (or (plist-get finish :status) "?") ": "
            (claude-transcript--fmt-line (or (plist-get finish :summary) "") 100))))

(defun claude-transcript--reminder-heading (text)
  "Return the one dim line of the <system-reminder> TEXT, nil when it is only
boilerplate."
  (let ((body (or (claude-transcript--tag-text text "system-reminder") "")))
    (cond
     ((string-match-p claude-transcript--boilerplate-re body) nil)
     ((eq 'hidden (claude-transcript--tag-how body)) nil)
     ((string-match-p "<task-notification>" body) (claude-transcript--notification-heading body))
     (t (concat "⋯ reminder: " (claude-transcript--fmt-line body 100))))))

(defun claude-transcript--strip-hidden (text)
  "Return TEXT without the tags that the registry hides."
  (replace-regexp-in-string
   "<tools-used-before-summary>\\(?:.\\|\n\\)*?</tools-used-before-summary>\n?" "" text))

(defvar claude-transcript-tag-renderers
  '(("local-command-caveat" . hidden)
    ("command-name" . claude-transcript--command-heading)
    ("local-command-stdout" . claude-transcript--command-heading)
    ("local-command-stderr" . claude-transcript--command-heading)
    ("bash-input" . claude-transcript--shell-tag-heading)
    ("bash-stdout" . claude-transcript--shell-tag-heading)
    ("bash-stderr" . claude-transcript--shell-tag-heading)
    ("tools-used-before-summary" . hidden)
    ("system-reminder" . claude-transcript--reminder-heading)
    ("task-notification" . claude-transcript--notification-heading)
    ("agent-message" . builtin)
    ("channel" . builtin)
    ("pasted_content" . builtin))
  "How a record wrapped in one XML-ish tag is drawn: (TAG . HOW).
HOW is a function of the record's text returning its one dim heading (the text
is the folded body; nil hides the record), `hidden' (not drawn) or
`builtin' (drawn by code of its own).  A tag not listed here is drawn as a
placeholder, noted once in `claude-transcript-unrendered-file' and raised as a
`transcript-unrendered' alarm; add its entry to give it a renderer.")

(defun claude-transcript--kind-of (entry)
  "Return the kind of ENTRY, or nil when it is not shown."
  (let ((type (alist-get 'type entry))
        (content (claude-transcript--content-of entry)))
    (cond
     ((equal type "assistant")
      (if (claude-transcript--noop-p content)
          (and claude-transcript-noop-display 'noop)
        'assistant))
     ((equal type "system")
      (and (member (alist-get 'subtype entry) claude-transcript-system-subtypes)
           'system))
     ((not (equal type "user")) nil)
     ((alist-get 'isCompactSummary entry) 'summary)
     ((claude-transcript--blocks-of content "tool_result") 'result)
     ((claude-transcript--finish-p (claude-transcript--text-of content)) 'finish)
     ;; The user's own channel is a prompt, though Claude Code marks channel entries meta
     ((let ((source (claude-transcript--channel-of (claude-transcript--text-of content))))
        (and source (claude-transcript--cal-source-p source)))
      'prompt)
     ((let ((how (claude-transcript--tag-how (claude-transcript--text-of content))))
        (cond ((eq how 'hidden) 'hidden)
              ((and (functionp how) (not (funcall how (claude-transcript--text-of content)))) 'hidden)
              ((memq how '(nil builtin)) nil)
              (t 'tagged))))
     ((alist-get 'isMeta entry) 'note)
     ((string-match-p claude-transcript--notice-re (claude-transcript--text-of content)) 'note)
     ((claude-transcript--channel-of (claude-transcript--text-of content)) 'note)
     (t 'prompt))))

(defun claude-transcript--cal-source-p (source)
  "Whether channel SOURCE is the user's own channel (\"cal\"/\"user\" or a plugin's
\":cal\"/\":user\")."
  (string-match-p "\\(?:\\`\\|:\\)\\(?:cal\\|user\\)\\'" source))

(defun claude-transcript--channel-of (text)
  "Return the source of the channel message TEXT, or nil."
  (and (string-match "\\`[ \n]*<channel source=\"\\([^\"]*\\)\"" text)
       (match-string 1 text)))

(defun claude-transcript--device-of (text)
  "Return the device name of the channel message TEXT: \"neomoon-desktop\" when
untagged, nil if no channel.  An old id (host, phone) reads as its new one."
  (and (claude-transcript--channel-of text)
       (if (string-match "\\`[ \n]*<channel [^>]*device=\"\\([^\"]*\\)\"" text)
           (neomoon-device-id (match-string 1 text))
         "neomoon-desktop")))

(defun claude-transcript--host-avatar ()
  "The avatar the host config declares (`neomoon.avatar'), or nil."
  (ignore-errors
    (cl-loop for f in (list (getenv "NEOMOON_CONFIG") "/run/claude-config.json"
                            "~/.config/claude/config.json")
             when (and f (file-readable-p f))
             return (let* ((json-object-type 'alist)
                           (v (alist-get 'avatar (alist-get 'neomoon (json-read-file (expand-file-name f))))))
                      (and (stringp v) (not (string-empty-p v)) v)))))

(defcustom neomoon-user-avatar (claude-transcript--host-avatar)
  "Override of the user's avatar: an emoji, or an image path.
Nil shows the icon of the device the message came from.
The host declares it with `programs.neomoon.userAvatar'."
  :group 'claude-transcript
  :type '(choice (const :tag "Device icon" nil) string))

(defconst claude-transcript--device-icons
  `(("neomoon-desktop" . ,(string #x1F5A5 #xFE0E))
    ("neomoon-phone" . ,(string #xE900)))
  "The monochrome icon (a glyph of NeomoonSymbols.ttf) of each known device.")

(defun claude-transcript--device-icon (device)
  "The icon of DEVICE: its own, else a laptop for an unknown one."
  (propertize (or (cdr (assoc device claude-transcript--device-icons)) (string #x1F4BB #xFE0E))
              'face '(:inherit claude-transcript-you-name :family "Neomoon Symbols" :weight normal)))

(defun claude-transcript--avatar (device)
  "The avatar to insert for DEVICE: `neomoon-user-avatar' (an image when it names
a file), else the device's icon."
  (let ((a neomoon-user-avatar))
    (cond ((not (and a (not (string-empty-p a)))) (claude-transcript--device-icon device))
          ((and (file-regular-p (expand-file-name a)) (display-graphic-p))
           (propertize " " 'display (create-image (expand-file-name a) nil nil :height 16 :ascent 'center)))
          (t (propertize a 'face 'claude-transcript-device)))))

(defun claude-transcript--device-label (device)
  "The avatar in the emoji slot, then \"You\"; just \"You\" without DEVICE."
  (if (not device)
      "You"
    (let* ((id (neomoon-device-id device))
           (a (copy-sequence (claude-transcript--avatar id))))
      (add-face-text-property 0 (length a) 'claude-transcript-name-emoji nil a)
      (concat (propertize a 'help-echo (format "Sent from %s" id)) " You"))))

(defun claude-transcript--unwrap-channel (text)
  "Return TEXT without the <channel> tags around it."
  (string-trim (replace-regexp-in-string "</?channel[^>]*>" "" text)))

(defconst claude-transcript--tail-cap 8388608
  "Most bytes `claude-transcript--tail-read' reads from the end of a transcript.")

;;;; Stubs of big tool results

;; A tool result of many KB would sit whole in the parsed cache and the model, yet a row shows
;; only its first lines.  Parsing keeps a head of it and, in the block's `stub' entry, where the
;; line is in the file and what the rows count of the whole text; `claude-transcript--result-full'
;; reads the line again when the whole text is wanted.

(defvar claude-transcript-stub-chars 16384
  "A result of more characters than this is kept as a stub (head and counts).")

(defconst claude-transcript--stub-head-lines 40 "Lines of a stub's head.")
(defconst claude-transcript--stub-head-chars 8000
  "Characters of a stub's head: the default cut shows 30 lines of 200.")

(defun claude-transcript--content-size (content)
  "The characters in the text of tool result CONTENT."
  (if (stringp content)
      (length content)
    (apply #'+ (mapcar (lambda (b) (length (and (listp b) (alist-get 'text b)))) content))))

(defun claude-transcript--stub-counts (text)
  "The counts of the whole TEXT that the collapsed rows show."
  (with-temp-buffer
    (insert (string-trim-right text))
    (goto-char (point-min))
    (list :lines-raw (1+ (count-matches "\n" (point-min) (point-max)))
          :nonblank (count-matches "^." (point-min) (point-max))
          :titles (count-matches "\"title\"" (point-min) (point-max))
          :agent-id (progn (goto-char (point-min))
                           (and (re-search-forward "agentId: \\([[:alnum:]]+\\)" nil t)
                                (match-string 1))))))

(defun claude-transcript--stub-block (block file base line eol)
  "Make the tool_result BLOCK, read from the line LINE..EOL of FILE, a stub."
  (let* ((text (claude-transcript--text-of (alist-get 'content block)))
         (attrs (file-attributes file))
         (head (with-temp-buffer
                 (insert (substring text 0 (min (length text) claude-transcript--stub-head-chars)))
                 (goto-char (point-min))
                 (forward-line claude-transcript--stub-head-lines)
                 (string-trim-right (buffer-substring (point-min) (point)) "\n"))))
    (setcdr block
            (cons (cons 'stub
                        (append (list :file file
                                      :pos (and (fboundp 'position-bytes)
                                                (+ base (position-bytes line) -1))
                                      :len (and (fboundp 'position-bytes)
                                                (- (position-bytes eol) (position-bytes line)))
                                      :id (list (file-attribute-inode-number attrs)
                                                (file-attribute-device-number attrs))
                                      :tool-use-id (alist-get 'tool_use_id block)
                                      :chars (length text))
                                (claude-transcript--stub-counts text)))
                  (cdr block)))
    (setf (alist-get 'content block) head)))

(defun claude-transcript--stub-entry (entry file base line eol)
  "Return ENTRY, its big tool results made stubs.
BASE is the byte offset of the buffer's start in FILE, LINE..EOL the
entry's line."
  (when (equal (alist-get 'type entry) "user")
    (let ((content (alist-get 'content (alist-get 'message entry)))
          (made nil))
      (when (vectorp content)
        (dolist (block (append content nil))
          (when (and (equal (alist-get 'type block) "tool_result")
                     (> (claude-transcript--content-size (alist-get 'content block))
                        claude-transcript-stub-chars))
            (claude-transcript--stub-block block file base line eol)
            (setq made t))))
      ;; the record's own copy of the output, which no view reads
      (when-let* ((made) (cell (assq 'toolUseResult entry)))
        (setcdr cell nil))))
  entry)

(defun claude-transcript--result-stat (result key)
  "The count KEY of the stub tool RESULT, nil for a result that is whole."
  (plist-get (alist-get 'stub result) key))

(defun claude-transcript--stub-block-text (line id)
  "The text of the tool_result of tool use ID in the JSON LINE, or nil."
  (ignore-errors
    (let ((entry (json-parse-string line :object-type 'alist :null-object nil :false-object nil)))
      (seq-some (lambda (b)
                  (and (equal (alist-get 'type b) "tool_result")
                       (equal (alist-get 'tool_use_id b) id)
                       (claude-transcript--text-of (alist-get 'content b))))
                (alist-get 'content (alist-get 'message entry))))))

(defun claude-transcript--stub-read (stub)
  "The whole text of the result of STUB, read from its file, or nil.
The bytes at the stub's place are used when the file is the one it came
from (inode, device, size) and they hold the result; else the file is
searched for its line."
  (let* ((file (plist-get stub :file))
         (id (plist-get stub :tool-use-id))
         (chars (plist-get stub :chars))
         (attrs (ignore-errors (file-attributes file)))
         (pos (plist-get stub :pos))
         (len (plist-get stub :len))
         (ok (lambda (text) (and text (= (length text) chars) text))))
    (when attrs
      (or (and pos len
               (equal (list (file-attribute-inode-number attrs) (file-attribute-device-number attrs))
                      (plist-get stub :id))
               (<= (+ pos len) (file-attribute-size attrs))
               (funcall ok (claude-transcript--stub-block-text
                            (with-temp-buffer
                              (insert-file-contents-literally file nil pos (+ pos len))
                              (decode-coding-region (point-min) (point-max) 'utf-8)
                              (buffer-string))
                            id)))
          ;; The file changed: parse again the line that holds the result
          (with-temp-buffer
            (insert-file-contents-literally file)
            (let (found)
              (while (and (not found)
                          (search-forward (format "\"tool_use_id\":\"%s\"" id) nil t))
                (setq found (funcall ok (claude-transcript--stub-block-text
                                         (decode-coding-string
                                          (buffer-substring-no-properties
                                           (line-beginning-position) (line-end-position))
                                          'utf-8)
                                         id)))
                (forward-line 1))
              found))))))

(defun claude-transcript--result-full (result)
  "The whole text of the tool RESULT block: its stub read from the file again,
the head when that fails."
  (let ((stub (alist-get 'stub result)))
    (or (and stub (claude-transcript--stub-read stub))
        (claude-transcript--text-of (alist-get 'content result)))))

;; What was parsed of a session file stays, so a re-read parses only the bytes not seen yet:
;; those appended since (a refresh), or the ones before the oldest parsed (loading earlier
;; turns), and a buffer opened again on the file starts from what is there.  A transcript only
;; grows, so the cache holds one contiguous byte range [START, END) of complete lines.
(cl-defstruct (claude-transcript--parsed (:constructor claude-transcript--parsed-make))
  id head start end entries (prompts 0))

(defvar claude-transcript--parsed-files nil
  "Alist (FILE . `claude-transcript--parsed'), most recently used first.")

(defconst claude-transcript--parsed-keep 4 "Files whose parsed entries are kept.")

(defun claude-transcript--file-head (file start)
  "The first bytes of FILE from START: they tell a rewritten file from a grown one."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (ignore-errors (insert-file-contents-literally file nil start (+ start 64)))
    (buffer-string)))

(defun claude-transcript--parsed-for (file size)
  "The cache of FILE, an empty one when it is new, shrank or was rewritten."
  (let* ((attrs (file-attributes file))
         (id (list (file-attribute-inode-number attrs) (file-attribute-device-number attrs)))
         (cell (assoc file claude-transcript--parsed-files))
         (cache (cdr cell)))
    (unless (and cache (equal id (claude-transcript--parsed-id cache))
                 (<= (claude-transcript--parsed-end cache) size)
                 (equal (claude-transcript--parsed-head cache)
                        (claude-transcript--file-head
                         file (claude-transcript--parsed-start cache))))
      (setq cache (claude-transcript--parsed-make :id id)))
    (setq claude-transcript--parsed-files
          (seq-take (cons (cons file cache) (assoc-delete-all file claude-transcript--parsed-files))
                    claude-transcript--parsed-keep))
    cache))

(defun claude-transcript--parsed-add (cache read before)
  "Add READ to CACHE: the bytes after its end, or before its start when BEFORE."
  (let ((entries (car read)))
    (cl-incf (claude-transcript--parsed-prompts cache)
             (seq-count (lambda (entry) (eq (claude-transcript--kind-of entry) 'prompt)) entries))
    (setf (claude-transcript--parsed-entries cache)
          (if before
              (nconc entries (claude-transcript--parsed-entries cache))
            (nconc (claude-transcript--parsed-entries cache) entries)))))

(defun claude-transcript--tail-read (file turns)
  "Return (ENTRIES OFFSET EARLIER) for the last TURNS turns of FILE.

OFFSET is the end of the last complete line, as for `-entries-read'.  EARLIER
is non-nil when turns before ENTRIES exist.  The file is read from the end in
growing chunks until it holds more than TURNS prompts, or the chunk reaches
`claude-transcript--tail-cap' bytes (EARLIER is then non-nil, so the button
stays).  What was parsed before is kept (`claude-transcript--parsed-files'):
a call reads only the bytes appended since, and the earlier ones it still needs."
  (let* ((size (file-attribute-size (file-attributes file)))
         (cache (claude-transcript--parsed-for file size))
         (span 1048576))
    (if (claude-transcript--parsed-start cache)
        (when (< (claude-transcript--parsed-end cache) size)
          (let ((read (claude-transcript--entries-read file (claude-transcript--parsed-end cache))))
            (claude-transcript--parsed-add cache read nil)
            (setf (claude-transcript--parsed-end cache) (cdr read))))
      (let* ((from (claude-transcript--line-after file (max 0 (- size span))))
             (read (if (< from size) (claude-transcript--entries-read file from) (cons nil from))))
        (claude-transcript--parsed-add cache read nil)
        (setf (claude-transcript--parsed-start cache) from
              (claude-transcript--parsed-end cache) (if (< from size) (cdr read) size)
              (claude-transcript--parsed-head cache) (claude-transcript--file-head file from))))
    ;; Earlier bytes, in chunks twice as long, until enough turns or the cap
    (while (and (> (claude-transcript--parsed-start cache) 0)
                (<= (claude-transcript--parsed-prompts cache) turns)
                (< (- size (claude-transcript--parsed-start cache))
                   claude-transcript--tail-cap))
      (setq span (* 2 span))
      (let* ((bound (claude-transcript--parsed-start cache))
             (room (- claude-transcript--tail-cap (- size bound)))
             (from (claude-transcript--line-after file (max 0 (- bound (min span room))))))
        (when (< from bound)
          (claude-transcript--parsed-add cache (claude-transcript--entries-read file from (- bound from)) t))
        (setf (claude-transcript--parsed-start cache) (if (< from bound) from 0)
              (claude-transcript--parsed-head cache)
              (claude-transcript--file-head file (claude-transcript--parsed-start cache)))))
    (let* ((entries (copy-sequence (claude-transcript--parsed-entries cache)))
           (skip (- (claude-transcript--parsed-prompts cache) turns))
           (prompt-p (lambda (entry) (eq (claude-transcript--kind-of entry) 'prompt)))
           (seen 0))
      (when (> skip 0)
        (while (let ((prompt (funcall prompt-p (car entries))))
                 (if (and prompt (= seen skip))
                     nil
                   (when prompt (cl-incf seen))
                   t))
          (pop entries)))
      (list entries (claude-transcript--parsed-end cache)
            (or (> skip 0) (> (claude-transcript--parsed-start cache) 0))))))

(defun claude-transcript--line-after (file pos)
  "The byte offset of FILE after the first newline at or after POS, 0 when POS is
0, or the file's size when no newline follows: where `-entries-read' with ALIGN
starts reading."
  (if (<= pos 0)
      0
    (with-temp-buffer
      (set-buffer-multibyte nil)
      (let ((size (file-attribute-size (file-attributes file)))
            found)
        (while (and (not found) (< pos size))
          (erase-buffer)
          (insert-file-contents-literally file nil pos (min size (+ pos 65536)))
          (goto-char (point-min))
          (if (search-forward "\n" nil t)
              (setq found (+ pos (1- (point))))
            (setq pos (+ pos 65536))))
        (or found size)))))

(defun claude-transcript--prompt-of (file)
  "Return the first prompt of FILE, or nil."
  (when-let* ((entry (seq-find (lambda (entry) (eq (claude-transcript--kind-of entry) 'prompt))
                               (car (claude-transcript--entries-read file 0 262144)))))
    (claude-transcript--text-of (claude-transcript--content-of entry))))

;;;; Finishes

(defun claude-transcript--finish-p (text)
  "Whether TEXT is a task notification or an agent hand-back."
  (string-match-p (concat "\\`[ \n]*\\(?:Another Claude session sent a message:\n\\)?"
                          "<\\(?:task-notification>\\|agent-message from=\"\\)")
                  text))

(defun claude-transcript--xml-field (text tag)
  "Return the contents of the first <TAG> element in TEXT, or nil."
  (and (string-match (format "<%s>\\(\\(?:.\\|\n\\)*?\\)</%s>" tag tag) text)
       (match-string 1 text)))

(defun claude-transcript--parse-finish (text)
  "Return the plist of the task notification or agent hand-back TEXT.
A notification has :task-id, :tool-use-id, :status, :summary, :result, :tokens
and :duration (ms); a hand-back has :from and :report."
  (if (string-match "<agent-message from=\"\\([^\"]*\\)\"[^>]*>" text)
      (let* ((from (match-string 1 text))
             (body (substring text (match-end 0)
                              (string-match "</agent-message>" text (match-end 0))))
             (body (if (string-match "The report follows:\n" body)
                       (substring body (match-end 0))
                     body)))
        (list :from from
              :report (string-trim
                       (replace-regexp-in-string "^  " "" body))))
    (let ((number (lambda (tag)
                    (when-let* ((value (claude-transcript--xml-field text tag)))
                      (string-to-number value)))))
      (list :task-id (claude-transcript--xml-field text "task-id")
            :tool-use-id (claude-transcript--xml-field text "tool-use-id")
            :status (claude-transcript--xml-field text "status")
            :summary (claude-transcript--xml-field text "summary")
            :result (claude-transcript--xml-field text "result")
            :tokens (funcall number "subagent_tokens")
            :duration (funcall number "duration_ms")))))

(defun claude-transcript--widget-click-p (text)
  "Non-nil when TEXT is a widget answer: `[clicked ID on UUID]' or `[set ... on
UUID]'.
Such a record draws nothing as a message: its widget is the rendering."
  (and (stringp text)
       (string-match-p "\\`\\[\\(?:clicked\\|set\\) [^]\n]* on [-[:alnum:]]+\\]" text)))

;; Local commands (/compact and the like) are logged as tagged user text.
;; Tags are found with `string-search' and the input is capped, so no
;; regexp ever backtracks over a huge entry (a lazy `\\(?:.\\|\n\\)*?'
;; did, and hung Emacs).
(defconst claude-transcript--local-command-max 65536
  "Longest local-command entry drawn as a card; longer ones stay plain.")

(defconst claude-transcript--local-command-rows 40
  "Most output lines drawn as rows of a local-command card.")

(defun claude-transcript--tag (text name)
  "The trimmed content of the first <NAME>...</NAME> in TEXT, or nil."
  (let* ((open (format "<%s>" name))
         (start (string-search open text))
         (end (and start (string-search (format "</%s>" name) text (+ start (length open))))))
    (and end (string-trim (substring text (+ start (length open)) end)))))

(defun claude-transcript--local-command (text)
  "The card of the local-command TEXT as (TITLE NOTE . ROWS), else nil."
  (when (and (<= (length text) claude-transcript--local-command-max)
             (string-prefix-p "<command-name>" (string-trim-left text)))
    (let* ((name (claude-transcript--tag text "command-name"))
           (args (claude-transcript--tag text "command-args"))
           (out (or (claude-transcript--tag text "local-command-stdout")
                    (claude-transcript--tag text "local-command-stderr") ""))
           (lines (split-string (replace-regexp-in-string "\e?\\[[0-9;]*m" "" out)
                                "\n" t "[ \t]+")))
      (when name
        (cl-list* (string-trim (concat name " " args)) (car lines)
                  (seq-take (cdr lines) claude-transcript--local-command-rows))))))

(defconst claude-transcript--pasted-regexp
  "<pasted_content\\(?: id=\"[^\"]*\"\\)?>\n?\\(\\(?:.\\|\n\\)*?\\)</pasted_content\\(?: id=\"[^\"]*\"\\)?>"
  "A block of pasted content in a prompt; the closing tag may repeat the id.")

(defun claude-transcript--pasted-split (text)
  "Split TEXT into a list of its own strings and (pasted . BODY) items, in order."
  (let ((pos 0) parts)
    (while (string-match claude-transcript--pasted-regexp text pos)
      (let ((before (substring text pos (match-beginning 0))))
        (unless (string-blank-p before) (push before parts)))
      (push (cons 'pasted (string-trim-right (match-string 1 text) "\n+")) parts)
      (setq pos (match-end 0)))
    (let ((after (substring text pos)))
      (unless (and parts (string-blank-p after)) (push after parts)))
    (nreverse parts)))

(defun claude-transcript--pasted-prose (parts)
  "The user's own words among PARTS, or a stand-in when all of it was pasted."
  (let ((prose (seq-filter #'stringp parts)))
    (if prose
        (mapconcat #'string-trim prose "\n\n")
      "(pasted)")))

(provide 'claude-transcript-read)
;;; claude-transcript-read.el ends here
