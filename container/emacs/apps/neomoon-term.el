;;; neomoon-term.el --- The host terminal's mirror: the pending proposal and its screen, read only -*- lexical-binding: t -*-

;; core/neomoon-term (docs/host-term.md) mirrors each host terminal into a read-only directory,
;; $NEOMOON_TERM_MIRROR: <name>/state.json (seq, private, the pending proposal and its state,
;; last_proposal, exit_code) and <name>/screen.txt.  This file shows that mirror: the desktop
;; view `neomoon-term' and the phone's TERMINAL section of Work, which a tap opens in full.  The
;; views only read, and nothing here writes to the mirror or the terminal.  The API entries
;; `term read' and `term propose' are here too: a proposal is one request file in the spool,
;; which the host sanitizes and pastes at an idle prompt; the user presses RET in the terminal.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'neomoon-button)
(require 'neomoon-store)
(require 'neomoon-view)

(defcustom neomoon-term-mirror-dir
  (expand-file-name (or (getenv "NEOMOON_TERM_MIRROR") "~/.local/state/neomoon-term/mirror"))
  "The read-only mirror of the host terminals (a mounted copy of its directory)."
  :type 'directory :group 'claude)

(defcustom neomoon-term-tail-lines 12
  "How many of the screen's last lines a view shows."
  :type 'integer :group 'claude)

(defconst neomoon-term-buffer "*neomoon term*")

(defvar neomoon-term--stores nil "The stores the open view redraws on.")

;;;; The model: one item per terminal in the mirror

(defun neomoon-term--text (value)
  "VALUE as a string: JSON null and non-strings read as empty."
  (if (stringp value) value ""))

(defun neomoon-term--item (name)
  "The item of the terminal NAME, or nil when its state does not read."
  (let* ((dir (expand-file-name name neomoon-term-mirror-dir))
         (state (neomoon-store-file (expand-file-name "state.json" dir) #'neomoon-store--json))
         (pending (alist-get 'pending state))
         (private (eq (alist-get 'private state) t))
         (screen (and (not private)
                      (neomoon-store-file (expand-file-name "screen.txt" dir) (lambda () (buffer-string))))))
    (when state
      (list :name name :seq (alist-get 'seq state) :private private
            :state (if (listp pending) (neomoon-term--text (alist-get 'state pending)) "")
            :why (if (listp pending) (neomoon-term--text (alist-get 'why pending)) "")
            :text (if (listp pending) (neomoon-term--text (alist-get 'text pending)) "")
            :last (neomoon-term--text (alist-get 'last_proposal state))
            :exit (let ((code (alist-get 'exit_code state))) (if (numberp code) code ""))
            :tail (if (stringp screen)
                      (string-join (last (split-string (string-trim-right screen) "\n") neomoon-term-tail-lines) "\n")
                    "")))))

(defun neomoon-term-items ()
  "The items of every terminal in the mirror; nil when it is not mounted."
  (when (file-directory-p neomoon-term-mirror-dir)
    (delq nil (mapcar #'neomoon-term--item
                      (seq-filter (lambda (n) (file-regular-p (expand-file-name (concat n "/state.json") neomoon-term-mirror-dir)))
                                  (directory-files neomoon-term-mirror-dir nil "\\`[^.]"))))))

;;;; Drawing, for the desktop buffer and the phone alike

(defun neomoon-term--item-text (it width)
  "The text of item IT, WIDTH columns: its proposal and the tail of its screen."
  (let ((name (plist-get it :name)) (text (plist-get it :text)) (state (plist-get it :state)))
    (concat
     (propertize (format "%s%s\n" name (if (eq (plist-get it :private) t) "  private: mirror paused" "")) 'face 'bold)
     (cond ((string-empty-p text)
            (propertize (concat "  no proposal"
                                (let ((last (plist-get it :last))) (if (string-empty-p last) "" (format " (last: %s)" last)))
                                "\n")
                        'face 'shadow))
           (t (concat (propertize (format "  proposal (%s)" state) 'face 'warning)
                      (let ((why (plist-get it :why))) (if (string-empty-p why) "" (concat ": " why)))
                      "\n  " (truncate-string-to-width text (max 20 (- width 4)) nil nil "…") "\n"
                      (propertize "  Press RET in the terminal to run it; nothing runs from here.\n" 'face 'shadow))))
     (let ((tail (plist-get it :tail)))
       (if (string-empty-p tail) ""
         (concat (propertize "  screen\n" 'face 'shadow)
                 (mapconcat (lambda (l) (concat "  " (truncate-string-to-width l (max 20 (- width 4)) nil nil "…") "\n"))
                            (split-string tail "\n") "")))))))

(defun neomoon-term--layout (items _width)
  "ITEMS as (NAME ITEM) pairs."
  (mapcar (lambda (it) (list (plist-get it :name) it)) items))

(defun neomoon-term--nodes (layout viewport)
  "The nodes of LAYOUT: one per terminal, or the note that none is mirrored."
  (let ((width (or (plist-get viewport :width) 80)))
    (if layout
        (mapcar (lambda (pair) (list (car pair) (cons width (cadr pair))
                                     (lambda () (insert (neomoon-term--item-text (cadr pair) width) "\n"))))
                layout)
      (list (list 'empty 0 (propertize (format "  No terminal is mirrored.  Start one on the host with `neom term`, and mount %s read only.\n"
                                               neomoon-term-mirror-dir)
                                       'face 'shadow))))))

(neomoon-view-define 'term
  :model #'neomoon-term-items
  :layout #'neomoon-term--layout
  :text #'neomoon-term--nodes)

;;;; The desktop buffer

(defun neomoon-term-redraw ()
  "Redraw the view."
  (interactive)
  (when-let* ((buffer (get-buffer neomoon-term-buffer)))
    (let ((inhibit-read-only t)) (neomoon-view-render 'term buffer))))

(defvar neomoon-term-mode-map
  (let ((map (make-sparse-keymap)))
    (when (fboundp 'neomoon-bind-common) (neomoon-bind-common map #'neomoon-term-redraw))
    map))

(define-derived-mode neomoon-term-mode special-mode "Term"
  "The host terminals' mirror, read only: proposal and screen tail.
Nothing is inserted from here; RET in the terminal runs a proposal.
g redraws, q quits.
\\{neomoon-term-mode-map}"
  (setq truncate-lines t)
  (setq-local revert-buffer-function (lambda (&rest _) (neomoon-term-redraw)))
  (when (fboundp 'claude-header) (claude-header "Terminal" "read only · gr redraw · q quit")))

(defun neomoon-term--watch ()
  "Redraw the view when a mirrored file changes."
  (dolist (it (neomoon-term-items))
    (dolist (file '("state.json" "screen.txt"))
      (let ((store (neomoon-store-open 'json (expand-file-name (concat (plist-get it :name) "/" file) neomoon-term-mirror-dir))))
        (unless (memq store neomoon-term--stores)
          (push store neomoon-term--stores)
          (neomoon-store-subscribe store (lambda (_) (neomoon-term-redraw)))
          (neomoon-store-watch store))))))

;;;###autoload
(defun neomoon-term ()
  "Show the host terminals: each one's pending proposal and screen tail."
  (interactive)
  (with-current-buffer (get-buffer-create neomoon-term-buffer)
    (unless (derived-mode-p 'neomoon-term-mode) (neomoon-term-mode)))
  (pop-to-buffer neomoon-term-buffer)
  (neomoon-term-redraw)
  (neomoon-term--watch))

;;;; For agents: read the mirror, propose a command (API entries term read, term propose)

(defcustom neomoon-term-spool-dir
  (expand-file-name (or (getenv "NEOMOON_TERM_SPOOL") "~/claude/.services/host-term"))
  "The spool whose requests/ the host terminal reads proposals from."
  :type 'directory :group 'claude)

(defconst neomoon-term-max-text 400 "The host refuses a longer proposal.")
(defconst neomoon-term-max-why 120 "The host cuts a longer reason.")
(defconst neomoon-term-asked-max 90
  "Seconds after which a proposal with an `asked' time is refused as late.")

(defconst neomoon-term-not-shared
  "host terminal not shared: the containers mount its mirror from the next home-manager switch and neom container restart"
  "What a caller is told while the mirror is not mounted.")

(defun neomoon-term-shared-p ()
  "Non-nil when the mirror is mounted here."
  (file-directory-p neomoon-term-mirror-dir))

(defun neomoon-term--pick (name)
  "The item of terminal NAME (nil: the only or first one); a `user-error' says
why there is none."
  (unless (neomoon-term-shared-p) (user-error "%s" neomoon-term-not-shared))
  (let ((items (neomoon-term-items)))
    (or (if name (seq-find (lambda (it) (equal (plist-get it :name) name)) items) (car items))
        (user-error "No host terminal%s is open: on the host, neom term run"
                    (if name (format " named %s" name) "")))))

(defun neomoon-term-read (&optional name lines)
  "The state of host terminal NAME and the last LINES (40) of its screen.
The exit code is that of the last command the shell marked (OSC 133)."
  (let* ((neomoon-term-tail-lines (or lines 40))
         (it (neomoon-term--pick name))
         (text (plist-get it :text)))
    (concat (format "terminal %s  seq %s  exit %s  last proposal %s\n" (plist-get it :name)
                    (or (plist-get it :seq) "?")
                    (let ((code (plist-get it :exit))) (if (equal code "") "unknown" code))
                    (let ((last (plist-get it :last))) (if (string-empty-p last) "none" last)))
            (cond ((plist-get it :private) "private: the mirror is paused, the screen is not shown\n")
                  ((string-empty-p text) "no pending proposal\n")
                  (t (format "pending proposal (%s): %s\n" (plist-get it :state) text)))
            (if (plist-get it :private) ""
              (format "--- screen, last %d lines\n%s\n" neomoon-term-tail-lines (plist-get it :tail))))))

(defun neomoon-term-propose (text &optional why name)
  "Ask host terminal NAME to pre-type TEXT at its prompt, for the reason WHY.
Only the user's RET there runs it.  The limits the host applies are checked
here first, so a refusal has a reason: one line, 400 characters, one pending
proposal.  Return a line that says what to expect; a `user-error' refuses."
  (let* ((text (string-trim (or text "")))
         (why (truncate-string-to-width (string-trim (or why "")) neomoon-term-max-why))
         (dir (expand-file-name "requests" neomoon-term-spool-dir))
         (it (and (neomoon-term-shared-p) (neomoon-term--pick name))))
    (cond ((string-empty-p text) (user-error "Nothing to propose"))
          ((string-match-p "[\n\r]" text)
           (user-error "A proposal is one line: join the commands with ; yourself"))
          ((> (length text) neomoon-term-max-text)
           (user-error "A proposal is at most %d characters, this has %d"
                       neomoon-term-max-text (length text)))
          ((and it (not (string-empty-p (plist-get it :text))))
           (user-error "A proposal is already pending in the host terminal (%s): %s"
                       (plist-get it :state) (plist-get it :text)))
          ((not (file-directory-p dir))
           (user-error "No host terminal has run here: on the host, neom term run")))
    (let* ((id (format "%d-%06x" (floor (float-time)) (random #xffffff)))
           (tmp (expand-file-name (concat "new-" id ".tmp") dir))
           (coding-system-for-write 'utf-8-unix))
      (write-region (json-serialize `((term . ,(or name "")) (text . ,text) (why . ,why)))
                    nil tmp nil 'silent)
      (rename-file tmp (expand-file-name (concat "term-" id ".json") dir)))
    (if it "proposed: it appears at the host terminal's prompt when idle (dropped after 60 s); \
the user presses RET there. Read the outcome with term read."
      (concat "proposed blind, dropped after 60 s unless a terminal is open and idle; "
              neomoon-term-not-shared))))

(defvar neomoon-api-result-max)
(declare-function neomoon-api-register "neomoon-api")
(declare-function neomoon-api--fail "neomoon-api")

(defun neomoon-term--api (fn &rest args)
  "Call FN with ARGS; its `user-error' is the API's refusal."
  (condition-case err (apply fn args)
    (user-error (neomoon-api--fail 'failed "%s" (error-message-string err)))))

(with-eval-after-load 'neomoon-api
  (neomoon-api-register
   "term read" "The host terminal (neom term): its state line (seq, the exit code of the last command, the last proposal's outcome ran|dropped|refused|expired), the pending proposal and the last LINES lines of its screen, redacted by the host.  Read-only.  Fails with the host command to run while the mirror is not mounted here or no terminal is open."
   '((name string) (lines int :default 40 :max 400))
   (lambda (name lines)
     (setq neomoon-api-result-max 40000)
     (neomoon-term--api #'neomoon-term-read name lines)))
  (neomoon-api-register
   "term propose" "Pre-type TEXT (one line, at most 400 characters) at the prompt of the host terminal NAME, with the reason WHY (120 characters) shown above it as \"a container proposes\".  Nothing runs: the user reads it there and presses RET, or C-c to drop it.  One pending proposal at a time, six a minute; one that finds no idle prompt in 60 s is dropped.  Then read the outcome and the output with term read.  ASKED (epoch seconds, sent by a device's button) refuses a call that is over 90 s old."
   '((text string :required t) (why string) (name string) (asked int))
   (lambda (text why name asked)
     ;; a phone's action can wait in its outbox: never propose long after the press
     (when (and asked (> (- (float-time) asked) neomoon-term-asked-max))
       (neomoon-api--fail 'failed "asked %d s ago: too late to appear in the terminal, ask again"
                          (- (float-time) asked)))
     (neomoon-term--api #'neomoon-term-propose text why name))))

;;;; The phone: the glance carries the items, Work lists them, a tap opens one

(defvar claude-phone-term nil "The name of the terminal the `term' view shows.")
(declare-function claude-phone--section "claude-phone")
(declare-function claude-phone--row "claude-phone")
(declare-function claude-phone--view "claude-phone")

(defun neomoon-term-glance-field ()
  "The glance field of the terminals, nothing when none is mirrored."
  (when-let* ((items (ignore-errors (neomoon-term-items))))
    ;; JSON has no nil: a flag is t or :false, a missing seq 0
    (list :term (vconcat (mapcar (lambda (it) (plist-put (plist-put (copy-sequence it) :private (if (plist-get it :private) t :false))
                                                         :seq (or (plist-get it :seq) 0)))
                                 items)))))

(defun neomoon-term-phone-section (glance)
  "The TERMINAL rows of GLANCE: a proposal or a quiet state; a tap opens it."
  (when-let* ((items (append (plist-get glance :term) nil)))
    (claude-phone--section "TERMINAL")
    (dolist (it items)
      (let ((text (plist-get it :text)) (name (plist-get it :name)))
        (claude-phone--row (if (string-empty-p text) "○" "●") (if (string-empty-p text) 'shadow 'warning)
                           name
                           (if (string-empty-p text) "no proposal"
                             (truncate-string-to-width text (max 10 (- (window-width) 6)) nil nil "…"))
                           (lambda () (setq claude-phone-term name) (claude-phone--view 'term)))))))

(defun neomoon-term-phone-view (view glance)
  "The `term' VIEW: terminal `claude-phone-term' of GLANCE after a Back button.
Non-nil when VIEW is it."
  (when (eq view 'term)
    (insert (neomoon-button "Back" 'secondary (lambda () (claude-phone--view 'work)) t) "\n\n")
    (if-let* ((it (seq-find (lambda (i) (equal (plist-get i :name) claude-phone-term)) (append (plist-get glance :term) nil))))
        (insert (neomoon-term--item-text it (window-width)))
      (insert (propertize "This terminal is no longer mirrored." 'face 'shadow) "\n"))
    t))

(provide 'neomoon-term)
;;; neomoon-term.el ends here
