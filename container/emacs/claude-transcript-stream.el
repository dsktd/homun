;;; claude-transcript-stream.el --- The reply being written, live in the transcript -*- lexical-binding: t -*-

;; A headless Manager's broker folds the text deltas of its stream into
;; ~/claude/.services/manager/stream/live.json.  The transcript buffer itself follows the
;; session file, which only gets finished messages; this file adds one "streaming" entry at
;; the transcript's live position that grows with that block and goes once the finished
;; message lands (or the turn ends, is interrupted or the session restarts).
;;
;; Two feeds set the same state: on the desktop a file watch on live.json; on the phone the
;; Neomoon gateway sends the same record (`claude-transcript-stream-set').  Redraws run on
;; `neomoon-clock', at most once per `claude-transcript-stream-interval' seconds.  Every other
;; record is drawn by the transcript from the session file.

;;; Code:

(require 'claude-transcript-faces)
(require 'neomoon-paths)
(require 'neomoon-sched)

(require 'cl-lib)
(require 'subr-x)
(require 'filenotify)
(require 'neomoon-clock)

(declare-function claude-transcript-tail-sync "claude-transcript-tail")
(declare-function claude-transcript--keeping-windows "claude-transcript")
(declare-function claude-transcript--main-buffer-p "claude-transcript")
(declare-function claude-errwatch-record "claude-errwatch")
(declare-function claude-transcript--fmt-tool "claude-transcript-tools")
(declare-function claude-transcript--tool-row "claude-transcript-toolrows")
(declare-function claude-transcript--tool-row-bare "claude-transcript-toolrows")
(declare-function neomoon-activity-tick "neomoon-activity")
(declare-function neomoon-activity-running-visible-p "neomoon-activity")
(declare-function claude-transcript--row "claude-transcript-faces")
(declare-function neomoon-view-region "neomoon-view")
(defvar claude-transcript-phone)

(defvar claude-transcript-stream-dir (neomoon-service-file "manager/stream/")
  "The Manager's headless stream directory (stream.jsonl, turns).")

(defvar claude-transcript-stream-interval 0.1
  "Seconds between redraws of the streaming entry: at most 10 per second.")

(defcustom claude-transcript-stream-linger 9
  "Seconds a finished block stays shown when no finished entry replaces it." :type 'number :group 'claude-transcript)

(defvar claude-transcript-stream-chars 6000 "Characters of the block in progress shown.")

(defvar claude-transcript-stream-stale 30
  "Seconds after which a streaming live.json nobody updates counts as idle.")

;;;; State

(defvar claude-transcript-stream--text "" "The block being written.")
(defvar claude-transcript-stream--tool "" "The open tool call's name, else \"\".")
(defvar claude-transcript-stream--tool-input "" "The open tool's input JSON as far as it streamed.")
(defvar claude-transcript-stream--tool-started nil "Epoch seconds the open tool began to run, or nil.")
(defvar claude-transcript-stream--state 'idle "idle, streaming or done.")
(defvar claude-transcript-stream--done-at nil "When the block finished.")
(defvar claude-transcript-stream--at nil "When the newest delta was written (sender's clock).")
(defvar claude-transcript-stream--drawn nil "Non-nil when the buffers need no redraw.")
(defvar claude-transcript-stream--drawn-at 0 "When the entry was last drawn.")
(defvar claude-transcript-stream--cost 0.0 "Seconds the last redraw took.")
(defvar claude-transcript-stream--memo (make-hash-table :test #'equal)
  "The reply's code blocks as formatted, so a redraw fontifies only the block that
grows.")
(defvar claude-transcript-stream-latency nil
  "Seconds from the newest delta's arrival to its redraw, at the last
redraw (phone: from the gateway's fold).")

(defvar claude-transcript-stream-change-hook nil
  "Functions called with the block's new STATE (idle, streaming, done) and TEXT.
An app follows the reply as it arrives through it (the Manager's wisp).")

(defvar claude-transcript-stream-drawn-hook nil
  "Functions called, in the transcript buffer, after it drew the streaming entry.
An app that follows where the text lands uses it (the Manager's wisp).")

(defun claude-transcript-stream--change(text state &optional at tool input started)
  "Set the block to TEXT and the open TOOL in STATE (AT: when its newest part was
written) and ask for a redraw.  INPUT is the tool's partial input JSON, STARTED
when it began to run."
  (unless (and (equal text claude-transcript-stream--text) (eq state claude-transcript-stream--state)
               (equal (or tool "") claude-transcript-stream--tool)
               (equal (or input "") claude-transcript-stream--tool-input)
               (equal started claude-transcript-stream--tool-started))
    (when (eq state 'idle) (clrhash claude-transcript-stream--memo))
    (setq claude-transcript-stream--text text
          claude-transcript-stream--tool (or tool "")
          claude-transcript-stream--tool-input (or input "")
          claude-transcript-stream--tool-started started
          claude-transcript-stream--done-at (and (eq state 'done) (float-time))
          claude-transcript-stream--state state
          claude-transcript-stream--at (or at (float-time))
          claude-transcript-stream--drawn nil)
    (run-hook-with-args 'claude-transcript-stream-change-hook state text)
    (claude-transcript-stream--wake)))

;;;; The live record

(defvar claude-transcript-stream--watch nil)

(defun claude-transcript-stream--file ()
  (expand-file-name "live.json" claude-transcript-stream-dir))

(defun claude-transcript-stream--read ()
  "Show the broker's live.json."
  (when-let* ((json (ignore-errors
                      (with-temp-buffer
                        (insert-file-contents (claude-transcript-stream--file))
                        (json-parse-buffer :object-type 'plist)))))
    (claude-transcript-stream-set json)))

(defun claude-transcript-stream--headless-p ()
  "Non-nil unless the role's session-mode says terminal: no broker writes then."
  (let ((mode (expand-file-name "../session-mode" claude-transcript-stream-dir)))
    (or (not (file-readable-p mode))
        (equal "headless" (string-trim (with-temp-buffer (insert-file-contents mode)
                                                         (buffer-string)))))))

(defun claude-transcript-stream-follow ()
  "Follow the Manager's live.json, when it runs headless.  The broker replaces the
file by rename, so the watch is on its directory."
  (when (and (not claude-transcript-stream--watch)
             (not (bound-and-true-p claude-transcript-phone))
             (claude-transcript-stream--headless-p)
             (file-readable-p (expand-file-name "stream.jsonl" claude-transcript-stream-dir)))
    (setq claude-transcript-stream--watch
          (file-notify-add-watch
           claude-transcript-stream-dir '(change)
           (lambda (event)
             (pcase (file-name-nondirectory (car (last event)))
               ("live.json" (claude-transcript-stream--read))
               ;; A broker from before live.json: the stream moving is all there is to show
               ("stream.jsonl" (unless (file-exists-p (claude-transcript-stream--file))
                                 (claude-transcript-stream-set '(:text "streaming…" :state "done"))))))))
    (claude-transcript-stream--read)))

(defun claude-transcript-stream-set (data)
  "Show the live record DATA, a plist (:text :state :tool :at): the broker's, or
the gateway's copy of it on the phone."
  (when (and (equal (plist-get data :state) "streaming")
             (numberp (plist-get data :at))
             (> (- (float-time) (plist-get data :at)) claude-transcript-stream-stale))
    ;; A broker that died mid-reply leaves "streaming" behind: nothing writes any more
    (setq data (list :state "idle")))
  (claude-transcript-stream--change
   (or (plist-get data :text) "")
   (pcase (plist-get data :state) ("streaming" 'streaming) ("done" 'done) (_ 'idle))
   (plist-get data :at)
   (plist-get data :tool)
   (let ((input (plist-get data :tool_input_partial))) (and (stringp input) input))
   (let ((started (plist-get data :tool_started))) (and (numberp started) started))))

(defconst claude-transcript-stream--key-fields
  '(("Bash" . "command") ("Edit" . "file_path") ("MultiEdit" . "file_path")
    ("Write" . "file_path") ("Read" . "file_path") ("NotebookEdit" . "notebook_path")
    ("Grep" . "pattern") ("Glob" . "pattern") ("Agent" . "description") ("SendMessage" . "to")
    ("WebFetch" . "url") ("WebSearch" . "query"))
  "The input field a running tool's row shows, by tool name.")

(defun claude-transcript-stream-partial-field (name partial)
  "The key field of tool NAME read from PARTIAL, or nil.
PARTIAL is the input JSON as far as it came.  Lenient: a string cut short gives
what there is, an escape cut in two is left off."
  (when-let* ((key (cdr (assoc name claude-transcript-stream--key-fields)))
              ((string-match (concat "\"" key "\"[ \t\n]*:[ \t\n]*\"") partial)))
    (let ((i (match-end 0)) (n (length partial)) (out nil) (done nil))
      (while (and (< i n) (not done))
        (let ((c (aref partial i)))
          (cond
           ((eq c ?\") (setq done t))
           ((/= c ?\\) (push c out) (cl-incf i))
           ((>= (1+ i) n) (setq done t))
           (t (let ((e (aref partial (1+ i))))
                (cond
                 ((eq e ?u)
                  (if (and (<= (+ i 6) n)
                           (string-match-p "\\`[0-9a-fA-F]\\{4\\}\\'" (substring partial (+ i 2) (+ i 6))))
                      (progn (push (string-to-number (substring partial (+ i 2) (+ i 6)) 16) out)
                             (cl-incf i 6))
                    (setq done t)))
                 (t (push (pcase e (?n ?\n) (?t ?\t) (?r ?\r) (?b ?\b) (?f ?\f) (_ e)) out)
                    (cl-incf i 2))))))))
      (concat (nreverse out)))))

(defun claude-transcript-stream-segments (text tool)
  "The block TEXT and the open TOOL as segments, in order.
A segment is (text . STRING), (think . STRING) or (tool . NAME).
The broker starts a thinking block with \"∴ \" and ends it with a record
separator; whatever follows is reply text.  Without it thinking runs on."
  (let (segments)
    (dolist (piece (split-string text "\x1e"))
      (let* ((at (string-match "\\(?:\\`\\|\n\\)∴ " piece))
             (before (string-trim (if at (substring piece 0 at) piece)))
             (think (and at (string-trim (substring piece (match-end 0))))))
        (unless (string-empty-p before) (push (cons 'text before) segments))
        (when think (push (cons 'think think) segments))))
    (unless (member tool '(nil "")) (push (cons 'tool tool) segments))
    (nreverse segments)))

;;;; Drawing

(defun claude-transcript-stream--buffer-p ()
  "Non-nil when the current buffer shows the reply being written."
  (and (claude-transcript-buffer-p)
       (or (bound-and-true-p claude-transcript-phone) (claude-transcript--main-buffer-p))))

(defun claude-transcript-stream--entry ()
  "The block as an `assistant' entry, as the transcript file will hold it, or nil
when empty."
  (let ((text (mapconcat #'cdr (cl-remove 'tool (claude-transcript-stream-segments
                                                  claude-transcript-stream--text "")
                                          :key #'car)
                         "\n")))
    (unless (or (eq claude-transcript-stream--state 'idle) (string-empty-p text))
      `((type . "assistant") (uuid . "streaming")
        (timestamp . ,(format-time-string "%FT%TZ" nil t))
        (message . ((content . [((type . "text")
                                 (text . ,(substring text (max 0 (- (length text)
                                                                    claude-transcript-stream-chars)))))])))))))

(defun claude-transcript-stream-draw ()
  "Put the streaming entry of the current buffer at its live position.
It is drawn by the code that draws the finished message, so name row, faces and
markdown are the same from the first delta; the swap changes nothing visible."
  (claude-transcript-tail-sync))

(defun claude-transcript-stream-landed ()
  "A finished entry landed in the transcript: the block it replaces is dropped."
  (when (or (eq claude-transcript-stream--state 'done)
            ;; a streaming block nobody feeds any more (its broker died) goes too
            (and (eq claude-transcript-stream--state 'streaming)
                 claude-transcript-stream--at
                 (> (- (float-time) claude-transcript-stream--at) claude-transcript-stream-stale)))
    (clrhash claude-transcript-stream--memo)
    (setq claude-transcript-stream--text "" claude-transcript-stream--tool ""
          claude-transcript-stream--tool-input "" claude-transcript-stream--tool-started nil
          claude-transcript-stream--state 'idle
          claude-transcript-stream--drawn nil)))

(defun claude-transcript-stream--redraw ()
  (let ((now (float-time)))
    (setq claude-transcript-stream--drawn t claude-transcript-stream--drawn-at now
          claude-transcript-stream-latency (and claude-transcript-stream--at
                                                (- now claude-transcript-stream--at)))
    (dolist (buffer (buffer-list))
      (with-current-buffer buffer
        (when (claude-transcript-stream--buffer-p)
          (condition-case err
              (progn (claude-transcript--keeping-windows 0 #'claude-transcript-stream-draw)
                     (run-hooks 'claude-transcript-stream-drawn-hook))
            (error
             (when (fboundp 'claude-errwatch-record)
               (claude-errwatch-record "error" "claude-transcript-stream--redraw" err))
             (message "live reply failed to draw in %s: %s"
                      (buffer-name) (error-message-string err))))))))
  (claude-transcript-stream--spin-ensure))

(defun claude-transcript-stream-tick (&optional _snap)
  "Redraw when the block changed and the interval passed; non-nil while there is
more to draw."
  (when (and (eq claude-transcript-stream--state 'done)
             (> (- (float-time) claude-transcript-stream--done-at) claude-transcript-stream-linger))
    (claude-transcript-stream-landed))
  (unless claude-transcript-stream--drawn
    ;; Frame budget: wait three times the last redraw's cost at least, so a slow
    ;; redraw never takes more than a quarter of the time.
    (when (>= (- (float-time) claude-transcript-stream--drawn-at)
              (max claude-transcript-stream-interval (* 3 claude-transcript-stream--cost)))
      (let ((start (float-time)))
        (claude-transcript-stream--redraw)
        (setq claude-transcript-stream--cost (- (float-time) start)))))
  (or (not claude-transcript-stream--drawn) (eq claude-transcript-stream--state 'done)))

;;;; The running tool's row

(defconst claude-transcript-stream--spinner-frames ["⠋" "⠙" "⠹" "⠸" "⠼" "⠴" "⠦" "⠧" "⠇" "⠏"])

;; On Neomacs the spinner is a shader surface (iTime turns it; offscreen it pauses), so the timer
;; only writes the elapsed seconds, once a second.  GNU Emacs and the phone keep the braille text.

(defvar claude-transcript-stream-spin-interval 0.125 "Seconds between spinner frames (8 a second) drawn as text.")
(defvar claude-transcript-stream-spin-interval-gpu 1.0 "Seconds between ticks when a surface turns the spinner: only the seconds change.")
(defvar claude-transcript-stream--spin-timer nil "The one timer of every spinner.")
(defvar claude-transcript-stream--spin-last nil "The frame (1/8 s) of the last tick that turned a spinner.")
(defvar-local claude-transcript-stream--spin-overlays nil "The overlays showing spinner frames.")
(defvar claude-transcript-stream--surface nil "The spinner's surface, (COLOUR SIZE . ID), or nil.")
(defvar claude-transcript-stream--display-updates 0 "Overlay `display' values the spinner has set (for tests).")

(declare-function neomacs-surface-create "neomacs-surface")
(declare-function neomacs-surface-destroy "neomacs-surface")
(declare-function neomoon-has "neomoon-host")
(defvar neomoon-neomacs-fx)

(defconst claude-transcript-stream--spinner-shader
  "fn mainImage(fragCoord: vec2<f32>) -> vec4<f32> {
  let p = (fragCoord / u.iResolution.xy - vec2<f32>(0.5)) * 2.0;
  let r = length(p);
  let turn = fract(atan2(p.y, p.x) / 6.2831853 + u.iTime * 1.1);
  let ring = smoothstep(0.17, 0.05, abs(r - 0.62));
  let a = ring * pow(1.0 - turn, 1.5);
  return vec4<f32>(cfg() * a, a);
}"
  "The spinner: a ring with a fading tail that goes round with `iTime'.")

(defun claude-transcript-stream--gpu-p ()
  "Non-nil when the spinner can be a shader surface."
  (and (bound-and-true-p neomoon-neomacs-fx) (fboundp 'neomacs-surface-create)
       (display-graphic-p) (require 'neomoon-host nil t) (neomoon-has 'gpu-fx)))

(defun claude-transcript-stream--spin-period ()
  "Seconds between ticks of the spinner timer."
  (if (claude-transcript-stream--gpu-p)
      claude-transcript-stream-spin-interval-gpu
    claude-transcript-stream-spin-interval))

(defun claude-transcript-stream--surface-retire ()
  "Destroy the spinner's surface a moment later, so redisplay shows the next."
  (when-let* ((cur claude-transcript-stream--surface))
    (setq claude-transcript-stream--surface nil)
    (let ((id (cddr cur)))
      (neomoon-sched-after-idle 0.3 (lambda () (ignore-errors (neomacs-surface-destroy id)))
                                (cons 'stream-surface id)))))

(defun claude-transcript-stream--surface-display ()
  "The `display' spec of the spinner's surface, made when missing; nil without one."
  (let ((colour (or (ignore-errors (face-foreground 'claude-transcript-tool nil t)) "#ffffff"))
        (size (frame-char-height)))
    (unless (and claude-transcript-stream--surface
                 (equal (car claude-transcript-stream--surface) colour)
                 (eql (cadr claude-transcript-stream--surface) size))
      (claude-transcript-stream--surface-retire)
      (when-let* ((rgb (color-name-to-rgb colour))
                  (id (ignore-errors
                        (neomacs-surface-create
                         :width size :height size :animate t
                         :shader (concat (format "fn cfg() -> vec3<f32> { return pow(vec3<f32>(%.4f, %.4f, %.4f), vec3<f32>(2.2)); }\n"
                                                 (nth 0 rgb) (nth 1 rgb) (nth 2 rgb))
                                         claude-transcript-stream--spinner-shader)))))
        (setq claude-transcript-stream--surface (cons colour (cons size id)))))
    (when-let* ((cur claude-transcript-stream--surface))
      (list 'surface :id (cddr cur) :width (cadr cur) :height (cadr cur) :ascent 'center))))

(defun claude-transcript-stream--frame ()
  "The spinner glyph: the surface on Neomacs, else the current braille frame."
  (if-let* (((claude-transcript-stream--gpu-p))
            (spec (claude-transcript-stream--surface-display)))
      (propertize " " 'display spec)
    (aref claude-transcript-stream--spinner-frames
          (mod (floor (* (float-time) 8)) (length claude-transcript-stream--spinner-frames)))))

(defun claude-transcript-stream--spin-text (started)
  "The spinner and the seconds since STARTED."
  (let ((glyph (claude-transcript-stream--frame))
        (secs (format " %ds" (max 0 (floor (- (float-time) started))))))
    (if (get-text-property 0 'display glyph)
        (concat glyph (format "%-6s" secs))
      (format "%-8s" (concat glyph secs)))))

(defun claude-transcript-stream-tool-row (name input started)
  "The heading of the open tool NAME, as the settled row draws it.
INPUT is the partial input JSON.  While it streams a block cursor ends the row;
once the tool runs (STARTED) a spinner and the seconds sit in the right column."
  (let* ((field (claude-transcript-stream-partial-field name input))
         (key (cdr (assoc name claude-transcript-stream--key-fields)))
         (alist (and field key
                     (list (cons (intern key) (replace-regexp-in-string "\n" " " field)))))
         (row (if (equal name "Bash")
                  ;; The prompt row from the first moment, as settled, not the ⚙ fallback
                  (claude-transcript--fmt-tool name (or alist '((command . ""))))
                (or (claude-transcript--tool-row name alist nil)
                    (claude-transcript--tool-row-bare name)
                    (claude-transcript--fmt-tool name alist)))))
    (concat row
            (claude-transcript--row
             (if started
                 (concat (propertize " " 'display '(space :align-to (- right 10)))
                         (propertize (claude-transcript-stream--spin-text started)
                                     'claude-transcript-live-spin t 'face 'claude-transcript-tool))
               (propertize "▍" 'face 'claude-transcript-tool))
             (or (car (get-text-property 0 'claude-transcript-row row)) 'default)))))

(defconst claude-transcript-stream--drawn-kinds
  '("mermaid" "widgetry" "widgetry-demo" "stage" "status" "result" "choice" "steps"
    "compare" "progress")
  "The fence languages drawn as a block: not shown as source while they are open.")

(defun claude-transcript-stream-split-open (text)
  "Split TEXT into (HEAD . LANGUAGE): HEAD without a trailing fence still open.
LANGUAGE is the fence's when it is of a drawn kind, else nil and HEAD is TEXT."
  (let ((pos 0) open)
    (while (string-match "^[ \t]*```\\([[:alnum:]_+-]*\\)[^\n]*\\(?:\n\\|\\'\\)" text pos)
      (setq open (if open nil (cons (match-beginning 0) (match-string 1 text)))
            pos (match-end 0)))
    (if (and open (member (cdr open) claude-transcript-stream--drawn-kinds))
        (cons (string-trim-right (substring text 0 (car open))) (cdr open))
      (cons text nil))))

(defun claude-transcript-stream-draw-row (language)
  "The one-line placeholder for an open fence of LANGUAGE."
  (let ((label (if (equal language "mermaid") "drawing diagram…" "drawing…")))
    (propertize (concat " " (aref claude-transcript-stream--spinner-frames 0) " " label)
                'face 'claude-transcript-printing 'claude-transcript-live-spin label)))

(defun claude-transcript-stream--spin-buffer ()
  "Show the spinner frames in this buffer's stream row; non-nil when it has any."
  (when-let* ((region (neomoon-view-region 'stream)))
    (let ((old claude-transcript-stream--spin-overlays) (pos (car region)) found kept)
      (while (setq pos (text-property-not-all pos (point-max) 'claude-transcript-live-spin nil))
        (let* ((what (get-text-property pos 'claude-transcript-live-spin))
               (end (or (next-single-property-change pos 'claude-transcript-live-spin) (point-max)))
               (display (if (numberp what)
                            (propertize (claude-transcript-stream--spin-text what)
                                        'face 'claude-transcript-tool)
                          (propertize (concat " " (claude-transcript-stream--frame) " " what)
                                      'face 'claude-transcript-printing)))
               (ov (seq-find (lambda (o) (and (overlay-buffer o) (= (overlay-start o) pos)
                                              (= (overlay-end o) end)))
                             old)))
          ;; An overlay whose display is still right is left alone: no redisplay for it.
          (if (and ov (equal-including-properties (overlay-get ov 'display) display))
              (setq old (delq ov old))
            (when ov (setq old (delq ov old)) (delete-overlay ov))
            (setq ov (make-overlay pos end nil t))
            (overlay-put ov 'evaporate t)
            (overlay-put ov 'display display)
            (cl-incf claude-transcript-stream--display-updates))
          (push ov kept)
          (setq found t pos end)))
      (mapc #'delete-overlay old)
      (setq claude-transcript-stream--spin-overlays kept)
      found)))

(defun claude-transcript-stream--spin-tick ()
  "Turn the spinners of the visible stream rows; cancel the timer with none."
  (let ((any (and (fboundp 'neomoon-activity-tick)
                  (neomoon-activity-running-visible-p)))
        (frame (floor (* (float-time) 8))))
    (when any (neomoon-activity-tick))
    (cond
     ((eq claude-transcript-stream--state 'idle))
     ((eql frame claude-transcript-stream--spin-last) (setq any t)) ; same frame: nothing to turn
     (t (dolist (buffer (buffer-list))
          (when (and (get-buffer-window buffer t)
                     (with-current-buffer buffer
                       (and (claude-transcript-stream--buffer-p)
                            ;; An overlay swap never moves a window: its start and pixel offset are put back
                            (ignore-errors (let (found) (claude-transcript--keeping-windows 0 (lambda () (setq found (claude-transcript-stream--spin-buffer)))) found)))))
            (setq any t claude-transcript-stream--spin-last frame)))))
    (unless any (claude-transcript-stream--spin-stop))))

(defun claude-transcript-stream--spin-stop ()
  (neomoon-sched-cancel 'stream-spin)
  (setq claude-transcript-stream--spin-timer nil claude-transcript-stream--spin-last nil)
  (claude-transcript-stream--surface-retire))

(defun claude-transcript-stream--spin-ensure ()
  "Run the one spinner timer while a running tool's row shows in some window."
  (if (or (and (or claude-transcript-stream--tool-started
                   (cdr (claude-transcript-stream-split-open claude-transcript-stream--text)))
               (not (eq claude-transcript-stream--state 'idle))
               (seq-some (lambda (b) (and (get-buffer-window b t)
                                          (with-current-buffer b (claude-transcript-stream--buffer-p))))
                         (buffer-list)))
          (and (fboundp 'neomoon-activity-running-visible-p)
               (neomoon-activity-running-visible-p)))
      (unless claude-transcript-stream--spin-timer
        (setq claude-transcript-stream--spin-timer
              (neomoon-sched-every (claude-transcript-stream--spin-period)
                                   #'claude-transcript-stream--spin-tick
                                   'stream-spin :delay 0)))
    (claude-transcript-stream--spin-stop)))

(defun claude-transcript-stream--wake ()
  "Ask the clock for frames; while it is paused (an unfocused frame), one timer
stands in."
  (neomoon-clock-register 'claude-transcript-stream #'claude-transcript-stream-tick claude-transcript-stream-interval)
  (when (and (fboundp 'neomoon-clock--paused-p) (neomoon-clock--paused-p))
    (neomoon-sched-after-idle claude-transcript-stream-interval
                              (lambda () (when (claude-transcript-stream-tick) (claude-transcript-stream--wake)))
                              'stream-wake)))

(provide 'claude-transcript-stream)
;;; claude-transcript-stream.el ends here
