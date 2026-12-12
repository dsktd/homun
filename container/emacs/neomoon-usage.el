;;; neomoon-usage.el --- the plan's 5h and 7d usage, always in view -*- lexical-binding: t -*-

;; One reader with a cache (`neomoon-usage-data'), refreshed by a timer and never by redisplay, and
;; one formatter (`neomoon-usage-format-string') that every place shows: the frame-wide indicator
;; (`neomoon-usage-position'), the board, the stage's Work tab, the dashboard and the phone's strip.
;; The numbers come from usage-db's samples, the forecast from its forecast.json.

;;; Code:
(require 'cl-lib)
(require 'subr-x)
(require 'neomoon-paths)
(require 'neomoon-store)
(require 'neomoon-sched)
(require 'widgetry-click)

(declare-function claude-agent--select "claude-agent" (sql &rest values))
(declare-function claude-dashboard "claude-dashboard" ())
(defvar tab-bar-format)

(defgroup neomoon-usage nil "The plan usage indicator." :group 'claude)

(defcustom neomoon-usage-position 'frame
  "Where the frame-wide indicator sits.
`frame' puts it where every Neomoon frame shows it whatever has focus: the
end of the tab bar when the frame has one, else the header line of the board
and of the compose box (`neomoon-usage-frame-spot').  `mode-line' is the shared
global part of the selected window's mode line, `tab-bar' the end of the tab
bar only, nil nowhere."
  :type '(choice (const frame) (const mode-line) (const tab-bar) (const :tag "Nowhere" nil))
  :group 'neomoon-usage)

(defcustom neomoon-usage-format 'full
  "How the indicator reads: `full' (with bars) or `compact' (numbers only)."
  :type '(choice (const full) (const compact)) :group 'neomoon-usage)

(defcustom neomoon-usage-interval 60
  "Seconds between refreshes of the cached usage."
  :type 'natnum :group 'neomoon-usage)

(defcustom neomoon-usage-warning 75 "Percent from which usage uses `neomoon-usage-warning'."
  :type 'number :group 'neomoon-usage)

(defcustom neomoon-usage-error 90 "Percent from which usage uses `neomoon-usage-error'."
  :type 'number :group 'neomoon-usage)

(defcustom neomoon-usage-url "http://127.0.0.1:8080/graphs/d/forecast"
  "The Grafana forecast dashboard."
  :type 'string :group 'neomoon-usage)

(defcustom neomoon-usage-action 'dashboard
  "What a click on the indicator opens.
`grafana' is `neomoon-usage-url', `dashboard' Neomoon's dashboard."
  :type '(choice (const grafana) (const dashboard)) :group 'neomoon-usage)

(defface neomoon-usage-normal '((t :inherit success)) "Usage below the warning level." :group 'neomoon-usage)
(defface neomoon-usage-warning '((t :inherit warning)) "Usage from the warning level." :group 'neomoon-usage)
(defface neomoon-usage-error '((t :inherit error)) "Usage from the error level." :group 'neomoon-usage)

(defvar neomoon-usage-forecast-file (neomoon-service-file "usage-db/forecast.json")
  "Usage-db's forecast, written beside its database.")

;;;; Formatting (pure)

(defun neomoon-usage-face (percent)
  "The face of PERCENT used."
  (cond ((>= percent neomoon-usage-error) 'neomoon-usage-error)
        ((>= percent neomoon-usage-warning) 'neomoon-usage-warning)
        (t 'neomoon-usage-normal)))

(defun neomoon-usage-reset-text (seconds)
  "SECONDS until a reset: 42m, 1:20 or 3d."
  (let ((s (max 0 seconds)))
    (cond ((< s 3600) (format "%dm" (floor s 60)))
          ((< s 86400) (format "%d:%02d" (floor s 3600) (floor (mod s 3600) 60)))
          (t (format "%dd" (round s 86400))))))

(defun neomoon-usage--bar (percent)
  (let ((n (round (/ (min 100 (max 0 percent)) 20.0))))
    (concat (make-string n ?█) (make-string (- 5 n) ?░))))

(defun neomoon-usage--part (label percent reset-at bar now)
  (propertize (concat label " " (and bar (concat (neomoon-usage--bar percent) " "))
                      (format "%d%%" (round percent))
                      (and (numberp reset-at) (concat " ↻" (neomoon-usage-reset-text (- reset-at now)))))
              'face (neomoon-usage-face percent)))

(defun neomoon-usage--exhaustion (data window now)
  "(LABEL . EPOCH) when WINDOW (`five' or `seven') of DATA runs out before it resets."
  (let ((at (plist-get data (intern (format ":%s-exhausted" window))))
        (reset (plist-get data (intern (format ":%s-reset" window)))))
    (when (and (numberp at) (> at now) (or (not (numberp reset)) (< at reset)))
      (cons (if (eq window 'five) "5h" "7d") at))))

(defun neomoon-usage--first-exhaustion (data now)
  (or (neomoon-usage--exhaustion data 'five now) (neomoon-usage--exhaustion data 'seven now)))

(defun neomoon-usage--when (at now &optional short)
  "AT as \"today 16:40\", \"tomorrow 10:51\" or \"Wed 10:51\" relative to NOW.
SHORT writes tmrw and drops today."
  (let ((gap (- (time-to-days at) (time-to-days now)))
        (clock (format-time-string "%H:%M" at)))
    (cond ((<= gap 0) (if short clock (concat "today " clock)))
          ((= gap 1) (concat (if short "tmrw " "tomorrow ") clock))
          (t (format-time-string "%a %H:%M" at)))))

(defun neomoon-usage-forecast-text (data &optional now)
  "Why the indicator warns: the pace and when the window runs out, or nil.
Only when DATA predicts exhaustion before a reset."
  (let ((now (or now (float-time))))
    (when-let* ((hit (neomoon-usage--first-exhaustion data now)))
      (let* ((five (equal (car hit) "5h"))
             (rate (plist-get data (if five :five-rate :seven-rate)))
             (reset (plist-get data (if five :five-reset :seven-reset))))
        (concat (format "At the %s pace%s, the %s limit runs out %s"
                        (if five "recent" "last 24h")
                        (if (numberp rate) (format " (%.1f%%/h)" rate) "")
                        (if five "5-hour" "7-day") (neomoon-usage--when (cdr hit) now))
                (if (numberp reset)
                    (format ", %dh before it resets at %s."
                            (round (- reset (cdr hit)) 3600) (neomoon-usage--when reset now))
                  "."))))))

(defvar neomoon-usage-map
  (let ((map (make-sparse-keymap)) (cmd #'neomoon-usage-open))
    (dolist (line '(mode-line header-line tab-bar tab-line)) (define-key map (vector line 'mouse-1) cmd))
    (define-key map (kbd "RET") cmd)
    (widgetry-click-bind map))
  "Clicking the indicator.")

(defun neomoon-usage-format-string (data &optional style now)
  "DATA as the indicator text.  STYLE is `full' (bars) or `compact'; nil means
`neomoon-usage-format'.  No number reads \"usage ?\"; 5h shows while live."
  (let* ((now (or now (float-time))) (bar (eq (or style neomoon-usage-format) 'full))
         (five (plist-get data :five)) (seven (plist-get data :seven))
         (text (if (not (or (numberp five) (numberp seven))) (propertize "usage ?" 'face 'shadow)
                 (concat (when (numberp five) (neomoon-usage--part "5h" five (plist-get data :five-reset) bar now))
                         (when (and (numberp five) (numberp seven)) (propertize " · " 'face 'shadow))
                         (when (numberp seven)
                           (neomoon-usage--part "7d" seven (plist-get data :seven-reset) bar now))
                         (when-let* ((hit (neomoon-usage--first-exhaustion data now)))
                           (propertize (format (if bar " %s ⚠ out %s" " %s⚠ %s") (car hit)
                                               (neomoon-usage--when (cdr hit) now (not bar)))
                                       'face 'neomoon-usage-error))))))
    (propertize text 'keymap neomoon-usage-map 'mouse-face 'highlight
                'help-echo (or (neomoon-usage-forecast-text data now) "Plan usage: click for the forecast"))))

;;;; Reading and cache

(defun neomoon-usage--parse-forecast ()
  "The forecast in this buffer as an alist.
Its `series' (nine tenths of the file, never read here) is skipped: the keys
before it are parsed alone."
  (goto-char (point-min))
  (let* ((from (and (re-search-forward "\"five_hour\"[ \t\n]*:" nil t) (match-beginning 0)))
         (to (and from (re-search-forward ",[ \t\n]*\"series\"[ \t\n]*:" nil t) (match-beginning 0))))
    (if (and from to (< from to))
        (json-parse-string (concat "{" (buffer-substring-no-properties from to) "}")
                           :object-type 'alist :null-object nil)
      (json-parse-string (buffer-string) :object-type 'alist :null-object nil))))

(defun neomoon-usage--read ()
  "The newest usage as a plist.
Samples give the numbers, the forecast file the exhaustion times."
  (let* ((row (ignore-errors
                (require 'claude-agent)
                (car (claude-agent--select
                      "select five_hour_used, five_hour_resets_at, seven_day_used, seven_day_resets_at
                       from samples where five_hour_used is not null order by ts desc limit 1"))))
         (fc (ignore-errors (neomoon-store-file neomoon-usage-forecast-file #'neomoon-usage--parse-forecast)))
         (five (alist-get 'five_hour fc)) (seven (alist-get 'seven_day fc))
         (reset5 (if row (nth 1 row) (alist-get 'resets_at five))) ; no live 5h window, no 5h part
         (live (and (numberp reset5) (> reset5 (float-time)))))
    (when (or row fc)
      (list :five (and live (if row (nth 0 row) (alist-get 'used five)))
            :five-reset (and live reset5)
            :seven (if row (nth 2 row) (alist-get 'used seven))
            :seven-reset (if row (nth 3 row) (alist-get 'resets_at seven))
            :five-rate (alist-get 'rate_per_hour five)
            :seven-rate (alist-get 'last_24h_per_hour seven)
            :five-exhausted (alist-get 'exhausted_at five)
            :seven-exhausted (alist-get 'exhausted_at seven)))))

(defvar neomoon-usage-read-function #'neomoon-usage--read "Returns the usage plist, or nil.")
(defvar neomoon-usage--cache nil "(TIME . DATA) of the last read.")
(defvar neomoon-usage--timer nil "The refresh timer, or nil.")
(defvar neomoon-usage--segment "" "The indicator text shown in the mode line or tab bar.")
(put 'neomoon-usage--segment 'risky-local-variable t)

(defun neomoon-usage-refresh ()
  "Read the usage again into the cache and the indicator."
  (setq neomoon-usage--cache (cons (float-time) (condition-case nil (funcall neomoon-usage-read-function)
                                                (error nil))))
  (let ((text (neomoon-usage-format-string (cdr neomoon-usage--cache))))
    (unless (equal-including-properties text neomoon-usage--segment)
      (setq neomoon-usage--segment text)
      (force-mode-line-update t)))
  (cdr neomoon-usage--cache))

(defun neomoon-usage-data ()
  "The cached usage plist, or nil.  Reads it when nothing is cached, and when the
cache is stale while no timer keeps it fresh."
  (when (or (not neomoon-usage--cache)
            (and (not neomoon-usage--timer)
                 (> (- (float-time) (car neomoon-usage--cache)) neomoon-usage-interval)))
    (neomoon-usage-refresh))
  (cdr neomoon-usage--cache))

;;;; The frame-wide indicator

(defun neomoon-usage--tab-bar ()
  `((neomoon-usage menu-item ,neomoon-usage--segment ignore)))

(defun neomoon-usage-frame-spot (&optional frame)
  "Where `frame' position shows the indicator on FRAME: `tab-bar' when it has
a tab bar, else `header' (the board's and the compose box's header line)."
  (if (> (or (frame-parameter frame 'tab-bar-lines) 0) 0) 'tab-bar 'header))

(defun neomoon-usage-header-p (&optional frame)
  "Non-nil when the header lines of FRAME carry the indicator: the position is
`frame' and FRAME has no tab bar."
  (and (eq neomoon-usage-position 'frame) (eq (neomoon-usage-frame-spot frame) 'header)))

(defun neomoon-usage-header ()
  "The indicator for a header line (`:eval'): its text when
`neomoon-usage-header-p' holds for this buffer's frame, else nil."
  (when (and (neomoon-usage-header-p
              (window-frame (or (get-buffer-window (current-buffer) t) (selected-window))))
             (not (equal neomoon-usage--segment "")))
    (concat neomoon-usage--segment " ")))

(defun neomoon-usage-open ()
  "Open the forecast: Grafana or the dashboard, by `neomoon-usage-action'."
  (interactive)
  (if (eq neomoon-usage-action 'grafana)
      (browse-url neomoon-usage-url)
    (if (fboundp 'claude-dashboard) (claude-dashboard) (user-error "The dashboard app is off"))))

(defun neomoon-usage-stop ()
  "Remove the indicator and its timer."
  (interactive)
  (neomoon-sched-cancel 'usage)
  (setq neomoon-usage--timer nil
        global-mode-string (remove '(:eval neomoon-usage--segment) global-mode-string))
  (when (boundp 'tab-bar-format) (setq tab-bar-format (remq #'neomoon-usage--tab-bar tab-bar-format))))

(defun neomoon-usage-start ()
  "Show the indicator at `neomoon-usage-position'.
It refreshes every `neomoon-usage-interval' seconds."
  (interactive)
  (neomoon-usage-stop)
  (pcase neomoon-usage-position
    ('mode-line (setq global-mode-string
                      (append (if (listp global-mode-string) global-mode-string (list global-mode-string))
                              '((:eval neomoon-usage--segment)))))
    ((or 'tab-bar 'frame) (require 'tab-bar)
              (setq tab-bar-format (append tab-bar-format '(neomoon-usage--tab-bar)))))
  (setq neomoon-usage--timer
        (neomoon-sched-every neomoon-usage-interval
                             (lambda () (with-demoted-errors "usage: %S" (neomoon-usage-refresh)))
                             'usage :delay 0)))

(provide 'neomoon-usage)
;;; neomoon-usage.el ends here
