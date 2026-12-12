;;; claude-remote-report.el --- A remote Neomoon reports its own trouble to the gateway -*- lexical-binding: t -*-

;; Remote management of a paired device (design 3.6b): the user never relays an error from a
;; phone by hand.  This Emacs sends, as telemetry actions over its authenticated gateway
;; connection, every error with its backtrace, *Warnings* entries, the new tail of *Messages*
;; and, once per start, its startup log.  The gateway keeps them per device and alarms the
;; manager once per new error signature.
;;
;;   errors     `debugger' is wrapped while `debug-on-error' is on: the wrapper records the
;;              error and its backtrace and returns, so the error goes on as before (the user's
;;              command stops as it always did, timers and filters carry on); nothing waits
;;   warnings   `display-warning' is advised
;;   messages   new lines of *Messages*, at most one batch a `claude-remote-report-interval'
;;   startup    *Messages* and *Warnings* as they were when the stream first came up
;;
;; Entries wait in a queue (capped) until the stream is up, so init errors from before it are
;; sent once connected.  An error signature (type and first line of the message) is sent once
;; a `claude-remote-report-interval'; repeats are counted and go with the next one.
;;
;; The gateway may also send this device commands (stream event device): check answers with
;; `claude-remote-report-status', a snapshot from a fixed allow-list of facts; upgrade runs
;; `homun-update' of the bootstrap block: fetch the files again and load them.

(require 'claude-transcript-faces)
(require 'cl-lib)
(require 'subr-x)
(require 'backtrace)
(declare-function neomoon-update-async "homun-init")
(require 'json)
(require 'neomoon-data)
(require 'neomoon-paths)
(require 'neomoon-sched)

(declare-function claude-remote--request "claude-remote")
(declare-function homun-update "init")
(declare-function claude-remote--outbox "claude-remote")
(declare-function widgetry-buttons-measure "widgetry-buttons")  ; only called when fboundp (the phone may not load widgetry)
(defvar claude-remote-connected)
(defvar claude-remote--handlers)
(defvar neomoon-clock-client-timing-function)
(defvar claude-remote-device)
(defvar claude-remote--cursor)
(defvar neomoon-version)

(defcustom claude-remote-report-interval 60
  "Seconds between batches of *Messages*, and between two sends of one error
signature."
  :type 'integer :group 'claude-remote)

;;; Hitches

(defcustom claude-remote-report-hitch-ms 100
  "A command, timer or filter slower than this many milliseconds is a hitch."
  :type 'integer :group 'claude-remote)

(defconst claude-remote-report--hitch-lines 15 "Most causes in one batch.")
(defvar claude-remote-report--hitches (make-hash-table :test #'equal)
  "\"KIND WHAT BUFFER\" -> (COUNT TOTAL-MS MAX-MS).")
(defvar claude-remote-report--cmd-start nil)
(defvar claude-remote-report--cmd-end nil)

(defun claude-remote-report--hitch (kind what start &optional end limit)
  "Count the span from START (a `float-time') to END (now) as a hitch of KIND
caused by WHAT, when it is over LIMIT milliseconds (default
`claude-remote-report-hitch-ms')."
  (let ((ms (* 1000 (- (or end (float-time)) start))))
    (when (>= ms (or limit claude-remote-report-hitch-ms))
      (let* ((key (format "%s %s %s" kind what (buffer-name)))
             (old (or (gethash key claude-remote-report--hitches) '(0 0 0))))
        (puthash key (list (1+ (car old)) (+ (nth 1 old) ms) (max (nth 2 old) ms))
                 claude-remote-report--hitches)))))

(defun claude-remote-report--hitch-pre ()
  (setq claude-remote-report--cmd-start (float-time)))

(defun claude-remote-report--hitch-post ()
  (when claude-remote-report--cmd-start
    (let ((now (float-time)) (mark (current-buffer)) (cmd this-command))
      (claude-remote-report--hitch "command" cmd claude-remote-report--cmd-start now)
      (setq claude-remote-report--cmd-start nil claude-remote-report--cmd-end now)
      ;; Bare timer: an idle timer of 0 runs once redisplay is done (how long the screen took), a wait would skew it
      (run-with-idle-timer
       0 nil
       (lambda ()
         (when (and claude-remote-report--cmd-end
                    (< (- (float-time) claude-remote-report--cmd-end) 2))
           (with-current-buffer (if (buffer-live-p mark) mark (current-buffer))
             (claude-remote-report--hitch "redisplay" cmd claude-remote-report--cmd-end)))
         (setq claude-remote-report--cmd-end nil))))))

(defun claude-remote-report--timer-name (f)
  "A name for the timer function F: its symbol, else \"lambda:FN\" with FN the
first function of ours (claude- or neomoon-) the closure calls, else \"lambda\"."
  (if (symbolp f)
      f
    (if-let* ((found (neomoon-closure-ours f))) (format "lambda:%s" found) "lambda")))

(defun claude-remote-report--hitch-timer (fn timer &rest args)
  "Around `timer-event-handler': time the timer function."
  (let ((start (float-time)))
    (unwind-protect (apply fn timer args)
      (claude-remote-report--hitch
       "timer" (claude-remote-report--timer-name (timer--function timer)) start))))

(defun claude-remote-report--hitch-filter (fn proc &rest args)
  "Around the stream filter: time it."
  (let ((start (float-time)))
    (unwind-protect (apply fn proc args)
      (claude-remote-report--hitch "filter" (process-name proc) start))))

(defconst claude-remote-report--part-ms 50
  "A single event or clock client slower than this many milliseconds is named.")

(defun claude-remote-report--hitch-dispatch (fn kind source data)
  "Around `claude-remote--dispatch': name a record that takes long, by its kind and
handler (the drain runs these one by one, so one of them is what blocks it)."
  (let ((start (float-time)))
    (unwind-protect (funcall fn kind source data)
      (claude-remote-report--hitch
       "event" (format "%s %s" kind
                       (if-let* ((h (alist-get kind claude-remote--handlers nil nil #'equal)))
                           (claude-remote-report--timer-name h)
                         "unhandled"))
       start nil claude-remote-report--part-ms))))

(defun claude-remote-report--hitch-client (id start)
  "Count the clock client ID, whose tick began at START, when it took long."
  (claude-remote-report--hitch "clock" (if (consp id) (car id) id) start nil
                               claude-remote-report--part-ms))

(defun claude-remote-report--hitch-flush ()
  "Queue one \"hitch\" entry for the hitches counted so far, and forget them."
  (when (> (hash-table-count claude-remote-report--hitches) 0)
    (let (rows)
      (maphash (lambda (k v) (push (cons k v) rows)) claude-remote-report--hitches)
      (clrhash claude-remote-report--hitches)
      (setq rows (seq-take (sort rows (lambda (a b) (> (nth 3 a) (nth 3 b))))
                           claude-remote-report--hitch-lines))
      (claude-remote-report--push
       "hitch" (mapconcat (lambda (r) (format "%s: %d x, max %d ms, total %d ms"
                                              (car r) (nth 1 r) (nth 3 r) (nth 2 r)))
                          rows "\n")))))

(defvar claude-remote-report--queue nil "Entries to send, newest first: plists of strings.")
(defconst claude-remote-report--queue-max 200)
(defvar claude-remote-report--sigs (make-hash-table :test #'equal) "Signature -> (TIME . REPEATS).")
(defvar claude-remote-report--sending nil)
(defvar claude-remote-report--inside nil "Non-nil while recording, so a fault here is not recorded.")
(defvar claude-remote-report--debugger nil "The `debugger' this wrapped.")
(defvar claude-remote-report--messages-pos nil "The end of *Messages* sent so far.")
(defvar claude-remote-report--startup-sent nil)
(defvar claude-remote-report--timer nil)

(defun claude-remote-report--push (type text &rest more)
  "Queue an entry of TYPE with TEXT and the string plist MORE, then try to send."
  ;; a hitch entry joins one already waiting: a request then carries minutes of them
  (let ((old (and (equal type "hitch") (null more) (not claude-remote-report--sending)
                  (seq-find (lambda (e) (equal (plist-get e :type) "hitch")) claude-remote-report--queue))))
    (if old
        (plist-put old :text (concat (plist-get old :text) "\n" text))
      (push (append (list :type type :text text) more) claude-remote-report--queue)))
  (when (> (length claude-remote-report--queue) claude-remote-report--queue-max)
    (setq claude-remote-report--queue (seq-take claude-remote-report--queue claude-remote-report--queue-max)))
  (neomoon-remote-report-flush-soon))

(defun neomoon-remote-report-flush-soon ()
  "Send the queue when Emacs has been idle for a second.
One timer serves any number of pushes, so the connect and encode of a send
never land in the middle of a scroll."
  (when (and claude-remote-report--queue (bound-and-true-p claude-remote-connected))
    (neomoon-sched-after-idle 3 #'claude-remote-report-flush 'remote-report-flush)))

(defun claude-remote-report-flush ()
  "Send the queued entries, oldest first, while the gateway answers."
  (when (and claude-remote-report--queue (not claude-remote-report--sending)
             (fboundp 'claude-remote--request) (bound-and-true-p claude-remote-connected))
    (let ((entry (car (last claude-remote-report--queue))))
      (setq claude-remote-report--sending t)
      (claude-remote--request
       "POST" "act"
       (list :id (format "%s-t%s" claude-remote-device (neomoon-data-id))
             :ts (floor (float-time)) :kind "telemetry" :args entry :argv [])
       (lambda (reply)
         (setq claude-remote-report--sending nil)
         (when (and (car reply) (< (car reply) 500))
           ;; sent, or refused for good: either way it leaves the queue
           (setq claude-remote-report--queue (delq entry claude-remote-report--queue))
           (neomoon-remote-report-flush-soon)))))))

;;; Errors

(defun claude-remote-report--sig (err)
  (format "%s: %s" (car-safe err) (truncate-string-to-width (error-message-string err) 120)))

(defun claude-remote-report-error (err &optional backtrace)
  "Record the error ERR (a condition) with the text BACKTRACE."
  (let* ((sig (claude-remote-report--sig err))
         (seen (gethash sig claude-remote-report--sigs)))
    (if (and seen (< (- (float-time) (car seen)) claude-remote-report-interval))
        (setcdr seen (1+ (cdr seen)))
      (puthash sig (cons (float-time) 0) claude-remote-report--sigs)
      (apply #'claude-remote-report--push "error"
             (concat sig "\n" (or backtrace ""))
             :sig (secure-hash 'sha1 sig)
             (and seen (> (cdr seen) 0) (list :count (number-to-string (1+ (cdr seen)))))))))

(defun claude-remote-report--debugger-fn (&rest args)
  "Record an error or a `debug' call with its backtrace, then return.
A phone has no keyboard to leave the debugger with, so nothing is ever handed to
the old one: the error goes on as unhandled by us, and a plain `debug' call just
returns."
  (unless (or claude-remote-report--inside
              ;; a quit is the user's C-g, not an error
              (and (eq (car args) 'error)
                   (let ((d (cadr args)))
                     (or (memq (car-safe d) '(quit minibuffer-quit))
                         ;; a refused edit of a command the user ran
                         (and (memq (car-safe d) '(text-read-only buffer-read-only))
                              this-command (commandp this-command))
                         (and (consp d) (string-match-p "Non-character input-event"
                                                        (error-message-string d)))))))
    (let ((claude-remote-report--inside t) (debug-on-error nil) (inhibit-quit t))
      (ignore-errors
        (claude-remote-report-error
         (if (eq (car args) 'error) (cadr args) (list 'debug (format "%S" args)))
         (truncate-string-to-width
          (backtrace-to-string (backtrace-get-frames #'claude-remote-report--debugger-fn))
          8000)))))
  nil)

;;; Warnings and messages

(defun claude-remote-report--warning (type message &optional level _buffer)
  ;; the byte compiler's notes while package.el installs are noise; its errors are not
  (unless (or claude-remote-report--inside
              (and (eq (if (consp type) (car type) type) 'bytecomp) (not (eq level :error))))
    (let ((claude-remote-report--inside t))
      (ignore-errors
        (claude-remote-report--push "warning" (format "%s %S: %s" (or level :warning) type message))))))

(defun claude-remote-report--buffer-text (name &optional from)
  (when-let* ((buf (get-buffer name)))
    (with-current-buffer buf
      (let ((start (max (point-min) (or from (- (point-max) 8000)))))
        (buffer-substring-no-properties start (point-max))))))

(defconst claude-remote-report--message-error-re
  "\\`\\(?:Error \\(?:in\\|during\\|running\\)\\|.*: error in \\)"
  "Lines Emacs writes for an error it caught itself (hooks, timers, redisplay).
These never reach the debugger, so they would stay a plain messages entry.")

(defun claude-remote-report--message-errors (lines)
  "Report each of LINES that says Emacs caught an error, as an error."
  (dolist (line lines)
    (when (string-match-p claude-remote-report--message-error-re line)
      (claude-remote-report-error (list 'error (truncate-string-to-width line 200))))))

(defun claude-remote-report--messages ()
  "Queue the lines added to *Messages* since the last batch, once each."
  (claude-remote-report--hitch-flush)
  (when-let* ((buf (get-buffer "*Messages*")))
    (let* ((end (with-current-buffer buf (point-max)))
           (from (and claude-remote-report--messages-pos
                      (<= claude-remote-report--messages-pos end) claude-remote-report--messages-pos)))
      (when (and from (> end from))
        (let ((lines (delete-dups (split-string (claude-remote-report--buffer-text "*Messages*" (max from (- end 8000)))
                                                "\n" t))))
          (claude-remote-report--push "messages" (string-join lines "\n"))
          (claude-remote-report--message-errors lines)))
      (setq claude-remote-report--messages-pos end))))

(defun claude-remote-report--connected ()
  "The stream is up: send the startup log once, then what waited."
  (unless claude-remote-report--startup-sent
    (setq claude-remote-report--startup-sent t)
    (claude-remote-report--push
     "startup"
     (format "init %s\n--- *Warnings*\n%s\n--- *Messages*\n%s" (emacs-init-time)
             (or (claude-remote-report--buffer-text "*Warnings*") "")
             (or (claude-remote-report--buffer-text "*Messages*") "")))
    (setq claude-remote-report--messages-pos
          (when-let* ((buf (get-buffer "*Messages*"))) (with-current-buffer buf (point-max))))
    (claude-remote-report-status))
  (claude-remote-report-flush))

;;; Status and commands

(defun claude-remote-report--windows ()
  "The selected frame's windows: region, buffer, dedication, pixel edges, point,
window start, buffer size, selected."
  (vconcat
   (mapcar (lambda (w)
             `((region . ,(format "%s" (or (window-parameter w 'neomoon-region) "")))
               (buffer . ,(buffer-name (window-buffer w)))
               (dedicated . ,(format "%s" (window-dedicated-p w)))
               (edges . ,(vconcat (window-pixel-edges w)))
               (point . ,(window-point w))
               (start . ,(window-start w))
               (size . ,(buffer-size (window-buffer w)))
               (selected . ,(if (eq w (selected-window)) t :false))))
           (window-list nil 'never))))

(defconst claude-remote-report--glyphs "▰▱○◔◕●▁▂▃▄▅▆▇█"
  "The characters the text form of a scene draws with.")

(defun claude-remote-report--draw ()
  "What this frame can draw: images, SVG, PNG, and the glyphs of
`claude-remote-report--glyphs' no font shows."
  (let ((flag (lambda (x) (if x t :false))))
    `((graphic . ,(funcall flag (display-graphic-p)))
      (images . ,(funcall flag (display-images-p)))
      (svg . ,(funcall flag (image-type-available-p 'svg)))
      (png . ,(funcall flag (image-type-available-p 'png)))
      (missing_glyphs . ,(seq-remove #'char-displayable-p claude-remote-report--glyphs)))))

(defun claude-remote-report--facts ()
  "The device's status: a fixed allow-list of facts, nothing else."
  `((time . ,(format-time-string "%FT%TZ" nil t))
    (emacs . ,emacs-version)
    (system . ,system-configuration)
    (android . ,(and (eq system-type 'android) (boundp 'android-build-fingerprint)
                     (symbol-value 'android-build-fingerprint)))
    (homun . ,(bound-and-true-p neomoon-version))
    (connected . ,(if (bound-and-true-p claude-remote-connected) t :false))
    (cursor . ,(or (bound-and-true-p claude-remote--cursor) ""))
    (outbox . ,(length (and (fboundp 'claude-remote--outbox) (claude-remote--outbox))))
    (queued . ,(length claude-remote-report--queue))
    (init_time . ,(emacs-init-time))
    (reporting . ,(if (and debug-on-error (eq debugger #'claude-remote-report--debugger-fn)) t :false))
    (uptime . ,(emacs-uptime))
    (frame . ,(format "%sx%s" (frame-width) (frame-height)))
    (windows . ,(claude-remote-report--windows))
    (draw . ,(claude-remote-report--draw))
    (buttons . ,(when-let* ((w (and (fboundp 'widgetry-buttons-measure)
                                     (or (seq-find (lambda (w) (with-current-buffer (window-buffer w)
                                                            (claude-transcript-buffer-p)))
                                                (window-list-1 nil 'nomini t))
                                     (frame-selected-window)))))
                  (format "%S" (widgetry-buttons-measure w))))))

(defun claude-remote-report-status ()
  "Send this device's status snapshot."
  (interactive)
  (claude-remote-report--push "status" (json-encode (claude-remote-report--facts))))

(defun claude-remote-report--command (kind _source data)
  "Act on a gateway command for this device: check or upgrade, nothing else."
  (when (equal kind "device")
    (pcase (plist-get data :cmd)
      ("check" (claude-remote-report-status))
      ("upgrade"
       ;; Never fetch or load inside the stream filter: it froze the phone ~7 s.
       (run-at-time
        0 nil
        (lambda ()
          (neomoon-update-async
           (lambda (_n err)
             (claude-remote-report--push
              "upgrade" (if err (format "upgrade failed: %s" err)
                          (format "updated to %s" (bound-and-true-p neomoon-version))))
             (claude-remote-report-status)))))))))

;;;###autoload
(defun claude-remote-report-start ()
  "Start reporting this Emacs's trouble to the gateway."
  ;; startup restores `debug-on-error' after init: take it again once Emacs is up
  (unless after-init-time (add-hook 'emacs-startup-hook #'claude-remote-report-start))
  (unless (eq debugger #'claude-remote-report--debugger-fn)
    (setq claude-remote-report--debugger debugger debugger #'claude-remote-report--debugger-fn))
  (setq debug-on-error t)
  (advice-add 'display-warning :before #'claude-remote-report--warning)
  (add-hook 'pre-command-hook #'claude-remote-report--hitch-pre)
  (add-hook 'post-command-hook #'claude-remote-report--hitch-post)
  (advice-add 'timer-event-handler :around #'claude-remote-report--hitch-timer)
  (advice-add 'claude-remote--filter :around #'claude-remote-report--hitch-filter)
  (advice-add 'claude-remote--dispatch :around #'claude-remote-report--hitch-dispatch)
  (setq neomoon-clock-client-timing-function #'claude-remote-report--hitch-client)
  (add-hook 'claude-remote-record-functions #'claude-remote-report--command)
  (add-hook 'claude-remote-connected-hook #'claude-remote-report--connected)
  (unless (timerp claude-remote-report--timer)
    (setq claude-remote-report--timer
          (run-at-time claude-remote-report-interval claude-remote-report-interval #'claude-remote-report--messages))))

(provide 'claude-remote-report)
;;; claude-remote-report.el ends here
