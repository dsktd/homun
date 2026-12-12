;;; neomoon-tools.el --- One menu for Neomoon's tools -*- coding: utf-8; lexical-binding: t -*-

;; `neomoon-tools' is a transient with every claude command in one place, bound
;; to SPC o c. The suffixes come from `neomoon-tools-registry': adding a tool is
;; one entry (group, key, description, command).

(require 'neomoon-paths)
(require 'neomoon-apps)
(require 'subr-x)
(require 'color)
(require 'transient)
(require 'claude-identity)
(require 'neomoon-host)
(declare-function neomoon-stage-load-parts "neomoon-stage")
(declare-function neomoon-stage-bind-start "neomoon-stage-bind")
(declare-function neomoon-stage-work-start "neomoon-stage-work")
(autoload 'claude-signin "claude-signin" "Renew the manager's Claude sign-in." t)
(autoload 'claude-update-restart "claude-update" "Recreate the containers." t)
(autoload 'claude-todos "claude-todos" "Show the session's todos." t)
(autoload 'claude-events "claude-events" "Show the event log." t)
(autoload 'claude-doctor "claude-doctor" "Show the health of everything Neomoon runs." t)
(autoload 'claude-pair-phone "claude-pair" "Pair a phone with the Neomoon gateway." t)

(defvar neomoon-tools-digest-dir (neomoon-service-file "digest/")
  "Where the daily digest files (YYYY-MM-DD.md) are.")
(defvar neomoon-tools-reports-dir
  (neomoon-service-file "mechanic/reports/")
  "Where the Mechanic's reports are, one file per report, named by time.")
(defun neomoon-tools--newest (dir regexp)
  "The newest file in DIR matching REGEXP, by name."
  (car (last (and (file-directory-p dir) (directory-files dir t regexp)))))

(defun neomoon-tools--visit (file what)
  "Open FILE, or say there is no WHAT."
  (if file (find-file file) (user-error "No %s" what)))

(defun neomoon-tools-open-digest ()
  "Open the newest daily digest."
  (interactive)
  (neomoon-tools--visit
   (neomoon-tools--newest neomoon-tools-digest-dir "\\`[0-9-]+\\.md\\'") "digest"))

(defun neomoon-tools-open-report ()
  "Open the Mechanic's newest report."
  (interactive)
  (neomoon-tools--visit
   (neomoon-tools--newest neomoon-tools-reports-dir "\\.md\\'") "report"))

(defun neomoon-tools-list-services ()
  "List the container's services."
  (interactive)
  (shell-command "claude-services list" "*claude-services*"))

(autoload 'neomoon-activity "neomoon-activity" nil t)

(eval-and-compile
  (defconst neomoon-tools-registry
    '(("Now"
       ("B" "Bench" claude-board)
       ("u" "Updates" neomoon-updates)
       ("W" "For you" neomoon-for-you)
       ("J" "Background tasks" claude-agent-tasks)
       ("o" "Show focus here" claude-focus-show-here)
       ("l" "Restore layout" neomoon-layout-restore)
       ("L" "Reset layout to the default" neomoon-layout-reset)
       ("z" "Focus: transcript and compose only" neomoon-layout-focus-toggle)
       ("V" "Open or close the collapsed board or stage" neomoon-layout-expand)
       ("e" "Event log" claude-events)
       ("i" "Activity: what the agent is looking at" neomoon-activity))
      ("Ask"
       ("c" (lambda () (format "Compose to %s" claude-agent-name)) claude-compose)
       ("r" "Next role" neomoon-switch-role)
       ("N" "Previous role" neomoon-switch-role-previous)
       ("A" "Quick question" neomoon-ask))
      ("Work"
       ("w" "Treebundel" treebundel :if (lambda () (fboundp (quote treebundel)))))
      ("Ops"
       ("s" "Status page" claude-status)
       ("S" "Refresh schedules" claude-sched-refresh)
       ("v" "Services" neomoon-tools-list-services)
       ("D" "Doctor" claude-doctor)
       ("P" "Pair phone" claude-pair-phone)
       ("I" "Sign in" claude-signin)
       ("R" "Recreate containers" claude-update-restart))
      ("Reports"
       ("g" "Today's digest" neomoon-tools-open-digest)
       ("b" "Newest Mechanic report" neomoon-tools-open-report
        :if (lambda () (neomoon-has 'mechanic)))))
    "The menu of `neomoon-tools': (GROUP (KEY DESCRIPTION COMMAND)...) per group."))

(defmacro neomoon-tools--define ()
  "Define the prefix `neomoon-tools' from `neomoon-tools-registry'."
  `(transient-define-prefix neomoon-tools ()
     "Open one of Neomoon's tools."
     ,@(mapcar (lambda (group) `[,(car group) ,@(cdr group)])
               neomoon-tools-registry)))

(neomoon-tools--define)

;; Apps add their entries to the Now group (point `tools-now'), each after "B": declare them in
;; reverse to read in order.
(neomoon-apps-transient 'neomoon-tools 'tools-now "B")
;; Likewise the Ask group after "A", the Work group after "w" and the Ops group after "s".
(neomoon-apps-transient 'neomoon-tools 'tools-ask "A")
(neomoon-apps-transient 'neomoon-tools 'tools-work "w")
(neomoon-apps-transient 'neomoon-tools 'tools-ops "s")

;;; Transcript speakers

(defvar neomoon-tools--roles nil "(STAMP . REGISTRY) of the role registry as last read.")

(defun neomoon-tools--roles ()
  "The role registry, an alist by role key, or nil without a readable one.
Read again only when the file changed: header lines ask for a role at every
redisplay."
  (when-let* ((file (claude-identity-roles-file))
              (attributes (file-attributes file))
              (stamp (list file (file-attribute-size attributes)
                           (file-attribute-modification-time attributes))))
    (unless (equal stamp (car neomoon-tools--roles))
      (setq neomoon-tools--roles
            (cons stamp (ignore-errors (json-read-file file)))))
    (cdr neomoon-tools--roles)))

(defun neomoon-tools--role-pinned (file)
  "\"manager\" when FILE is the Manager's pinned session (~/.claude/manager-session)."
  (and (equal (ignore-errors (string-trim (with-temp-buffer (insert-file-contents "~/.claude/manager-session")
                                                             (buffer-string))))
              (file-name-base file))
       "manager"))

(defun neomoon-tools--theme-colour (rgb)
  "The role colour RGB (0-255 list) fitted to the active theme, as #RRGGBB.
It keeps its hue but moves towards the default foreground (more on a light
theme, where pastels vanish), so it reads on the theme's background.
The theme is read from a graphic frame when there is one: the selected frame
may resolve no colour (batch, a terminal, the daemon's first frame, where API
calls run).  Without theme colours the role colour is returned as it is."
  (let* ((frame (seq-find #'display-graphic-p (frame-list)))
         (own (mapcar (lambda (v) (/ v 255.0)) rgb))
         (fg (color-name-to-rgb (or (face-foreground 'default frame t) "white") frame))
         (bg (color-name-to-rgb (or (face-background 'default frame t) "black") frame)))
    (apply #'color-rgb-to-hex
           (append (if (and fg bg)
                       (color-blend own fg (- 1 (if (< (apply #'+ bg) 1.5) 0.15 0.45)))
                     own)
                   '(2)))))

(defun neomoon-tools--role-style (role)
  "Plist :name :emoji :color of ROLE, an entry of the role registry.
The colour is computed from the registry's accent and the active theme."
  (let ((rgb (append (alist-get 'colour role) nil)))
    (list :name (alist-get 'name role) :emoji (alist-get 'emoji role)
          :color (and (= (length rgb) 3) (neomoon-tools--theme-colour rgb)))))

(defun neomoon-tools-role-style (key)
  "The style plist of the role named KEY (a string such as \"manager\"), or nil."
  (when-let* ((role (alist-get (intern key) (neomoon-tools--roles))))
    (neomoon-tools--role-style role)))

(defun neomoon-tools-role-subagents (key)
  "How the role KEY (a string) wants its subagents' wisps, an alist or nil.
The `subagents' object of its registry entry: `name', `size' (\"small\" or
\"normal\") and `thread' (false: no thread to the parent wisp)."
  (alist-get 'subagents (alist-get (intern key) (neomoon-tools--roles))))

(defun neomoon-tools-role-colour (&optional key)
  "The colour of the role KEY, else the agents' own, as #RRGGBB.
Wisp, transcript, board and compose take it from here; `neomoon-facelift'
puts the manager's blue in through `neomoon-tools-role-style'."
  (or (and key (plist-get (ignore-errors (neomoon-tools-role-style (format "%s" key))) :color))
      (face-foreground (if (facep 'neomoon-wisp-agent) 'neomoon-wisp-agent 'font-lock-type-face) nil t)))

;;; Neomoon

(declare-function claude-compose--route-for-file "claude-compose")
(declare-function claude-transcript-open "claude-transcript")

(defconst neomoon-cockpit-tab-name claude-agent-name "The tab-bar tab Neomoon lives in.")

(defun neomoon-cockpit--tab ()
  "Select Neomoon's tab, making it when missing, so the user's own layout is
never rebuilt."
  (unless (or noninteractive (not (fboundp 'tab-bar-new-tab)))
    (let ((names (mapcar (lambda (tab) (alist-get 'name tab)) (funcall tab-bar-tabs-function))))
      (cond ((equal (alist-get 'name (tab-bar--current-tab)) neomoon-cockpit-tab-name))
            ((member neomoon-cockpit-tab-name names)
             (tab-bar-select-tab-by-name neomoon-cockpit-tab-name))
            (t (tab-bar-new-tab)
               (tab-bar-rename-tab neomoon-cockpit-tab-name))))))

;;;###autoload
(defun neomoon-cockpit (&optional file)
  "Lay out the selected frame for working with the manager: the Neomoon layout
\(`neomoon-layout-apply') in its own tab, showing the transcript of FILE (the
main session by default); an agent's transcript takes no messages, so point
stays on it."
  (interactive)
  (require 'claude-compose)
  (require 'claude-transcript)
  (neomoon-cockpit--tab)
  (neomoon-layout-apply)
  (require 'neomoon-stage-bind)
  (neomoon-stage-bind-start)
  (require 'neomoon-stage-work)
  (require 'neomoon-stage)
  (neomoon-stage-load-parts)
  (neomoon-stage-work-start)
  (when file
    (claude-transcript-open file)
    (unless (claude-compose--route-for-file file)
      (select-window (neomoon-layout-window 'transcript)))))

(require 'neomoon-layout)
(require 'neomoon-api)
(require 'neomoon-bus-rpc)
(provide 'neomoon-tools)
;;; neomoon-tools.el ends here
