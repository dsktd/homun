;;; nm-term.el --- The host terminal: its screen read only, and a proposal -*- lexical-binding: t -*-

;; core/neomoon-term (docs/host-term.md) runs the user's shell on the host
;; and mirrors it into a directory a container sees only once the user has
;; mounted it.  This app reads that mirror as documents (P1):
;;
;;   "host/term"         ((shared . t) (names NAME...)); nil: not mounted
;;   "host/term/<name>"  state.json's fields, `name' and `screen' (its tail)
;;
;; The view `term' shows one terminal: its state, the pending proposal with
;; its reason, the end of the screen.  It is read only and binds no RET
;; (P4): nothing here can run a command.  `nm-term-propose' writes one
;; request file into the spool; the host sanitizes it, pastes it at an idle
;; prompt and the user presses RET in the terminal itself.  The API entries
;; `term read' and `term propose' are what an agent uses, and a one-line nu
;; or sh block of a reply gets a Run on host button that proposes it.
;; A mirror that is not mounted is said as such, with the host command.

;;; Code:

(require 'seq)
(require 'subr-x)
(require 'nm-paths)
(require 'nm-sched)
(require 'nm-state)
(require 'nm-source)
(require 'nm-view)
(require 'nm-api)
(require 'nm-apps)
(require 'nm-md)
(require 'nm-widget)
(require 'nm-region)

(defcustom nm-term-mirror
  (expand-file-name (or (getenv "NEOMOON_TERM_MIRROR") "~/.local/state/neomoon-term/mirror"))
  "The mirror of the host terminals, a read-only mount of the host's directory."
  :type 'directory :group 'nm)

(defcustom nm-term-lines 60 "How many of the screen's last lines the view shows."
  :type 'integer :group 'nm)

(defconst nm-term-keep 400 "Lines of a screen kept in its document.")
(defconst nm-term-max-text 400 "The host refuses a longer proposal.")
(defconst nm-term-max-why 120 "The host cuts a longer reason.")
(defconst nm-term-asked-max 90 "Seconds after which an `asked' proposal is late.")
(defconst nm-term-languages '("nu" "nushell" "sh" "bash")
  "The fence languages whose one-line block gets Run on host.")
(defconst nm-term-not-shared
  "host terminal not shared: the containers mount its mirror from the next home-manager switch and neom container restart"
  "What is shown and answered while the mirror is not mounted.")

(defun nm-term--spool ()
  "The spool whose requests/ the host terminal reads."
  (or (getenv "NEOMOON_TERM_SPOOL") (nm-service-file "host-term")))

;;; The documents

(defun nm-term--index (dir)
  "The document \"host/term\" of the mirror DIR: the terminals open in it."
  `((shared . t)
    (names . ,(seq-filter (lambda (n) (file-regular-p (expand-file-name (concat n "/state.json") dir)))
                          (directory-files dir nil "\\`[A-Za-z0-9][A-Za-z0-9_-]*\\'")))))

(defun nm-term--one (dir)
  "The document of the terminal whose mirror is DIR, or nil when it is gone."
  (let ((state (expand-file-name "state.json" dir)) (screen (expand-file-name "screen.txt" dir)))
    (when (file-regular-p state)
      (let ((doc (nm-source--json state)))
        `((name . ,(file-name-nondirectory (directory-file-name dir)))
          ,@doc
          ,@(and (not (eq (alist-get 'private doc) t)) (file-regular-p screen)
                 `((screen . ,(string-join (last (split-string (string-trim-right (nm-source-text screen)) "\n")
                                                 nm-term-keep)
                                           "\n")))))))))

(defun nm-term--key (name) "The document key of terminal NAME." (concat "host/term/" name))

(defun nm-term--follow ()
  "Read and watch the document of every terminal the index names.
One that closed is read once more, which empties its document."
  (dolist (key (nm-state-keys))
    (when (and (string-prefix-p "host/term/" key) (nm-get key)
               (not (member (substring key 10) (nm-get "host/term" 'names))))
      (nm-source-read key)))
  (dolist (name (nm-get "host/term" 'names))
    (nm-source-define (nm-term--key name) (lambda () (expand-file-name name nm-term-mirror))
                      #'nm-term--one)
    (nm-source-watch (nm-term--key name))))

(defun nm-term-refresh ()
  "Read the mirror again and watch it: also after it was mounted or a start."
  (interactive)
  (nm-source-watch "host/term")
  (nm-term--follow))

(defvar nm-term--sub nil "The subscription that follows the index.")

(defun nm-term-start ()
  "Read the mirror and follow the terminals that open and close in it."
  (when nm-term--sub (nm-unsubscribe nm-term--sub))
  (setq nm-term--sub (nm-subscribe '("host/term")
                                   (lambda (_) (nm-defer #'nm-term--follow 0 "term follow"))))
  (nm-term-refresh))

(defun nm-term--doc (name)
  "The document of terminal NAME (nil: the first open); a `user-error' says
why there is none."
  (unless (nm-get "host/term" 'shared) (user-error "%s" nm-term-not-shared))
  (let ((name (or name (car (nm-get "host/term" 'names)))))
    (or (and name (nm-get (nm-term--key name)))
        (user-error "No host terminal%s is open: on the host, neom term run"
                    (if name (format " named %s" name) "")))))

;;; The view

(defun nm-term--tail (doc lines)
  "The last LINES lines of the screen of DOC."
  (string-join (last (split-string (or (alist-get 'screen doc) "") "\n") lines) "\n"))

(defun nm-term--nodes (name)
  "The nodes of terminal NAME: what is missing, or head, proposal and screen."
  (let* ((name (or name "main")) (doc (nm-get (nm-term--key name)))
         (pending (alist-get 'pending doc)))
    (cond ((not (nm-get "host/term" 'shared)) `((missing . ,nm-term-not-shared)))
          ((null doc)
           `((missing . ,(format "No host terminal named %s is open: on the host, neom term run" name))))
          (t `((head . ,(list name (alist-get 'seq doc) (eq (alist-get 'private doc) t)
                              (alist-get 'exit_code doc) (alist-get 'last_proposal doc)))
               (proposal . ,(and pending (list (alist-get 'state pending) (alist-get 'why pending)
                                               (alist-get 'text pending))))
               (screen . ,(nm-term--tail doc nm-term-lines)))))))

(defun nm-term--draw (data _name)
  "The text of the node DATA."
  (pcase data
    ((pred stringp) (concat (propertize data 'face 'nm-code) "\n"))
    (`(,(and (pred stringp) name) ,seq ,private ,exit ,last)
     (concat (propertize (format "host terminal %s" name) 'face 'nm-bold)
             (propertize (format "  read only  seq %s  exit %s%s\n" (or seq "?") (or exit "unknown")
                                 (if last (format "  last proposal %s" last) ""))
                         'face 'nm-time)
             (if private (propertize "private: the mirror is paused\n" 'face 'nm-error) "")))
    (`(,state ,why ,text)
     (concat (propertize (format "proposal (%s)" state) 'face 'nm-status-run)
             (if (string-empty-p (or why "")) "" (concat ": " why)) "\n  "
             (propertize text 'face 'nm-code) "\n"
             (propertize "Press RET in the host terminal to run it; nothing runs from here.\n"
                         'face 'nm-time)))
    (_ (propertize "no pending proposal\n" 'face 'nm-time))))

(nm-defview term
  :reads (lambda (name) (list (list "host/term") (list (nm-term--key (or name "main")))))
  :nodes #'nm-term--nodes
  :draw #'nm-term--draw
  :keys (define-keymap "g" #'nm-term-redraw)
  :args (lambda () (nm-get "host/term" 'names)))

(defun nm-term-redraw ()
  "Read the mirror again and draw the view."
  (interactive)
  (nm-term-refresh)
  (nm-view-render))

(defun nm-term (&optional name)
  "Show the host terminal NAME (default main), read only, in the stage region."
  (interactive)
  (nm-term-refresh)
  (nm-region-pin 'stage 'term (or name (car (nm-get "host/term" 'names)) "main")))

;;; For agents: read and propose

(defun nm-term-read (&optional name lines)
  "The state of host terminal NAME and the last LINES (40) of its screen.
The exit code is that of the last command the shell marked (OSC 133)."
  (nm-term-refresh)
  (let* ((doc (nm-term--doc name)) (pending (alist-get 'pending doc)) (lines (or lines 40))
         (private (eq (alist-get 'private doc) t)))
    (concat (format "terminal %s  seq %s  exit %s  last proposal %s\n" (alist-get 'name doc)
                    (or (alist-get 'seq doc) "?") (or (alist-get 'exit_code doc) "unknown")
                    (or (alist-get 'last_proposal doc) "none"))
            (cond (private "private: the mirror is paused, the screen is not shown\n")
                  (pending (format "pending proposal (%s): %s\n" (alist-get 'state pending)
                                   (alist-get 'text pending)))
                  (t "no pending proposal\n"))
            (if private "" (format "--- screen, last %d lines\n%s\n" lines (nm-term--tail doc lines))))))

(defun nm-term-propose (text &optional why name)
  "Ask host terminal NAME to pre-type TEXT at its prompt, for the reason WHY.
Only the user's RET there runs it.  The host's limits are checked here
first, so a refusal has a reason: one line, 400 characters, one pending
proposal.  Return a line that says what to expect; a `user-error' refuses."
  (nm-term-refresh)
  (let* ((text (string-trim (or text "")))
         (why (truncate-string-to-width (string-trim (or why "")) nm-term-max-why))
         (dir (expand-file-name "requests" (nm-term--spool)))
         (doc (and (nm-get "host/term" 'shared) (nm-term--doc name)))
         (pending (alist-get 'pending doc)))
    (cond ((string-empty-p text) (user-error "Nothing to propose"))
          ((string-match-p "[\n\r]" text)
           (user-error "A proposal is one line: join the commands with ; yourself"))
          ((> (length text) nm-term-max-text)
           (user-error "A proposal is at most %d characters, this has %d" nm-term-max-text (length text)))
          (pending (user-error "A proposal is already pending in the host terminal (%s): %s"
                               (alist-get 'state pending) (alist-get 'text pending)))
          ((not (file-directory-p dir))
           (user-error "No host terminal has run here: on the host, neom term run")))
    (let* ((id (format "%d-%06x" (floor (float-time)) (random #xffffff)))
           (tmp (expand-file-name (concat "new-" id ".tmp") dir))
           (coding-system-for-write 'utf-8-unix))
      (write-region (json-serialize `((term . ,(or name "")) (text . ,text) (why . ,why)))
                    nil tmp nil 'silent)
      (rename-file tmp (expand-file-name (concat "term-" id ".json") dir)))
    (if doc "proposed: it appears at the host terminal's prompt when idle (dropped after 60 s); \
the user presses RET there. Read the outcome with term read."
      (concat "proposed blind, dropped after 60 s unless a terminal is open and idle; "
              nm-term-not-shared))))

(nm-api-define "term read" "The host terminal (neom term): state line (seq, exit code of the last command, the last proposal's outcome), the pending proposal and the last LINES lines of its screen. Read only."
    ((name string) (lines int :default 40 :max 400))
  (setq nm-api-result-max 40000)
  (nm-term-read name lines))

(nm-api-define "term propose" "Pre-type TEXT (one line, 400 characters) at the host terminal's prompt with the reason WHY; nothing runs until the user presses RET there. Then read the outcome with term read."
    ((text string :required t) (why string) (name string) (asked int))
  (when (and asked (> (- (float-time) asked) nm-term-asked-max))
    (nm-api-fail 'refused "asked %d s ago: too late to appear in the terminal, ask again"
                 (- (float-time) asked)))
  (nm-term-propose text why name))

;;; Run on host under a one-line nu or sh block

(defun nm-term--fence (draw lang body)
  "The fence LANG with BODY as DRAW gives it, else with Run on host.
The button is for one line: the host would join the lines of a longer block."
  (or (and draw (funcall draw lang body))
      (let ((line (string-trim body)))
        (and (member (downcase lang) nm-term-languages)
             (not (string-empty-p line)) (not (string-match-p "[\n\r]" line))
             (<= (length line) nm-term-max-text)
             (concat (propertize body 'face 'nm-code) "\n"
                     (nm-widget-button
                      "Run on host" 'secondary
                      (lambda ()
                        (message "%s" (condition-case err (nm-term-propose line "Run on host button")
                                        (user-error (concat "Not proposed: " (cadr err))))))))))))

(defun nm-term--hook-fence (&rest _)
  "Put Run on host around the fence function, once; a reload sets it anew."
  (remove-function nm-md-fence-function #'nm-term--fence)
  (add-function :around nm-md-fence-function #'nm-term--fence))

(nm-term--hook-fence)

(nm-app nm-term
  :commands ((nm-term "h" "view" stage))
  :sources (("host/term" (lambda () nm-term-mirror) nm-term--index))
  :points ((nm-start-hook . nm-term-start) (nm-reload-hook . nm-term--hook-fence)))

(provide 'nm-term)
;;; nm-term.el ends here
