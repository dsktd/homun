;;; claude-attn.el --- attention ladder: where an alarm to the user goes, by presence -*- lexical-binding: t -*-

;; One policy point for the alarms to the user (design 5.6/5.7), in Neomoon until homund.
;; The marker at the start of the message sets the level: 🔺 interrupt, 🔸 nudge, else ambient.
;; An interrupt climbs the ladder by the user's presence: the desktop when he is at it (daemon idle
;; time below `claude-attn-desk-idle'), else the phone when the Neomoon gateway saw it lately
;; (its Emacs notifies itself), else an ntfy push (a file in `claude-attn-push-dir' the ntfy
;; service publishes and keeps until it is sent).  Quiet hours hold the push until they end.
;; Every alarm gets one line in `claude-attn-log' with the step it took: nothing is dropped.
;; The desktop heartbeat `presence/desk.json' {device,focused,idle_s,ts} is rewritten every
;; `claude-attn-heartbeat' seconds.  Agents read the best presence in `claude-attn-presence'.

;;; Code:

(eval-and-compile (mapc #'require '(neomoon-paths neomoon-sched)))
(require 'cl-lib)
(require 'neomoon-proc)
(require 'neomoon-host)
(require 'subr-x)
(require 'json)
(require 'neomoon-data)
(require 'neomoon-view)

(defgroup claude-attn nil "The attention ladder." :group 'claude)

(defcustom claude-attn-dir (neomoon-service-file "attn/")
  "Where the ladder keeps its log and the desktop heartbeat."
  :type 'directory)

(defcustom claude-attn-push-dir (neomoon-service-file "ntfy/outbox/")
  "The ntfy service's outbox: one JSON file per push."
  :type 'directory)

(defcustom claude-attn-devices-dir (neomoon-service-file (concat (neomoon-gateway-service) "devices/"))
  "The gateway's device directories; a device's `seen' mtime is its last contact."
  :type 'directory)

(defcustom claude-attn-desk-idle 300 "Seconds of idle time up to which the user counts as at the desktop."
  :type 'integer)

(defcustom claude-attn-phone-seen 90 "Seconds since the gateway last saw a device for it to count as present."
  :type 'integer)

(defcustom claude-attn-heartbeat 30 "Seconds between desktop presence heartbeats." :type 'integer)

(defcustom claude-attn-quiet nil "Non-nil holds interrupt pushes during the quiet hours." :type 'boolean)
(defcustom claude-attn-quiet-start 0 "Hour (0-23) the quiet hours start." :type 'integer)
(defcustom claude-attn-quiet-end 0 "Hour (0-23) the quiet hours end; equal to the start is no hours." :type 'integer)

(defvar claude-attn-notify-function #'claude-attn-notify
  "Called with a string for the desktop step.
`claude-attn-notify' keeps a desk alert until dismissed; `message' is the
echo-area fallback.")
(defvar claude-attn--held nil "Interrupts held by the quiet hours: plists, oldest last.")
(defvar claude-attn--recent nil "The last decisions, newest first: (TIME LEVEL STEP TEXT).")
(defvar claude-attn--timer nil)
(defvar claude-attn--tail nil)

(defun claude-attn-level (msg)
  "The level of the alarm text MSG: `interrupt', `nudge' or `ambient'."
  (let ((msg (or msg "")))
    (cond ((string-prefix-p "🔺" msg) 'interrupt)
          ((string-prefix-p "🔸" msg) 'nudge)
          (t 'ambient))))

(defun claude-attn-quiet-p (hour)
  "Non-nil when HOUR (0-23) lies in the quiet hours, which may wrap past midnight."
  (and claude-attn-quiet
       (let ((s claude-attn-quiet-start) (e claude-attn-quiet-end))
         (cond ((= s e) nil)
               ((< s e) (and (>= hour s) (< hour e)))
               (t (or (>= hour s) (< hour e)))))))

(defun claude-attn--idle ()
  (let ((idle (current-idle-time))) (if idle (float-time idle) 0.0)))

(defun claude-attn--device-age (dir)
  "Seconds since the device directory DIR was last seen, or nil."
  (when-let* ((attrs (file-attributes (expand-file-name "seen" dir))))
    (- (float-time) (float-time (file-attribute-modification-time attrs)))))

(defun claude-attn-phone-p ()
  "Non-nil when some paired device was seen by the gateway lately."
  (and (file-directory-p claude-attn-devices-dir)
       (cl-some (lambda (dir) (when-let* ((age (claude-attn--device-age dir))) (< age claude-attn-phone-seen)))
                (directory-files claude-attn-devices-dir t "\\`[^.]"))))

(defun claude-attn-presence ()
  "The best presence now: `desk', `mobile' or `away'."
  (cond ((< (claude-attn--idle) claude-attn-desk-idle) 'desk)
        ((claude-attn-phone-p) 'mobile)
        (t 'away)))

(defun claude-attn-step (level presence quiet &optional no-push)
  "The step an alarm of LEVEL takes for PRESENCE, QUIET being the hour state.
NO-PUSH (a host without ntfy): what would be pushed goes to the desk."
  (pcase level
    ('ambient 'ambient)
    ('nudge 'nudge)
    (_ (pcase presence
         ('desk 'desk)
         ('mobile 'phone)
         (_ (cond (no-push 'desk) (quiet 'held) (t 'push)))))))

(defvar claude-attn-alerts nil "Pending desk alerts, newest first: plists (:id :title :text :url :ts).")
(defvar claude-attn--pending nil "Log text waiting for the idle flush: (FILE . TEXT) per file.")
(defvar claude-attn--saved nil "The alerts file and the JSON last written to it, and drawn.")

(defun claude-attn--append (file line)
  (cl-callf concat (alist-get file claude-attn--pending "" nil #'equal) (json-serialize line) "\n")
  (neomoon-sched-after-idle 0.2 #'claude-attn--flush 'attn-flush))

(defun claude-attn--flush ()
  "Once per burst, at idle: append the waiting lines, one write per file, and
save and redraw the alerts only if they changed."
  (let* ((coding-system-for-write 'utf-8-unix) (file (claude-attn--alert-file))
         (json (json-serialize (vconcat claude-attn-alerts))))
    (unless (equal (cons file json) claude-attn--saved)
      (claude-attn--alert-draw)
      (neomoon-data-write-atomic file (cdr (setq claude-attn--saved (cons file json)))))
    (pcase-dolist (`(,f . ,text) (prog1 claude-attn--pending (setq claude-attn--pending nil)))
      (write-region text nil f t 'silent)))) ; the alerts file made the directory

(defun claude-attn--record (level step text)
  (setq claude-attn--recent (take 50 (cons (list (float-time) level step text) claude-attn--recent)))
  (claude-attn--append (expand-file-name "log.jsonl" claude-attn-dir) (list :ts (floor (float-time))
                       :level (symbol-name level) :step (symbol-name step) :text (or text ""))))

(defun claude-attn--push (m)
  "Write the push file for the alarm M; the ntfy service sends it."
  (make-directory claude-attn-push-dir t)
  (let* ((id (neomoon-data-id))
         (file (expand-file-name (concat id ".json") claude-attn-push-dir)))
    (neomoon-data-write-atomic
     file (json-serialize (list :id id :title (format "%s: %s" (or (plist-get m :from) "homun")
                                                                (or (plist-get m :alarm) "alarm"))
                                :body (or (plist-get m :msg) "")))
     t)))

;;;; Desk alerts: an interrupt at the desk stays until dismissed

(defvar claude-attn-alert-hook nil
  "Run with each new alert plist; the place for an OS notification (D-Bus proxy).")
(defconst claude-attn-alert-buffer "*homun: alerts*")

(defface claude-attn-alert-border '((t :inherit warning :inverse-video t))
  "The accent bar at the edge of a desk alert.")

(declare-function neomoon-button "neomoon-button")
(declare-function neomoon-layout-window-region "neomoon-layout")

(defun claude-attn--alert-file () (expand-file-name "alerts.json" claude-attn-dir))

(defun claude-attn--alert-log (event alert)
  (claude-attn--append (expand-file-name "alerts.jsonl" claude-attn-dir)
                       (list :ts (floor (float-time)) :event event
                             :id (plist-get alert :id) :text (or (plist-get alert :text) ""))))

;; The alert sits directly above the compose box, in the compose column, never selected.  Nothing goes to the frame's top edge (the desktop bar autohides there).  A frame without a compose window (the phone) keeps the old top side window.
(defcustom claude-attn-alert-max-lines 5 "Most lines the alert window grows to." :type 'integer)

(defun claude-attn-alert-action ()
  "The `display-buffer' action for the alerts: above compose, unselected."
  (if-let* ((compose (and (fboundp 'neomoon-layout-window) (neomoon-layout-window 'compose))))
      `((display-buffer-reuse-window display-buffer-in-direction)
        (direction . above) (window . ,compose) (inhibit-same-window . t)
        (window-height . ,claude-attn-alert-max-lines)
        (window-parameters (no-other-window . t) (no-delete-other-windows . t)))
    '((display-buffer-reuse-window display-buffer-in-side-window)
      (side . top) (slot . -1)
      (window-parameters (no-other-window . t) (no-delete-other-windows . t)))))

(defun claude-attn--refit-compose ()
  "The alert took its lines from the compose box: give them back."
  (when (fboundp 'neomoon-layout-fit-compose) (neomoon-layout-fit-compose)))

(defun claude-attn--alert-draw ()
  "Draw the pending alerts in their buffer.
Show it directly above the compose box."
  (require 'neomoon-button)
  (with-current-buffer (get-buffer-create claude-attn-alert-buffer)
    (let ((inhibit-read-only t))
      (erase-buffer)
      (dolist (a claude-attn-alerts)
        (let ((id (plist-get a :id)) (url (plist-get a :url)) (start (point)))
          (insert (propertize " " 'face 'claude-attn-alert-border)
                  (propertize (format " %s  " (plist-get a :title)) 'face 'bold)
                  (replace-regexp-in-string "\n" " " (plist-get a :text)) "  "
                  (neomoon-button "Dismiss" 'secondary (lambda () (claude-attn-alert-dismiss id)))
                  (if url (concat " " (neomoon-button "Open" 'primary
                                                    (lambda () (browse-url url) (claude-attn-alert-dismiss id))))
                    "")
                  "\n")
          (put-text-property start (point) 'claude-attn-alert id))))
    (setq-local mode-line-format nil cursor-type nil buffer-read-only t))
  (if claude-attn-alerts
      (when (display-graphic-p)
        (when-let* ((w (display-buffer (get-buffer claude-attn-alert-buffer)
                                       (claude-attn-alert-action))))
          (fit-window-to-buffer w claude-attn-alert-max-lines 1)
          (claude-attn--refit-compose)))
    (when-let* ((w (get-buffer-window claude-attn-alert-buffer t)))
      ;; a layout region's window stays and shows its other buffer
      (if (and (fboundp 'neomoon-layout-vacate) (neomoon-layout-window-region w))
          (neomoon-layout-vacate w (get-buffer claude-attn-alert-buffer))
        (delete-window w)))))

(defun claude-attn--alert-keep ()
  "Put the alerts back after a layout change took their window away."
  (when (and claude-attn-alerts (display-graphic-p) (not (minibufferp))
             (not (get-buffer-window claude-attn-alert-buffer)))
    (claude-attn--alert-draw)))

(add-hook 'window-configuration-change-hook #'claude-attn--alert-keep)

(defun claude-attn-notify (text)
  "Keep TEXT as a desk alert until it is dismissed; on a tty also echo it."
  (let* ((text (string-trim text))
         (alert (list :id (neomoon-data-id) :title "Attention" :text text :ts (floor (float-time))
                      :url (and (string-match "https?://[^ \t\n]+" text) (match-string 0 text)))))
    (push alert claude-attn-alerts)
    (claude-attn--alert-log "alert" alert)
    (unless (display-graphic-p) (message "%s" text))
    (run-hook-with-args 'claude-attn-alert-hook alert)
    alert))

(defun claude-attn-alert-dismiss (&optional id)
  "Dismiss the alert ID, or the newest one; return it."
  (interactive)
  (when-let* ((alert (if id (cl-find id claude-attn-alerts :key (lambda (a) (plist-get a :id)) :test #'equal)
                       (car claude-attn-alerts))))
    (setq claude-attn-alerts (delq alert claude-attn-alerts))
    (claude-attn--alert-log "dismiss" alert)
    alert))

(defun claude-attn-alerts-restore ()
  "Load the alerts still pending when Emacs last ended, and show them."
  (when (file-readable-p (claude-attn--alert-file))
    (setq claude-attn-alerts
          (ignore-errors
            (with-temp-buffer
              (insert-file-contents (claude-attn--alert-file))
              (append (json-parse-buffer :array-type 'list :object-type 'plist :null-object nil) nil))))
    (claude-attn--alert-draw)))

(defun claude-attn-handle(m &optional hour)
  "Run the ladder for the alarm M (a plist with :msg); return the step taken."
  (let* ((text (string-trim-left (or (plist-get m :msg) "")))
         (level (if (equal (plist-get m :alarm) "push") 'interrupt (claude-attn-level text)))
         (quiet (claude-attn-quiet-p (or hour (decoded-time-hour (decode-time)))))
         (step (claude-attn-step level (claude-attn-presence) quiet (not (neomoon-has 'ntfy)))))
    (pcase step
      ('desk (funcall claude-attn-notify-function (format "%s" text)))
      ('push (claude-attn--push m))
      ('held (setq claude-attn--held (append claude-attn--held (list m)))))
    (claude-attn--record level step text)
    step))

(defun claude-attn-release (&optional hour)
  "Deliver the held interrupts once the quiet hours are over; return how many."
  (unless (claude-attn-quiet-p (or hour (decoded-time-hour (decode-time))))
    (let ((held claude-attn--held))
      (setq claude-attn--held nil)
      (dolist (m held) (claude-attn-handle m))
      (length held))))

(defun claude-attn-heartbeat ()
  "Write the desktop heartbeat and release what the quiet hours held."
  (claude-attn--append-heartbeat)
  (claude-attn-release))

(defun claude-attn--append-heartbeat ()
  "Write the desktop heartbeat through `homund presence beat' (the file is
homund's)."
  (when-let* ((homund (executable-find "homund")))
    (let ((process-environment (cons (concat "ATTN_DIR=" (directory-file-name claude-attn-dir))
                                     process-environment)))
      (neomoon-proc-async "presence beat" homund
                        (list "presence" "beat"
                              (if (cl-some (lambda (f) (eq (frame-focus-state f) t)) (frame-list)) "true" "false")
                              (number-to-string (floor (claude-attn--idle))))
                        nil))))

(defun claude-attn-show ()
  "Show the ladder's recent decisions."
  (interactive)
  (with-current-buffer (get-buffer-create "*claude-attn*")
    (unless (derived-mode-p 'special-mode) (special-mode))
    ;; One node per decision (`neomoon-view-draw'): showing again adds the new ones
    ;; and leaves the lines already there, with point, where they are
    (let ((head (format "presence: %s   held: %d\n\n" (claude-attn-presence) (length claude-attn--held))))
      (neomoon-view-draw
       (cons (list 'head head head)
             (mapcar (lambda (r)
                       (list r t (format "%s  %-9s %-7s %s\n" (format-time-string "%F %T" (nth 0 r))
                                         (nth 1 r) (nth 2 r)
                                         (string-limit (replace-regexp-in-string "\n" " " (or (nth 3 r) "")) 100))))
                     claude-attn--recent))
       #'insert))
    (pop-to-buffer (current-buffer))))

(declare-function claude-bus-tail "claude-bus")
(declare-function claude-bus-path "claude-bus")

(defun claude-attn-start ()
  "Follow the alarms to the user and keep the heartbeat going."
  (require 'claude-bus)
  (claude-attn-alerts-restore) (add-hook 'kill-emacs-hook #'claude-attn--flush) ; the idle flush must not be lost on exit
  (unless claude-attn--tail
    (setq claude-attn--tail
          (claude-bus-tail (claude-bus-path "user" "inbox.jsonl") #'claude-attn-handle)))
  ;; Bare timer: the presence heartbeat must not skip while the user is busy
  (unless claude-attn--timer
    (setq claude-attn--timer (run-with-timer 0 claude-attn-heartbeat #'claude-attn-heartbeat))))

(provide 'claude-attn)
;;; claude-attn.el ends here
