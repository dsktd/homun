;;; claude-agent-usage.el --- An agent's token counts and rate, read as its transcript grows -*- coding: utf-8; lexical-binding: t -*-

;; The tokens one agent used so far and how fast it writes, for its board row (desktop and
;; phone) and its detail.  They come from the `usage' of the assistant records of the agent's
;; transcript.  A transcript is read once; after that only the bytes appended since, and not
;; at all while its size is the same, so a board that redraws every few seconds stays cheap.
;;
;; `claude-agent-usage' is (OUT IN RATE) of a transcript, `claude-agent-usage-cell' the row
;; text of one.  Nothing here needs the rest of Neomoon: the phone formats with it too.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'neomoon-data)

(defvar claude-agent-usage-window 60
  "Seconds of wall time a running agent's rate is taken over.")

(cl-defstruct (claude-agent-usage--state (:constructor claude-agent-usage--state))
  (size 0) (offset 0)           ; bytes of the file seen, and of its whole lines counted
  (out 0) (in 0)                ; tokens of every response so far
  id (id-out 0) (id-in 0)       ; the newest response and what of it is in the sums
  first last                    ; time of the first record and of the newest response
  wrote                         ; time of the newest response that wrote output
  samples)                      ; ((TIME . OUT) ...) of the last window, newest first

(defvar claude-agent-usage--cache (make-hash-table :test #'equal)
  "Transcript file to its `claude-agent-usage--state'.")

(defun claude-agent-usage--time (record)
  "Epoch seconds of the timestamp of RECORD, or nil."
  (neomoon-data-iso-time (gethash "timestamp" record)))

(defun claude-agent-usage--record ()
  "The JSON object of the line at point, or nil."
  (let ((record (ignore-errors
                  (json-parse-string (decode-coding-string
                                      (buffer-substring (line-beginning-position) (line-end-position))
                                      'utf-8)))))
    (and (hash-table-p record) record)))

(defun claude-agent-usage--count (state record)
  "Add the usage of RECORD, an assistant record, to STATE.
The records of one API response repeat its usage, the last one final: a
response is counted once, at what its newest record says."
  (when-let* ((message (gethash "message" record)) ((hash-table-p message))
              (usage (gethash "usage" message)) ((hash-table-p usage)))
    (cl-flet ((n (key) (let ((v (gethash key usage))) (if (numberp v) v 0))))
      (let* ((id (gethash "id" message))
             (same (and (stringp id) (equal id (claude-agent-usage--state-id state))))
             (out (n "output_tokens"))
             (in (+ (n "input_tokens") (n "cache_read_input_tokens") (n "cache_creation_input_tokens")))
             (more (- out (if same (claude-agent-usage--state-id-out state) 0)))
             (time (or (claude-agent-usage--time record) (claude-agent-usage--state-last state))))
        (cl-incf (claude-agent-usage--state-out state) more)
        (cl-incf (claude-agent-usage--state-in state)
                 (- in (if same (claude-agent-usage--state-id-in state) 0)))
        (setf (claude-agent-usage--state-id state) id
              (claude-agent-usage--state-id-out state) out
              (claude-agent-usage--state-id-in state) in
              (claude-agent-usage--state-last state) time)
        (when (and time (> more 0))
          (setf (claude-agent-usage--state-wrote state) time)
          (setf (claude-agent-usage--state-samples state)
                (cons (cons time more)
                      (seq-take-while (lambda (s) (> (car s) (- time claude-agent-usage-window)))
                                      (claude-agent-usage--state-samples state)))))))))

(defun claude-agent-usage--read (file state size)
  "Count into STATE the whole lines of FILE between its offset and SIZE."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally file nil (claude-agent-usage--state-offset state) size)
    (goto-char (point-max))
    ;; A line without its newline is still being written: it is read next time
    (when (search-backward "\n" nil t)
      (narrow-to-region (point-min) (1+ (point)))
      (goto-char (point-min))
      (when (zerop (claude-agent-usage--state-offset state))
        (setf (claude-agent-usage--state-first state)
              (when-let* ((record (claude-agent-usage--record))) (claude-agent-usage--time record))))
      (while (search-forward "\"usage\"" nil t)
        (when-let* ((record (claude-agent-usage--record))
                    ((equal (gethash "type" record) "assistant")))
          (claude-agent-usage--count state record))
        (forward-line 1))
      (cl-incf (claude-agent-usage--state-offset state) (1- (point-max)))))
  (setf (claude-agent-usage--state-size state) size))

(defun claude-agent-usage--state-of (file)
  "The state of the transcript FILE, brought up to its size; nil without a file."
  (when-let* ((attrs (and file (file-attributes file)))
              (size (file-attribute-size attrs)))
    (let ((state (gethash file claude-agent-usage--cache)))
      (when (or (not state) (< size (claude-agent-usage--state-size state)))
        (setq state (puthash file (claude-agent-usage--state) claude-agent-usage--cache)))
      (unless (= size (claude-agent-usage--state-size state))
        (ignore-errors (claude-agent-usage--read file state size)))
      state)))

(defun claude-agent-usage (file running &optional now)
  "(OUT IN RATE QUIET) of the transcript FILE, or nil when it has no usage yet.
QUIET is the seconds since the last response with output, for a RUNNING agent.
OUT is the output tokens of all its responses, IN their input tokens with the
cache reads and writes.  RATE is output tokens a second: of a RUNNING agent
over the last `claude-agent-usage-window' seconds before NOW (default: now),
or over its age when it is younger; of a finished one over its whole run."
  (when-let* ((state (claude-agent-usage--state-of file))
              (last (claude-agent-usage--state-last state)))
    (let* ((first (or (claude-agent-usage--state-first state) last))
           (now (or now (float-time)))
           (out (claude-agent-usage--state-out state)))
      (list out (claude-agent-usage--state-in state)
            (if running
                (/ (float (apply #'+ (mapcar #'cdr (seq-take-while
                                                     (lambda (s) (> (car s) (- now claude-agent-usage-window)))
                                                     (claude-agent-usage--state-samples state)))))
                   (min claude-agent-usage-window (max 1 (- now first))))
              (/ (float out) (max 1 (- last first))))
            (when-let* ((running) (wrote (claude-agent-usage--state-wrote state)))
              (max 0.0 (- now wrote)))))))

;;; As text

(defun claude-agent-usage-count (n &optional short)
  "N tokens as 950, 12.3k, 123k or 1.2M; SHORT drops the decimal of thousands."
  (let ((k (/ n 1000.0)))
    (cond ((< n 1000) (number-to-string n))
          ((and (not short) (< k 99.95)) (format "%.1fk" k))
          ((< k 999.5) (format "%dk" (round k)))
          (t (format "%.1fM" (/ n 1000000.0))))))

(defun claude-agent-usage-rate (rate)
  "RATE tokens a second as 0, 3.4 or 34."
  (cond ((< rate 0.05) "0")
        ((< rate 9.95) (format "%.1f" rate))
        (t (number-to-string (round rate)))))

(defun claude-agent-usage-quiet (seconds)
  "SECONDS of silence as 40s, 2m or 1h5 (hours and the minutes left over)."
  (cond ((< seconds 60) (format "%ds" seconds))
        ((< seconds 3600) (format "%dm" (/ seconds 60)))
        (t (let ((h (/ (floor seconds) 3600)) (m (/ (% (floor seconds) 3600) 60)))
             (if (zerop m) (format "%dh" h) (format "%dh%d" h m))))))

(defun claude-agent-usage-totals(usage)
  "The counts of USAGE (see `claude-agent-usage'): \"12.3k out · 1.2M in\"."
  (format "%s out · %s in" (claude-agent-usage-count (nth 0 usage)) (claude-agent-usage-count (nth 1 usage))))

(defconst claude-agent-usage-cell-width 14
  "Characters of `claude-agent-usage-cell': \" 12.3k ↑  34/s\".")

(defun claude-agent-usage--dim (text)
  "TEXT in the dim face."
  (propertize text 'face 'shadow))

(defun claude-agent-usage-cell (usage running &optional narrow)
  "USAGE (see `claude-agent-usage') as one right-aligned cell, \"\" without it.
The output count with a dim unit, then for a RUNNING agent an arrow and its
rate, \"12.3k ↑  34/s\"; a finished one has no rate.  Always
`claude-agent-usage-cell-width' characters, or six with NARROW (count only)."
  (if (not usage)
      ""
    (let* ((count (claude-agent-usage-count (nth 0 usage)))
           (unit (if (string-match "[kM]\\'" count) (match-string 0 count) ""))
           (num (substring count 0 (- (length count) (length unit))))
           (head (concat (make-string (max 0 (- 6 (length count))) ?\s) num
                         (claude-agent-usage--dim unit)))
           (rate (and running (claude-agent-usage-rate (nth 2 usage))))
           (quiet (and running (< (nth 2 usage) 0.05) (nth 3 usage))))
      (cond (narrow head)
            (quiet (concat head (claude-agent-usage--dim " ⏳ ")
                           (claude-agent-usage--dim
                            (format "%4s" (claude-agent-usage-quiet quiet)))))
            (rate (concat head (claude-agent-usage--dim " ↑ ")
                          (make-string (max 0 (- 3 (length rate))) ?\s) rate
                          (claude-agent-usage--dim "/s")))
            (t (concat head (make-string (- claude-agent-usage-cell-width 6) ?\s)))))))

(provide 'claude-agent-usage)
;;; claude-agent-usage.el ends here
