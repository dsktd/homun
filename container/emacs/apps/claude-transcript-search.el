;;; claude-transcript-search.el --- Search of a session file -*- coding: utf-8; lexical-binding: t -*-

;; SPDX-License-Identifier: Unlicense

;;; Commentary:

;; Search of a session file.  Split from claude-transcript.el.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'seq)
(require 'subr-x)
(require 'neomoon-dir)
(require 'neomoon-data)
(require 'neomoon-layout)
(require 'consult)
(require 'claude-transcript-read)

(defvar claude-transcript--file)
(defvar claude-transcript--turns)
(defvar claude-transcript--speaker)
(defvar claude-transcript-follow)
(defvar claude-agent-name)
(defvar claude-transcript-view--model)
(declare-function claude-transcript-node-kind "claude-transcript-model")
(declare-function claude-transcript-model-node-list "claude-transcript-model")
(declare-function claude-transcript-view-turn-region "claude-transcript-view")
(declare-function claude-transcript-view-reveal-turn "claude-transcript-view")
(declare-function claude-transcript--fmt-time "claude-transcript")
(declare-function claude-transcript--render "claude-transcript")
(declare-function claude-transcript--keeping-view "claude-transcript")
(declare-function claude-transcript--content-of "claude-transcript-read")
(declare-function claude-transcript--kind-of "claude-transcript-read")

(defun claude-transcript-search--after (text query)
  "Return up to 25 characters of TEXT after the first match of QUERY."
  (let ((case-fold-search t))
    (when-let* ((start (string-search (downcase query) (downcase text))))
      (string-trim (substring text (+ start (length query))
                              (min (length text) (+ start (length query) 25)))))))

(defun claude-transcript-search--lines (lines query)
  "Return the candidates of LINES, rows `offset:line' of ripgrep, for QUERY.
Each candidate carries its hit in the property `claude-transcript-hit'."
  (let (cands)
    (dolist (row lines)
      (when (string-match "\\`\\([0-9]+\\):" row)
        (dolist (hit (claude-transcript-search--hits
                      (substring row (match-end 0))
                      (string-to-number (match-string 1 row))
                      query))
          (push (propertize (concat (plist-get hit :time) "  "
                                    (propertize (format "%-8s" (plist-get hit :who))
                                                'face 'claude-transcript-tool-name)
                                    " " (plist-get hit :snippet))
                            'claude-transcript-hit hit)
                cands))))
    (nreverse cands)))

(defvar claude-transcript-search--current nil
  "The string the running ripgrep searches for.")

(defun claude-transcript-search--builder (file)
  "Return the consult command line builder for searching FILE."
  (lambda (input)
    (pcase-let ((`(,query . _) (consult--command-split input)))
      (setq claude-transcript-search--current query)
      (unless (string-empty-p query)
        (list "rg" "--no-config" "--byte-offset" "--no-heading" "--no-filename"
              "--fixed-strings" "--ignore-case" "--max-count" "1000"
              "-e" query "--" file)))))

(defun claude-transcript-search--locate (hit turns query)
  "Return (BEG . END) of HIT, TURNS from the end, in the current buffer, or nil.
The turn must be rendered.  Folded parts of it are opened when needed."
  (let* ((turn (let ((prompts (seq-filter (lambda (n) (eq (claude-transcript-node-kind n) 'prompt))
                                          (claude-transcript-model-node-list
                                           claude-transcript-view--model))))
                 (nth (max 0 (- (length prompts) turns)) prompts)))
         (case-fold-search t)
         (after (plist-get hit :after))
         ;; The text after the match tells the hits of a turn apart
         (long (and after (not (string-empty-p after))
                    (concat (regexp-quote query) "[ \t\n]*"
                            (mapconcat #'regexp-quote (split-string after) "[ \t\n]+"))))
         found)
    (dotimes (_ 2)
      (unless found
        (dolist (re (delq nil (list long (regexp-quote query))))
          (unless found
            (pcase-let ((`(,start . ,end) (claude-transcript-view-turn-region turn)))
              (goto-char start)
              (when (re-search-forward re end t)
                (setq found (cons (match-beginning 0)
                                  (+ (match-beginning 0) (length query))))))))
        (unless found
          (claude-transcript-view-reveal-turn turn))))
    found))

(defun claude-transcript-search--show (hit query &optional load)
  "Show HIT in the current transcript buffer and pulse the match.
Turns that are not rendered are loaded when LOAD is non-nil.  Return non-nil
when the match is shown."
  (let ((turns (1+ (claude-transcript-search--turns-after
                    claude-transcript--file (plist-get hit :offset)))))
    (when (or load (<= turns claude-transcript--turns))
      (when (> turns claude-transcript--turns)
        (claude-transcript--keeping-view (claude-transcript--render turns)))
      (when-let* ((found (claude-transcript-search--locate hit turns query)))
        (goto-char (car found))
        (pulse-momentary-highlight-region (car found) (cdr found))
        t))))

(defun claude-transcript-search--state (buffer window)
  "Return the consult state function previewing hits in BUFFER shown in WINDOW.
Only hits in rendered turns are previewed: loading older turns is too slow to
do on every move."
  (let ((origin (with-current-buffer buffer (point)))
        (start (window-start window)))
    (lambda (action cand)
      (when (and (eq action 'preview) (window-live-p window))
        (with-selected-window window
          (with-current-buffer buffer
            (let ((hit (and cand (get-text-property 0 'claude-transcript-hit cand))))
              (if (and hit (claude-transcript-search--show hit (plist-get hit :query)))
                  (neomoon-layout-point window (point))
                (goto-char origin)
                (neomoon-layout-point window nil start)))))))))

;;;###autoload
(defun claude-transcript-search ()
  "Search the whole session file with ripgrep and jump to a hit.
Candidates narrow as you type and move the transcript to the match when it is
in the rendered turns; RET loads older turns when it must."
  (interactive)
  (unless claude-transcript--file
    (user-error "Not in a transcript buffer"))
  (unless (executable-find "rg")
    (user-error "ripgrep (rg) is not on the exec path"))
  (let* ((buffer (current-buffer))
         (file claude-transcript--file)
         (cand (consult--read
                (consult--process-collection (claude-transcript-search--builder file)
                  :coding 'utf-8-unix
                  :transform (consult--async-transform
                              (lambda (lines)
                                (claude-transcript-search--lines
                                 lines claude-transcript-search--current))))
                :prompt "Search transcript: "
                :lookup #'consult--lookup-member
                :state (claude-transcript-search--state buffer (selected-window))
                :initial (thing-at-point 'symbol t)
                :require-match t
                :category 'claude-transcript-hit
                :history '(:input claude-transcript-search-history)
                :sort nil)))
    (when-let* ((hit (and cand (get-text-property 0 'claude-transcript-hit cand))))
      (setq claude-transcript-follow 'paused)
      (claude-transcript-search--show hit (plist-get hit :query) t))))

(defun claude-transcript-search--strings (value)
  "Return the string values in VALUE, a parsed JSON value, keys left out."
  (cond ((stringp value) (list value))
        ((vectorp value) (mapcan #'claude-transcript-search--strings (append value nil)))
        ((consp value) (mapcan (lambda (pair) (claude-transcript-search--strings (cdr pair)))
                               value))))

(defun claude-transcript-search--texts (entry &optional only-text)
  "Return (WHO . TEXT) for each piece of visible text in ENTRY.
With ONLY-TEXT, only what the user and the assistant wrote: no tool input,
tool result or system note."
  (let* ((kind (claude-transcript--kind-of entry))
         (content (claude-transcript--content-of entry))
         (you (if (eq kind 'prompt) "You" "Note")))
    (cond
     ((memq kind '(nil hidden noop)) nil)
     ((and only-text (eq kind 'system)) nil)
     ((eq kind 'system)
      (list (cons "System" (or (alist-get 'content entry) ""))))
     ((stringp content) (list (cons you content)))
     ((vectorp content)
      (delq nil
            (mapcar
             (lambda (block)
               (let ((type (alist-get 'type block)))
                 (cond
                  ((equal type "text")
                   (cons (if (eq kind 'assistant)
                             (or (and claude-transcript--speaker
                                      (substring-no-properties claude-transcript--speaker))
                                 claude-agent-name)
                           you)
                         (alist-get 'text block)))
                  ((and only-text (member type '("tool_use" "tool_result"))) nil)
                  ((equal type "tool_use")
                   (cons (alist-get 'name block)
                         (string-join (claude-transcript-search--strings
                                       (alist-get 'input block))
                                      " ")))
                  ((equal type "tool_result")
                   (cons "result"
                         (string-join (claude-transcript-search--strings
                                       (alist-get 'content block))
                                      " "))))))
             content)))
     (t nil))))

(defun claude-transcript-search--snippet (text query)
  "Return a one-line snippet of TEXT around the first match of QUERY, or nil.
The match has the face `claude-transcript-search-match'."
  (let ((case-fold-search t))
    (when-let* ((start (string-search (downcase query) (downcase text))))
      (let* ((end (+ start (length query)))
             (from (max 0 (- start 40)))
             (to (min (length text) (+ end 80)))
             (snippet (concat (and (> from 0) "…")
                              (substring text from start)
                              (propertize (substring text start end)
                                          'face 'claude-transcript-search-match)
                              (substring text end to)
                              (and (< to (length text)) "…"))))
        (replace-regexp-in-string "[ \t\n\r]+" " " snippet)))))

(defun claude-transcript-search--hits (line offset query &optional only-text)
  "Return the hits of QUERY in the JSONL LINE that starts at byte OFFSET.
ONLY-TEXT as in `claude-transcript-search--texts'."
  (when-let* ((entry (ignore-errors
                       (neomoon-data-json line))))
    (delq nil
          (mapcar (lambda (text)
                    (when-let* ((snippet (and (stringp (cdr text))
                                              (claude-transcript-search--snippet
                                               (cdr text) query))))
                      (list :offset offset
                            :stamp (alist-get 'timestamp entry)
                            :time (claude-transcript--fmt-time (alist-get 'timestamp entry))
                            :who (car text)
                            :snippet snippet
                            :query query
                            :after (claude-transcript-search--after (cdr text) query))))
                  (claude-transcript-search--texts entry only-text)))))

(defun claude-transcript-search--prompt-p (line)
  "Non-nil when the JSONL LINE (a string) is a prompt of the user."
  (and (string-match-p "\"type\": ?\"user\"" line)
       (not (string-match-p "\"type\": ?\"tool_result\"" line))
       (when-let* ((entry (ignore-errors
                            (neomoon-data-json (decode-coding-string line 'utf-8)))))
         (eq (claude-transcript--kind-of entry) 'prompt))))

(defun claude-transcript-search--turns-after (file offset)
  "Return how many prompts FILE has after the line that starts at OFFSET."
  (let ((count 0))
    (with-temp-buffer
      (insert-file-contents-literally file nil offset)
      (forward-line 1)
      (while (re-search-forward "\"type\": ?\"user\"" nil t)
        (when (claude-transcript-search--prompt-p
               (buffer-substring-no-properties (line-beginning-position) (line-end-position)))
          (cl-incf count))
        (forward-line 1)))
    count))

(provide 'claude-transcript-search)
;;; claude-transcript-search.el ends here
