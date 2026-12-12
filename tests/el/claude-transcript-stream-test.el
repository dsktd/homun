;;; claude-transcript-stream-test.el --- ERT for claude-transcript-stream.el -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'neomoon-apps)
(neomoon-apps-load)
(require 'neomoon-test-helper)
(require 'claude-transcript)
(require 'claude-transcript-tail)
(require 'neomoon-stage-agent)

(defconst claude-transcript-stream-tests--fixture
  (expand-file-name "claude-transcript-fixture.jsonl"
                    (file-name-directory (or load-file-name buffer-file-name))))

(defun claude-transcript-stream-tests--live (text &optional state)
  "Set the block as the broker's live.json says: TEXT in STATE (default streaming)."
  (claude-transcript-stream-set (list :text text :state (or state "streaming"))))

(defmacro claude-transcript-stream-tests--with (&rest body)
  "BODY with a fresh block state and a main transcript buffer of a copy of the fixture."
  (declare (indent defun))
  `(neomoon-test-with-temp-dir (dir "claude-transcript-stream")
   (let* ((file (expand-file-name "session.jsonl" dir))
          (claude-transcript-projects-directory dir)
          (claude-transcript-stream--text "") (claude-transcript-stream--state 'idle)
          (claude-transcript-stream--drawn t) (claude-transcript-stream--drawn-at 0)
          (claude-bus-dir (file-name-as-directory dir)) (claude-bus-unhandled-count 0)
          (claude-bus--unhandled-seen (make-hash-table :test #'equal))
          (claude-transcript-stream-dir dir)
          (neomoon-clock--clients nil) (neomoon-clock--periods nil))
     (copy-file claude-transcript-stream-tests--fixture file)
     (cl-letf (((symbol-function 'claude-transcript--main-buffer-p) #'always)
               ((symbol-function 'neomoon-clock-register) #'ignore))
       (with-temp-buffer
         (claude-transcript-mode)
         (setq claude-transcript--file file)
         (claude-transcript--render claude-transcript-tail-turns)
         ,@body)))))

(defun claude-transcript-stream-tests--shown ()
  (when-let* ((start (text-property-any (point-min) (point-max) 'claude-transcript-streaming t)))
    (buffer-substring-no-properties
     start (or (next-single-property-change start 'claude-transcript-streaming) (point-max)))))

(ert-deftest claude-transcript-stream-code-fontified-once ()
  "A redraw fontifies only the code block that changed; the finished entry reuses them."
  (claude-transcript-stream-tests--with
    (clrhash claude-transcript-stream--memo)
    (let ((calls 0) (fontify (symbol-function 'claude-transcript--fontify)))
      (cl-letf (((symbol-function 'claude-transcript--fontify)
                 (lambda (&rest args) (cl-incf calls) (apply fontify args))))
        (claude-transcript-stream-tests--live "A\n\n```sh\necho a\n```\n\nB\n")
        (dotimes (i 5)
          (claude-transcript-stream-tests--live
           (format "A\n\n```sh\necho a\n```\n\nB\nmore %d\n" i))
          (setq claude-transcript-stream--drawn-at 0)
          (claude-transcript-stream-tick))
        (should (= 1 calls))))))

(ert-deftest claude-transcript-stream-grows-and-coalesces ()
  "Deltas grow one entry; a redraw waits for the interval; the final message replaces it."
  (claude-transcript-stream-tests--with
    (claude-transcript-stream-tests--live "Hel")
    (claude-transcript-stream-tick)
    (should (string-match-p "Hel" (claude-transcript-stream-tests--shown)))
    (claude-transcript-stream-tests--live "Hello")
    (claude-transcript-stream-tick)            ; inside the interval: not yet
    (should-not (string-match-p "Hello" (claude-transcript-stream-tests--shown)))
    (setq claude-transcript-stream--drawn-at 0)
    (claude-transcript-stream-tick)
    (should (string-match-p "Hello" (claude-transcript-stream-tests--shown)))
    (should (string-match-p (regexp-quote (claude-transcript-speaker)) (claude-transcript-stream-tests--shown)))
    ;; the broker's `done' finishes the block; the next finished entry replaces it
    (claude-transcript-stream-tests--live "Hello" "done")
    (should (eq claude-transcript-stream--state 'done))
    (claude-transcript-stream-landed)
    (setq claude-transcript-stream--drawn-at 0)
    (claude-transcript-stream-tick)
    (should-not (claude-transcript-stream-tests--shown))))

(ert-deftest claude-transcript-stream-interrupt-and-restart ()
  "The broker's idle record (a result, an interrupt, a new session) drops the block."
  (claude-transcript-stream-tests--with
    (claude-transcript-stream-tests--live "half")
    (claude-transcript-stream-tests--live "" "idle")
    (setq claude-transcript-stream--drawn-at 0)
    (claude-transcript-stream-tick)
    (should (eq claude-transcript-stream--state 'idle))
    (should-not (claude-transcript-stream-tests--shown))))

(ert-deftest claude-transcript-stream-finished-entry-replaces-stream-node ()
  "A finished entry fed right after the stream is drawn shows, and a done stream goes."
  (claude-transcript-stream-tests--with
    (dolist (state '("done" "streaming"))
      (claude-transcript-stream-tests--live "Landing text" state)
      (setq claude-transcript-stream--drawn-at 0)
      (claude-transcript-stream-tick)
      (should (claude-transcript-stream-tests--shown))
      (let ((uuid (format "late-%s" state)))
        (claude-transcript-view--insert-entries
         (list `((type . "assistant") (uuid . ,uuid)
                 (timestamp . "2026-11-18T05:00:00.000Z")
                 (message . ((id . ,(concat "m-" uuid))
                             (content . [((type . "text") (text . ,(format "Landed %s." state)))]))))))
        (should (string-match-p (format "Landed %s\\." state) (buffer-string)))
        (when (equal state "done")
          (should-not (claude-transcript-stream-tests--shown))))
      (claude-transcript-stream-tests--live "" "idle")
      (setq claude-transcript-stream--drawn-at 0)
      (claude-transcript-stream-tick))))

(ert-deftest claude-transcript-stream-finished-line-from-file-shows ()
  "The same through the file: the line appended after the stream drew is read and shown."
  (claude-transcript-stream-tests--with
    (claude-transcript-stream-tests--live "Same words" "done")
    (setq claude-transcript-stream--drawn-at 0)
    (claude-transcript-stream-tick)
    ;; the fixture ends in a half-written line: the newline finishes it
    (write-region "\n{\"type\":\"assistant\",\"uuid\":\"a9\",\"timestamp\":\"2026-11-18T05:00:00.000Z\",\"message\":{\"id\":\"m9\",\"content\":[{\"type\":\"text\",\"text\":\"Same words\"}]}}\n"
                  nil file t 'silent)
    (claude-transcript-view--update (current-buffer))
    (should (= 1 (how-many "Same words" (point-min) (point-max))))
    (should-not (claude-transcript-stream-tests--shown))))

(ert-deftest claude-transcript-stream-follows-file ()
  "The desktop feed reads live.json when it starts and when it changes."
  (claude-transcript-stream-tests--with
    (let ((live (expand-file-name "live.json" dir)) callback)
      (write-region "" nil (expand-file-name "stream.jsonl" dir))
      (write-region (format "{\"turn\":1,\"text\":\"new\",\"state\":\"streaming\",\"tool\":\"\",\"at\":%f}"
                            (float-time))
                    nil live)
      (cl-letf (((symbol-function 'file-notify-add-watch)
                 (lambda (_dir _flags fn) (setq callback fn) 'w)))
        (let (claude-transcript-stream--watch)
          (claude-transcript-stream-follow)
          (should (equal claude-transcript-stream--text "new"))
          (write-region (format "{\"turn\":1,\"text\":\"newer\",\"state\":\"streaming\",\"tool\":\"\",\"at\":%f}"
                                (float-time))
                        nil live)
          (funcall callback `(w renamed ,(concat live ".tmp") ,live))
          (should (equal claude-transcript-stream--text "newer")))))))

(ert-deftest claude-transcript-stream-stale-live-is-idle ()
  "A streaming record nobody has written for a while (a dead broker) shows nothing."
  (claude-transcript-stream-tests--with
    (claude-transcript-stream-set
     (list :text "old" :state "streaming" :at (- (float-time) 120)))
    (should (eq claude-transcript-stream--state 'idle))
    (claude-transcript-stream-set (list :text "now" :state "streaming" :at (float-time)))
    (should (eq claude-transcript-stream--state 'streaming))
    (setq claude-transcript-stream--at (- (float-time) 120))
    (claude-transcript-stream-landed)
    (should (eq claude-transcript-stream--state 'idle))))

(ert-deftest claude-transcript-stream-phone-record ()
  "The gateway's live record sets the block."
  (claude-transcript-stream-tests--with
    (claude-transcript-stream-set (list :text "abc" :state "streaming" :at (float-time)))
    (claude-transcript-stream-tick)
    (should (string-match-p "abc" (claude-transcript-stream-tests--shown)))
    (claude-transcript-stream-set '(:text "" :state "idle"))
    (setq claude-transcript-stream--drawn-at 0)
    (claude-transcript-stream-tick)
    (should-not (claude-transcript-stream-tests--shown))))

(ert-deftest claude-transcript-stream-tool-field ()
  "The record's tool is its own field, a segment after the text."
  (claude-transcript-stream-tests--with
    (claude-transcript-stream-set '(:text "Look" :state "streaming" :tool "Bash"))
    (should (equal claude-transcript-stream--text "Look"))
    (should (equal (claude-transcript-stream-segments "Look" "Bash")
                   '((text . "Look") (tool . "Bash"))))
    (should (equal (claude-transcript-stream-segments "∴ hm\x1e\nHi" "")
                   '((think . "hm") (text . "Hi"))))))

(ert-deftest claude-transcript-stream-compact-rows-no-early-header ()
  "Thinking and a running tool draw as the settled compact rows, with no name row
until reply text streams in."
  (claude-transcript-stream-tests--with
    (let ((name (regexp-quote (claude-transcript-speaker))))
      (claude-transcript-stream-set '(:text "∴ " :state "streaming"))
      (claude-transcript-stream-tick)
      (let ((shown (claude-transcript-stream-tests--shown)))
        (should (string-match-p "Thinking" shown))
        (should-not (string-match-p name shown))
        (should-not (string-match-p "∴" shown)))
      (setq claude-transcript-stream--drawn-at 0)
      (claude-transcript-stream-set '(:text "∴ hm\x1e" :state "streaming" :tool "Edit"))
      (claude-transcript-stream-tick)
      (let ((shown (claude-transcript-stream-tests--shown)))
        (should (string-match-p "Thinking" shown))
        (should (string-match-p "✎ Edit" shown))
        (should-not (string-match-p name shown))
        ;; the tool row is one line, as the settled row is
        (should (= 1 (length (seq-filter (lambda (l) (string-match-p "✎ Edit" l))
                                         (split-string shown "\n")))))
        ;; the settled heading, then the live cursor
        (should (equal (string-trim (car (seq-filter (lambda (l) (string-match-p "✎" l))
                                                     (split-string shown "\n"))))
                       (concat (string-trim (claude-transcript--tool-row-bare "Edit")) "▍"))))
      (setq claude-transcript-stream--drawn-at 0)
      (claude-transcript-stream-set '(:text "∴ hm\x1e\nDone." :state "streaming"))
      (claude-transcript-stream-tick)
      (should (string-match-p name (claude-transcript-stream-tests--shown))))))

(ert-deftest claude-transcript-stream-thinking-row-is-the-wisps ()
  "With a wisp to show it, the open thinking block is a blank marked row, not a line."
  (claude-transcript-stream-tests--with
    (let ((claude-transcript-stream-thinking-function #'always))
      (claude-transcript-stream-set '(:text "∴ hm" :state "streaming"))
      (claude-transcript-stream-tick)
      (should-not (string-match-p "Thinking" (claude-transcript-stream-tests--shown)))
      (should (text-property-any (point-min) (point-max) 'claude-transcript-thinking t)))
    (let ((claude-transcript-stream-thinking-function #'ignore))
      (setq claude-transcript-stream--drawn-at 0)
      (claude-transcript-stream-set '(:text "∴ hmm" :state "streaming"))
      (claude-transcript-stream-tick)
      (should (string-match-p "Thinking" (claude-transcript-stream-tests--shown))))))

(ert-deftest claude-transcript-stream-first-delta-has-the-name-row ()
  "From the first delta the entry has the name row the finished message has."
  (claude-transcript-stream-tests--with
    (claude-transcript-stream-tests--live "Hello **bold** world")
    (claude-transcript-stream-tick)
    (let ((shown (claude-transcript-stream-tests--shown)))
      (should (string-match-p (regexp-quote (claude-transcript-speaker)) shown))
      (should-not (string-match-p "streaming" shown)))))

(ert-deftest claude-transcript-stream-drawn-by-a-rerender ()
  "A render of a buffer that already has a root, while a reply streams, draws the
reply: its section is a root of its own, not a child of no parent."
  (claude-transcript-stream-tests--with
    (claude-transcript-stream-tests--live "Still typing")
    (claude-transcript-stream-tick)
    (claude-transcript--render claude-transcript-tail-turns t)
    (should (string-match-p "Still typing" (claude-transcript-stream-tests--shown)))
    ;; once, and a second render keeps it at one
    (claude-transcript--render claude-transcript-tail-turns t)
    (should (= 1 (how-many "Still typing" (point-min) (point-max))))))

(defun claude-transcript-stream-tests--find (text)
  "Position where TEXT starts in the buffer, or nil."
  (save-excursion (goto-char (point-min)) (and (search-forward text nil t) (match-beginning 0))))

(ert-deftest claude-transcript-stream-open-fence-placeholder ()
  "An open drawn fence shows a placeholder, never its source; its close draws it
as the settled renderer does."
  (claude-transcript-stream-tests--with
    (let ((claude-transcript-diagram-renderer nil))
      (claude-transcript-stream-tests--live "Look:\n\n```mermaid\nA --> B\nB --> ")
      (claude-transcript-stream-tick)
      (let ((shown (claude-transcript-stream-tests--shown)))
        (should-not (string-match-p "-->" shown))
        (should (string-match-p "drawing diagram…" shown)))
      (should (claude-transcript-stream-tests--find "drawing diagram…"))
      (should (get-text-property (claude-transcript-stream-tests--find "drawing diagram…")
                                 'claude-transcript-live-spin))
      (claude-transcript-stream-tests--live "Look:\n\n```status\nx")
      (setq claude-transcript-stream--drawn-at 0)
      (claude-transcript-stream-tick)
      (should (string-match-p "drawing…" (claude-transcript-stream-tests--shown)))
      (let ((full "Look:\n\n```mermaid\nA --> B\n```\n"))
        (claude-transcript-stream-tests--live full)
        (setq claude-transcript-stream--drawn-at 0)
        (claude-transcript-stream-tick)
        (let* ((shown (claude-transcript-stream-tests--shown))
               (settled (claude-transcript--fmt-markdown (string-trim full))))
          (should-not (string-match-p "drawing" shown))
          (should (= (how-many "A --> B" (point-min) (point-max))
                     (with-temp-buffer (insert settled) (how-many "A --> B" (point-min) (point-max)))))
          (should (>= (length (split-string shown "\n" t))
                      (length (split-string (string-trim-right settled) "\n" t)))))))))

(ert-deftest claude-transcript-stream-printing-face ()
  "Prose is dim while the reply streams and normal once it is done; blocks are not dimmed."
  (claude-transcript-stream-tests--with
    (claude-transcript-stream-tests--live "Hello there\n\n```sh\nls\n```\n")
    (claude-transcript-stream-tick)
    (let ((prose (claude-transcript-stream-tests--find "Hello"))
          (code (claude-transcript-stream-tests--find "ls")))
      (should (memq 'claude-transcript-printing (ensure-list (get-text-property prose 'face))))
      (should-not (memq 'claude-transcript-printing (ensure-list (get-text-property code 'face)))))
    (claude-transcript-stream-tests--live "Hello there\n\n```sh\nls\n```\n" "done")
    (setq claude-transcript-stream--drawn-at 0)
    (claude-transcript-stream-tick)
    (should-not (memq 'claude-transcript-printing
                      (ensure-list (get-text-property (claude-transcript-stream-tests--find "Hello") 'face))))))

(ert-deftest claude-transcript-stream-partial-field ()
  "The key field comes out of a partial input, truncated or escaped."
  (should (equal (claude-transcript-stream-partial-field "Bash" "{\"command\": \"ls -l") "ls -l"))
  (should (equal (claude-transcript-stream-partial-field "Bash" "{\"command\": \"echo \\\"hi\\\" && x\", \"description\": \"d\"}")
                 "echo \"hi\" && x"))
  (should (equal (claude-transcript-stream-partial-field "Bash" "{\"command\": \"a\\") "a"))
  (should (equal (claude-transcript-stream-partial-field "Bash" "{\"command\": \"a\\u00") "a"))
  (should (equal (claude-transcript-stream-partial-field "Bash" "{\"command\": \"a\\u00e9b\\nc") "aéb\nc"))
  (should (equal (claude-transcript-stream-partial-field "Edit" "{\"file_path\":\"/a/b.el\",\"old") "/a/b.el"))
  (should (equal (claude-transcript-stream-partial-field "Grep" "{\"pattern\": \"fo") "fo"))
  (should (equal (claude-transcript-stream-partial-field "Agent" "{\"description\": \"Do it\"") "Do it"))
  (should-not (claude-transcript-stream-partial-field "Bash" "{\"comm"))
  (should-not (claude-transcript-stream-partial-field "Bash" "{\"command\": "))
  (should-not (claude-transcript-stream-partial-field "Other" "{\"command\": \"x\"}")))

(ert-deftest claude-transcript-stream-spin-tick-skips-an-unchanged-frame ()
  "A tick in the frame of the last one does not wrap or redraw anything."
  (claude-transcript-stream-tests--with
    (let ((claude-transcript-stream--state 'streaming) (claude-transcript-stream--spin-last nil)
          (now 100.0) (wraps 0) (buf (current-buffer)))
      (cl-letf (((symbol-function 'float-time) (lambda (&rest _) now))
                ((symbol-function 'get-buffer-window) (lambda (b &rest _) (eq b buf)))
                ((symbol-function 'claude-transcript-stream--buffer-p) #'always)
                ((symbol-function 'claude-transcript-stream--spin-stop) #'ignore)
                ((symbol-function 'claude-transcript-stream--spin-buffer) (lambda () t))
                ((symbol-function 'claude-transcript--keeping-windows)
                 (lambda (_n thunk) (cl-incf wraps) (funcall thunk))))
        (claude-transcript-stream--spin-tick)
        (setq now 100.05)
        (claude-transcript-stream--spin-tick)
        (should (= wraps 1))
        (setq now 100.2)
        (claude-transcript-stream--spin-tick)
        (should (= wraps 2))))))

(ert-deftest claude-transcript-stream-tool-row-glyph-matches-settled ()
  "A running Read, Glob and MCP row has the glyph the settled row has."
  (claude-transcript-stream-tests--with
    (should (string-prefix-p "📄 " (claude-transcript-stream-tool-row
                                     "Read" "{\"file_path\": \"/a/b.el\"" nil)))
    (should (string-prefix-p "🔍 " (claude-transcript-stream-tool-row
                                     "Glob" "{\"pattern\": \"*.el" nil)))
    (should (string-prefix-p "🧩 " (claude-transcript-stream-tool-row
                                     "mcp__plugin_homun_git__git_log" "" nil)))
    (should (string-prefix-p "🧩 " (claude-transcript-stream-tool-row
                                     "mcp__plugin_neomoon_git__git_log" "" nil)))
    (should (claude-transcript--git-card-p "mcp__plugin_homun_git__git_commit"))
    (should (claude-transcript--git-card-p "mcp__plugin_neomoon_git__homun_land"))
    (should-not (claude-transcript--git-card-p "mcp__plugin_neomoon_git__git_log"))))

(ert-deftest neomoon-stream-bash-row-before-command-has-prompt ()
  "A running Bash row has the $ prompt before its command is known, not the ⚙ fallback."
  (claude-transcript-stream-tests--with
    (let ((row (claude-transcript-stream-tool-row "Bash" "" nil)))
      (should (string-match-p " \\$ " row))
      (should-not (string-match-p "⚙" row)))))

(ert-deftest claude-transcript-bash-row-status ()
  "A settled Bash row ends with the status the other rows have."
  (let ((claude-transcript--results (make-hash-table :test #'equal)))
    (puthash "a" '((content . "x\ny\n")) claude-transcript--results)
    (puthash "b" '((content . "no") (is_error . t)) claude-transcript--results)
    (should (string-match-p "✓ 2 lines\\'" (claude-transcript--fmt-tool "Bash" '((command . "ls")) "a")))
    (should (string-match-p "✗ error\\'" (claude-transcript--fmt-tool "Bash" '((command . "ls")) "b")))
    (should-not (string-match-p "✓" (claude-transcript--fmt-tool "Bash" '((command . "ls")) "c")))))

(ert-deftest claude-transcript-stream-tool-row-same-lines ()
  "The row has the same line count writing, running and settled."
  (claude-transcript-stream-tests--with
    (let ((count (lambda (s) (length (seq-filter (lambda (l) (string-match-p "echo hi" l))
                                                 (split-string s "\n")))))
          shown)
      (claude-transcript-stream-set '(:state "streaming" :tool "Bash"
                                      :tool_input_partial "{\"command\": \"echo hi"))
      (claude-transcript-stream-tick)
      (setq shown (claude-transcript-stream-tests--shown))
      (should (string-match-p "\\$ echo hi" shown))
      (should (string-match-p "▍" shown))
      (should (= 1 (funcall count shown)))
      (setq claude-transcript-stream--drawn-at 0)
      (claude-transcript-stream-set (list :state "streaming" :tool "Bash"
                                          :tool_input_partial "{\"command\": \"echo hi\"}"
                                          :tool_started (- (float-time) 3)))
      (claude-transcript-stream-tick)
      (let ((running (claude-transcript-stream-tests--shown)))
        (should-not (string-match-p "▍" running))
        (should (string-match-p "[⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏] [0-9]+s" running))
        (should (= 1 (funcall count running)))
        (should (= (length (split-string shown "\n" t)) (length (split-string running "\n" t)))))
      (should (= 1 (funcall count (claude-transcript--fmt-tool "Bash" '((command . "echo hi")))))))))

(defconst claude-transcript-stream-tests--reply
  "Intro line with `code` and **bold** and *italic* text, see [docs](https://example.org/a).

## A heading

- first item that is long enough to wrap around the window edge once it gets going
- second item with a path ~/claude/x/y.el and 120ms

1. one
2. two

| Name | Count |
|------|------:|
| lock | 3 |
| draw | 12 |

```elisp
(defun f (x)

  (+ x 1))
```

Between the blocks, more text.

```widgetry
(buttons (now \"Now\") (later \"Later\"))
```

```more
Folded detail.
```

Last paragraph, bare url https://example.org/z and ✓ done"
  "A reply with a heading, lists, a table, code with a blank line, a widget block and links.")

(defun claude-transcript-stream-tests--drawn (text step)
  "The streamed region after TEXT arrived STEP characters at a time, with the patches used."
  (let ((patched 0) (patch (symbol-function 'claude-transcript-tail--patch-stream)))
    (cl-letf (((symbol-function 'claude-transcript-tail--patch-stream)
               (lambda (&rest args) (let ((r (apply patch args))) (when r (cl-incf patched)) r)))
              ;; the name row's clock is the minute now: a run across a minute change differs
              ((symbol-function 'claude-transcript--fmt-time) (lambda (_) "12:00")))
      (claude-transcript-stream-tests--with
        (let ((n 0))
          (while (< n (length text))
            (setq n (min (length text) (+ n step)))
            (claude-transcript-stream-tests--live (substring text 0 n))
            (setq claude-transcript-stream--drawn-at 0)
            (claude-transcript-stream-tick)))
        (let ((start (text-property-any (point-min) (point-max) 'claude-transcript-streaming t)))
          (cons patched
                (buffer-substring start (or (next-single-property-change
                                             start 'claude-transcript-streaming)
                                            (point-max)))))))))

(ert-deftest claude-transcript-stream-patch-walks-no-row-anchor ()
  "A delta patched in place keeps points without the row-anchor walk, which costs its lines."
  (let ((walks 0) (ticks 0) (patched 0)
        (anchor (symbol-function 'neomoon-view--anchor))
        (patch (symbol-function 'claude-transcript-tail--patch-stream)))
    (cl-letf (((symbol-function 'neomoon-view--anchor)
               (lambda (&rest args) (cl-incf walks) (apply anchor args)))
              ((symbol-function 'claude-transcript-tail--patch-stream)
               (lambda (&rest args) (let ((r (apply patch args))) (when r (cl-incf patched)) r))))
      (claude-transcript-stream-tests--with
        (let ((text claude-transcript-stream-tests--reply) (n 0))
          (while (< n (length text))
            (setq n (min (length text) (+ n 7)))
            (claude-transcript-stream-tests--live (substring text 0 n))
            (setq claude-transcript-stream--drawn-at 0)
            (cl-incf ticks)
            (claude-transcript-stream-tick)))
        ;; the slow path walks once a tick; a patched tick walks none
        (should (> patched 0))
        (should (<= walks (1+ (- ticks patched))))))))

(ert-deftest claude-transcript-stream-append-equals-full-render ()
  "Streaming a reply delta by delta draws what one full render draws, text and properties."
  (let ((whole (claude-transcript-stream-tests--drawn claude-transcript-stream-tests--reply
                                                      (length claude-transcript-stream-tests--reply))))
    (dolist (step '(1 3 7 40))
      (let ((got (claude-transcript-stream-tests--drawn claude-transcript-stream-tests--reply step)))
        (should (> (car got) 0))
        (should (equal-including-properties (cdr whole) (cdr got)))))))
