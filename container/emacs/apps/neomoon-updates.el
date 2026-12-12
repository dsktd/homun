;;; neomoon-updates.el --- the Updates page: one row per change, a stepper from main to live -*- lexical-binding: t -*-

;; Where each launcher change is on its way to running: landed on main → published → in the pin
;; (the image the host builds) → live in each container (manager, editor, mechanic), and the
;; phone's loaded Elisp.  One action, the one the newest change needs, is a button; a step that
;; runs on the host shows its exact command.
;;
;; The desktop daemon reads the sources (git main of the launcher checkout, origin/main as the
;; publish record, host/state.json's pin, update/images.json's rev per role, the gateway's
;; manifest and the phone's status, the update-ready alarm) into a plist, `neomoon-updates-data'.
;; The glance carries that plist to the phone, and both sides draw it through the `updates' view,
;; so the page is the same text on both.  Nothing here writes a state file.

(require 'neomoon-paths)
(require 'neomoon-clock)
(require 'subr-x)
(require 'neomoon-fold)
(require 'seq)
(require 'neomoon-button)
(require 'neomoon-log-box)
(require 'widgetry-meter)
(require 'neomoon-view)
(require 'neomoon-store)

(declare-function claude-update--source "claude-update")
(declare-function claude-update--git "claude-update")
(declare-function claude-update--host-json "claude-update")
(declare-function claude-update--read "claude-update")
(declare-function claude-update--stage "claude-update")
(declare-function claude-update--file-request "claude-update")
(declare-function claude-update-emacs "claude-update")
(declare-function claude-update-emacs-restart "claude-update")
(declare-function claude-update-emacs-state "claude-update")
(declare-function claude-update-emacs--file "claude-update")
(declare-function claude-update-emacs--path "claude-update")
(declare-function claude-confirm "claude")
(declare-function claude-update-status "claude-update")
(declare-function claude-update-restart "claude-update")
(declare-function claude-header "claude")
(declare-function claude-touch "claude")
(declare-function neomoon-bind-common "claude")
(declare-function neomoon-layout-point "neomoon-layout")
(defvar claude-update-dir)
(defvar claude-update-launcher-dir)
(defvar claude-bus-dir)

(defconst neomoon-updates-steps
  '((main . "main") (published . "published") (pin . "pin")
    (manager . "manager") (editor . "editor") (mechanic . "mechanic"))
  "The steps of a change, in order: KEY and its column label.")

(defconst neomoon-updates-roles '(manager editor mechanic) "The containers whose live rev is a step.")

(defvar neomoon-updates-max-rows 15 "Changes shown, newest first.")

(defvar neomoon-updates-elisp-dir (or (getenv "NEOMOON_ELISP") (getenv "HOMUN_ELISP") "/opt/homun/emacs")
  "The Elisp the gateway serves the phone, as its manifest hashes it.")

(defvar neomoon-updates-devices-dir (neomoon-service-file (concat (neomoon-gateway-service) "devices/"))
  "Paired devices: <name>.json and <name>/status.json.")

;;;; Pure parts: rows and the one action

(defun neomoon-updates-rows (commits sets)
  "Rows for COMMITS ((SHA . SUBJECT)... newest first) and SETS, an alist
\(STEP . TABLE): TABLE holds the shas reachable from that step's rev, or is nil
when the rev is unknown.  Each row is
\(:sha :subject :steps ((STEP . done|todo|unknown)...)).  The rows stop after
the first change that is done everywhere: older ones are too."
  (let (rows)
    (catch 'all-live
      (dolist (c commits)
        (let ((steps (cons '(main . done)
                           (mapcar (lambda (step)
                                     (let ((table (alist-get step sets)))
                                       (cons step (cond ((null table) 'unknown)
                                                        ((gethash (car c) table) 'done)
                                                        (t 'todo)))))
                                   (cdr (mapcar #'car neomoon-updates-steps))))))
          (push (list :sha (car c) :subject (cdr c) :steps steps) rows)
          (when (seq-every-p (lambda (s) (eq (cdr s) 'done)) steps)
            (throw 'all-live nil)))))
    (nreverse rows)))

(defun neomoon-updates-action (row &optional phone-behind)
  "The one action ROW (the newest change) needs, as a plist
\(:label :kind :command):
KIND is `wait' (nothing for the user), `host' (run COMMAND on the host),
`recreate' or `phone'.  PHONE-BEHIND non-nil when the phone has not loaded the
served Elisp."
  (let ((state (lambda (step) (alist-get step (plist-get row :steps)))))
    (cond ((null row) (if phone-behind '(:label "Reload on the phone" :kind phone) '(:label "Up to date" :kind none)))
          ((not (eq (funcall state 'published) 'done))
           '(:label "Waiting to be published" :kind wait))
          ((not (eq (funcall state 'pin) 'done))
           '(:label "Run home-manager switch" :kind host :command "home-manager switch"))
          ((seq-some (lambda (r) (eq (funcall state r) 'todo)) '(manager mechanic))
           '(:label "Recreate (request-update)" :kind recreate :command "sh /opt/homun/request-update.sh"))
          ((eq (funcall state 'editor) 'todo)
           '(:label "Run homun editor restart" :kind host :command "homun editor restart"))
          (phone-behind '(:label "Reload on the phone" :kind phone))
          (t '(:label "Up to date" :kind none)))))

(defun neomoon-updates-manifest-version (files)
  "The gateway's manifest version for FILES, an alist (NAME . SHA256) of the names
it serves (widgetry ones as \"widgetry/NAME\"): the first 8 hex of the sha256 of
\"SHA NAME\\n\" lines, the top level sorted, then widgetry sorted."
  (let ((sorted (sort (copy-sequence files)
                      (lambda (a b)
                        (let ((wa (string-prefix-p "widgetry/" (car a)))
                              (wb (string-prefix-p "widgetry/" (car b))))
                          (if (eq wa wb) (string< (car a) (car b)) wb))))))
    (substring (secure-hash 'sha256 (mapconcat (lambda (f) (format "%s %s\n" (cdr f) (car f))) sorted ""))
               0 8)))

;;;; Pure parts: the channels and the verdict

;; SRC is what the files say, read by `neomoon-updates-sources': :now, :status (host/status.json),
;; :live (host/live.json), :stage (update/stage-state as (WORD EPOCH DETAIL)), :staged
;; (update/staged.json), :running-rev, :log (the text of stage.log), :emacs (the state symbol of
;; `claude-update-emacs-state') and :emacs-at, :dotfiles-ci and :publish ((conclusion . STRING)
;; (at . EPOCH)).  A source that is missing is nil and its channel reads "unknown".  Nothing
;; writes dotfiles-ci or publish yet, so those two read "unknown" until a source exists.
;; Everything returned is JSON-safe (strings, numbers, vectors), so the glance carries it.

(defconst neomoon-updates-channel-names
  '("pin" "image" "live" "emacs" "dotfiles ci" "publish")
  "The channels in page order.")

(defun neomoon-updates--short (rev) (and (stringp rev) (substring rev 0 (min 7 (length rev)))))

(defun neomoon-updates--chan (key noun state word &rest more)
  "A channel plist; MORE adds :age :detail :why :progress :fix :ready :problem."
  (append (list :key key :noun noun :state state :word word) more))

(defun neomoon-updates--unknown (key noun)
  (neomoon-updates--chan key noun "unknown" "unknown"))

(defun neomoon-updates--age (now at) (and (numberp at) (max 0 (- now at))))

(defun neomoon-updates--origin (log)
  "\"built locally\", \"pulled + verified\" or nil, from the text of stage.log."
  (cond ((not (stringp log)) nil)
        ((string-match-p "^building [^ ]+ from launcher" log) "built locally")
        ((string-match-p "^pulling ghcr" log) "pulled + verified")))

(defun neomoon-updates--pin (src)
  (let* ((host (alist-get 'host (plist-get src :status)))
         (state (alist-get 'pin_state host)) (why (alist-get 'pin_why host))
         (rev (neomoon-updates--short (alist-get 'pin host)))
         (detail (concat (or rev "?") " · follow unknown")))
    (pcase state
      ("current" (neomoon-updates--chan "pin" "pin" "good" "current" :detail detail))
      ("held" (neomoon-updates--chan "pin" "pin" "warn" "held" :detail detail
                                   :why (and (stringp why) (not (string-empty-p why)) why)))
      ("failed" (neomoon-updates--chan "pin" "pin" "bad" "failed" :detail detail :problem t
                                     :why (and (stringp why) (not (string-empty-p why)) why)
                                     :fix '(:label "Retry sync" :kind "host" :command "homun host sync")))
      (_ (neomoon-updates--unknown "pin" "pin")))))

(defun neomoon-updates--image (src)
  (let* ((now (plist-get src :now)) (stage (plist-get src :stage))
         (word (car stage)) (at (cadr stage))
         (running (plist-get src :running-rev))
         (staged (alist-get 'rev (plist-get src :staged)))
         (origin (neomoon-updates--origin (plist-get src :log)))
         (retry '(:label "Retry sync" :kind "host" :command "homun host sync")))
    (cond
     ((equal word "building")
      (let* ((n (and (caddr stage) (string-match "\\`\\([0-9]+\\)/\\([0-9]+\\)\\'" (caddr stage))
                     (> (string-to-number (match-string 2 (caddr stage))) 0)
                     (/ (float (string-to-number (match-string 1 (caddr stage))))
                        (string-to-number (match-string 2 (caddr stage)))))))
        (neomoon-updates--chan "image" "image" "warn" "building" :age (neomoon-updates--age now at)
                             :progress (or n 0.0) :detail (and (caddr stage) (format "step %s" (caddr stage))))))
     ((or (equal word "failed") (alist-get 'sync_failed (plist-get src :status)))
      (neomoon-updates--chan "image" "image" "bad" "failed" :age (neomoon-updates--age now at)
                           :problem t :fix retry
                           :detail (and (alist-get 'sync_failed (plist-get src :status))
                                        (format "sync failed for %s"
                                                (neomoon-updates--short (alist-get 'sync_failed (plist-get src :status)))))))
     ((and (stringp staged) (not (equal staged running)))
      (neomoon-updates--chan "image" "image" "warn" "staged" :age (neomoon-updates--age now at) :ready t
                           :detail (string-join (delq nil (list (format "%s → %s" (or (neomoon-updates--short running) "?")
                                                                        (neomoon-updates--short staged))
                                                                origin))
                                                " · ")
                           :fix '(:label "Recreate" :kind "recreate" :command "sh /opt/homun/request-update.sh")))
     ((or stage running)
      (neomoon-updates--chan "image" "image" "good" "current" :age (neomoon-updates--age now (and (equal word "ready") at))
                           :detail (string-join (delq nil (list (neomoon-updates--short running) origin)) " · ")))
     (t (neomoon-updates--unknown "image" "image")))))

(defun neomoon-updates--live (src)
  (let* ((live (plist-get src :live)) (now (plist-get src :now))
         (state (alist-get 'state live)) (why (alist-get 'why live))
         (why (and (stringp why) (not (string-empty-p why)) why))
         (detail (neomoon-updates--short (alist-get 'rev live)))
         (age (neomoon-updates--age now (alist-get 'at live)))
         (retry '(:label "Live on" :kind "live" :command "on")))
    (pcase state
      ("on" (neomoon-updates--chan "live" "live code" "good" "on" :age age :detail detail))
      ("off" (neomoon-updates--chan "live" "live code" "off" "off" :age age))
      ("held" (neomoon-updates--chan "live" "live code" "warn" "held" :age age :detail detail
                                   :why why :problem t :fix retry))
      ("broken" (neomoon-updates--chan "live" "live code" "bad" "broken" :age age :detail detail
                                     :why why :problem t :fix retry))
      (_ (neomoon-updates--unknown "live" "live code")))))

(defun neomoon-updates--emacs (src)
  (let ((age (neomoon-updates--age (plist-get src :now) (plist-get src :emacs-at)))
        (build '(:label "Update Emacs" :kind "emacs")))
    (pcase (plist-get src :emacs)
      ('current (neomoon-updates--chan "emacs" "Emacs build" "good" "current" :age age))
      ('building (neomoon-updates--chan "emacs" "Emacs build" "warn" "building" :age age))
      ('failed (neomoon-updates--chan "emacs" "Emacs build" "bad" "failed" :age age :problem t :fix build))
      ('ready (neomoon-updates--chan "emacs" "Emacs build" "warn" "built" :age age :ready t
                                   :detail "restart applies it"
                                   :fix '(:label "Restart Emacs" :kind "emacs-restart")))
      ('changed (neomoon-updates--chan "emacs" "Emacs build" "warn" "changed" :age age :ready t
                                     :detail "inputs changed since the running build" :fix build))
      (_ (neomoon-updates--unknown "emacs" "Emacs build")))))

(defun neomoon-updates--run (key noun record)
  "A channel for a CI RECORD, (conclusion . STRING) and (at . EPOCH), or unknown."
  (let ((c (alist-get 'conclusion record)))
    (cond ((not (and (stringp c) (not (string-empty-p c)))) (neomoon-updates--unknown key noun))
          ((equal c "success") (neomoon-updates--chan key noun "good" "passed"))
          (t (neomoon-updates--chan key noun "bad" c :problem t)))))

(defun neomoon-updates-channels (src)
  "The channels of SRC, one plist each, in `neomoon-updates-channel-names' order."
  (let ((now (plist-get src :now)))
    (mapcar (lambda (c)
              (if-let* (((null (plist-get c :age)))
                        (record (pcase (plist-get c :key)
                                  ("dotfiles ci" (plist-get src :dotfiles-ci))
                                  ("publish" (plist-get src :publish))))
                        (age (neomoon-updates--age now (alist-get 'at record))))
                  (plist-put c :age age)
                c))
            (list (neomoon-updates--pin src) (neomoon-updates--image src) (neomoon-updates--live src)
                  (neomoon-updates--emacs src)
                  (neomoon-updates--run "dotfiles ci" "dotfiles CI" (plist-get src :dotfiles-ci))
                  (neomoon-updates--run "publish" "publish workflow" (plist-get src :publish))))))

(defun neomoon-updates-verdict (channels)
  "The verdict of CHANNELS: (:kind :text :action).  KIND is broken, ready,
building, unknown or good; ACTION is the one fix, nil when there is none."
  (let ((bad (seq-find (lambda (c) (plist-get c :problem)) channels))
        (ready (seq-find (lambda (c) (plist-get c :ready)) channels))
        (building (seq-find (lambda (c) (equal (plist-get c :word) "building")) channels)))
    (cond
     (bad (list :kind "broken"
                :text (format "Broken: %s %s%s" (plist-get bad :noun) (plist-get bad :word)
                              (if-let* ((why (plist-get bad :why))) (concat ": " why) ""))
                :action (plist-get bad :fix)))
     (ready (list :kind "ready"
                  :text (if (equal (plist-get ready :key) "image")
                            "Update ready: recreate when idle"
                          (format "Update ready: %s" (if (equal (plist-get ready :word) "built")
                                                         "restart Emacs" "update Emacs")))
                  :action (plist-get ready :fix)))
     (building (list :kind "building" :text (format "Updating: %s building" (plist-get building :noun))))
     ((seq-every-p (lambda (c) (equal (plist-get c :state) "unknown")) channels)
      (list :kind "unknown" :text "Unknown: no update data"))
     (t (list :kind "good" :text "All good")))))

(defun neomoon-updates-summary (src)
  "The glance of SRC: (:verdict :channels), JSON-safe."
  (let ((channels (neomoon-updates-channels src)))
    (list :verdict (neomoon-updates-verdict channels) :channels (vconcat channels))))

;;;; Reading the sources (desktop)

(defconst neomoon-updates--skip '("init.el" "cockpit.el" "neomoon.el" "neomoon-elc.el" "homun-elc.el" "claude-pair.el" "homun-init.el")
  "Files the gateway never serves the phone (its clientSkip).")

(defvar neomoon-updates--served-cache nil "(KEY . VERSION) of the last served manifest.")

(defun neomoon-updates-served-version ()
  "The manifest version the gateway serves now, or nil without the Elisp dir.
Recomputed only when a file's time or size changed."
  (when (file-directory-p neomoon-updates-elisp-dir)
    (let* ((names (append (directory-files neomoon-updates-elisp-dir nil "\\`[a-z0-9-]+\\.el\\'")
                          (mapcar (lambda (n) (concat "widgetry/" n))
                                  (ignore-errors
                                    (directory-files (expand-file-name "widgetry" neomoon-updates-elisp-dir)
                                                     nil "\\`widgetry[a-z0-9-]*\\.el\\'")))))
           (names (seq-remove (lambda (n) (member n neomoon-updates--skip)) names))
           (key (mapcar (lambda (n) (let ((a (file-attributes (expand-file-name n neomoon-updates-elisp-dir))))
                                      (list n (file-attribute-size a) (file-attribute-modification-time a))))
                        names)))
      (unless (equal key (car neomoon-updates--served-cache))
        (setq neomoon-updates--served-cache
              (cons key (neomoon-updates-manifest-version
                         (mapcar (lambda (n)
                                   (cons n (with-temp-buffer
                                             (set-buffer-multibyte nil)
                                             (insert-file-contents-literally (expand-file-name n neomoon-updates-elisp-dir))
                                             (secure-hash 'sha256 (current-buffer)))))
                                 names)))))
      (cdr neomoon-updates--served-cache))))

(defun neomoon-updates--json (file)
  (when (file-readable-p file)
    (ignore-errors (with-temp-buffer (insert-file-contents file)
                                     (json-parse-buffer :object-type 'alist :null-object nil :false-object nil)))))

(defun neomoon-updates-phones ()
  "The paired devices as plists (:name :loaded :age): the Elisp version each last
said it loaded and how old that word is."
  (when (file-directory-p neomoon-updates-devices-dir)
    (delq nil
          (mapcar (lambda (f)
                    (let* ((name (file-name-base f))
                           (file (expand-file-name (concat name "/status.json") neomoon-updates-devices-dir))
                           (status (neomoon-updates--json file)))
                      (when status
                        (list :name name
                              :loaded (or (alist-get 'live status) (alist-get 'homun status))
                              :age (floor (- (float-time)
                                             (float-time (file-attribute-modification-time (file-attributes file)))))))))
                  (directory-files neomoon-updates-devices-dir nil "\\`[a-z0-9-]+\\.json\\'")))))

(defun neomoon-updates--set (rev)
  "A hash table of the last commits of the launcher checkout reachable from the
local commit REV comes from, or nil when REV is unknown."
  (when-let* ((rev) (sha (claude-update--source rev))
              (lines (claude-update--git "rev-list" "--max-count=400" sha)))
    (let ((table (make-hash-table :test #'equal)))
      (dolist (l lines) (puthash l t table))
      table)))

(defun neomoon-updates--ready-alarm ()
  "The newest update-ready alarm on the bus, as text, or nil."
  (let ((file (expand-file-name "manager/inbox.jsonl" (or (bound-and-true-p claude-bus-dir)
                                                          (neomoon-service-file "bus")))))
    (when (file-readable-p file)
      (with-temp-buffer
        (insert-file-contents file nil (max 0 (- (file-attribute-size (file-attributes file)) 40000)))
        (goto-char (point-max))
        (when (re-search-backward "\"alarm\": *\"update-ready\"" nil t)
          (let ((m (ignore-errors (json-parse-string (buffer-substring (line-beginning-position) (line-end-position))
                                                     :object-type 'plist))))
            (and m (plist-get m :msg))))))))

(defvar neomoon-updates--cache nil "(TIME . DATA) of the last `neomoon-updates-data'.")

(defun neomoon-updates--lines ()
  "The non-empty lines of the current buffer: a `neomoon-store-file' parser."
  (split-string (buffer-string) "[\n\r]+" t))

(defun neomoon-updates--tail (file lines)
  "The last LINES lines of FILE as a vector, empty when it is unreadable."
  (vconcat (last (neomoon-store-file file #'neomoon-updates--lines) lines)))

(defun neomoon-updates-sources ()
  "Read the files the channels come from into a plist for
`neomoon-updates-summary'."
  (require 'claude-update)
  (let* ((log (expand-file-name "stage.log" claude-update-dir))
         (emacs-state (ignore-errors (claude-update-emacs-state)))
         (emacs-run (ignore-errors (claude-update-emacs--file "update-state"))))
    (list :now (floor (float-time))
          :status (claude-update--host-json "status.json")
          :live (claude-update--host-json "live.json")
          :stage (claude-update--stage)
          :staged (neomoon-updates--json (expand-file-name "staged.json" claude-update-dir))
          :running-rev (claude-update--read "running-rev")
          :log (and (file-readable-p log) (string-join (neomoon-updates--tail log 400) "\n"))
          :emacs emacs-state
          :emacs-at (and (stringp emacs-run) (string-match " \\([0-9]+\\)" emacs-run)
                         (string-to-number (match-string 1 emacs-run))))))

(defun neomoon-updates--rollbacks ()
  "The roles whose previous image is recorded, as a vector of names."
  (let ((images (neomoon-updates--json (expand-file-name "images.json" claude-update-dir))))
    (vconcat (delq nil (mapcar (lambda (r) (and (alist-get 'previous (alist-get r images)) (symbol-name r)))
                               neomoon-updates-roles)))))

(defun neomoon-updates-data (&optional fresh)
  "The Updates page as a plist, kept 10 seconds unless FRESH:
:rows, :action, :revs (STEP . SHORT-REV), :phones, :served, :status, :alarm."
  (if (and (not fresh) neomoon-updates--cache (< (- (float-time) (car neomoon-updates--cache)) 10))
      (cdr neomoon-updates--cache)
    (require 'claude-update)
    (let* ((state (claude-update--host-json "state.json"))
           (images (neomoon-updates--json (expand-file-name "images.json" claude-update-dir)))
           (revs `((published . ,(car (claude-update--git "rev-parse" "--verify" "--quiet" "origin/main")))
                   (pin . ,(alist-get 'pin state))
                   ,@(mapcar (lambda (r) (cons r (alist-get 'rev (alist-get 'current (alist-get r images)))))
                             neomoon-updates-roles)))
           (sets (mapcar (lambda (r) (cons (car r) (neomoon-updates--set (cdr r)))) revs))
           (commits (mapcar (lambda (l) (let ((i (string-search " " l))) (cons (substring l 0 i) (substring l (1+ i)))))
                            (claude-update--git "log" (format "--max-count=%d" neomoon-updates-max-rows)
                                                "--format=%H %s" "HEAD")))
           (rows (neomoon-updates-rows commits sets))
           (served (neomoon-updates-served-version))
           (phones (neomoon-updates-phones))
           (behind (and served (seq-some (lambda (p) (not (equal (plist-get p :loaded) served))) phones)))
           (summary (neomoon-updates-summary (neomoon-updates-sources)))
           (data (list :rows (vconcat (mapcar (lambda (r) (list :sha (substring (plist-get r :sha) 0 7)
                                                                :subject (plist-get r :subject)
                                                                :steps (vconcat (mapcar (lambda (s) (symbol-name (cdr s)))
                                                                               (plist-get r :steps)))))
                                              rows))
                       :action (let ((a (neomoon-updates-action (car rows) behind)))
                                 (plist-put (copy-sequence a) :kind (symbol-name (plist-get a :kind))))
                       :revs (mapcan (lambda (r) (list (intern (format ":%s" (car r)))
                                                       (if (stringp (cdr r)) (substring (cdr r) 0 7) :null)))
                                     revs)
                       :phones (vconcat phones)
                       :served (or served :null)
                       :status (or (ignore-errors (claude-update-status)) :null)
                       :alarm (or (neomoon-updates--ready-alarm) :null)
                       :verdict (plist-get summary :verdict)
                       :channels (plist-get summary :channels)
                       :rollbacks (neomoon-updates--rollbacks)
                       :logs (vector (list :title "stage.log" :rows (neomoon-updates--tail
                                                                      (expand-file-name "stage.log" claude-update-dir) 12))
                                     (list :title "emacs update.log"
                                           :rows (neomoon-updates--tail
                                                  (claude-update-emacs--path "update.log") 5))))))
      (setq neomoon-updates--cache (cons (float-time) data))
      data)))

;;;; Drawing (both sides)

(defvar neomoon-updates-act-function #'neomoon-updates-act
  "Called with the action plist when its button is pressed; the phone sets its own.")

(defun neomoon-updates--mark (state)
  (pcase state
    ((or "done" 'done) (propertize "●" 'face 'success))
    ((or "todo" 'todo) (propertize "○" 'face 'warning))
    (_ (propertize "?" 'face 'shadow))))

(defun neomoon-updates-act (action)
  "Run ACTION on the desktop: Recreate asks the host, a host command is copied."
  (pcase (plist-get action :kind)
    ((or 'recreate "recreate") (require 'claude-update) (claude-update-restart))
    ((or 'host "host") (kill-new (plist-get action :command))
     (message "Copied: %s (run it on the host)" (plist-get action :command)))
    ("live" (require 'claude-update)
     (when (claude-confirm "Turn live code on? Sessions restart as they do on a recreate. ")
       (claude-update--file-request (format "cockpit-live-%d" (floor (* 1000 (float-time))))
                                    "live" '((action . "on")))
       (message "Live on requested")))
    ("emacs" (require 'claude-update) (claude-update-emacs))
    ("emacs-restart" (require 'claude-update) (claude-update-emacs-restart))
    (_ (message "%s" (plist-get action :label)))))

(defun neomoon-updates--kind (action) (let ((k (plist-get action :kind))) (if (stringp k) (intern k) k)))

(defvar-local neomoon-updates--open nil "Titles of the folds the user opened; kept over a redraw.")

(defun neomoon-updates--fold (title sig body)
  "A fold node: BODY's lines, hidden unless opened; SIG says when it changed."
  (let* ((open (member title neomoon-updates--open))
         (toggle (lambda () (setq neomoon-updates--open (funcall (if open #'remove #'cons) title neomoon-updates--open))
                   (neomoon-view-update (neomoon-updates--fold title sig body)))))
    (list title (list open sig)
          (lambda ()
            (insert "  " (neomoon-fold-glyph open nil toggle) (propertize (concat " " title) 'face 'shadow) "\n")
            (let ((start (point)))
              (funcall body)
              (unless open (put-text-property start (point) 'invisible t)))))))

(defun neomoon-updates--state-face (state)
  (pcase state ("good" 'success) ("warn" 'warning) ("bad" 'error) (_ 'shadow)))

(defun neomoon-updates--chip (text state)
  "TEXT as a chip coloured for STATE, inverse video."
  (propertize (format " %-9s" text) 'face `(:inherit ,(neomoon-updates--state-face state) :inverse-video t)))

(defun neomoon-updates--channel-line (c)
  "One line for channel C: name, chip, age, the fraction meter, the detail."
  (let* ((state (plist-get c :state)) (dim (member state '("unknown" "off")))
         (progress (plist-get c :progress)))
    (insert (propertize (format "  %-12s" (plist-get c :key)) 'face 'shadow)
            (neomoon-updates--chip (plist-get c :word) state) " "
            (propertize (format "%-5s" (if-let* ((age (plist-get c :age))) (neomoon-stage-age age) "")) 'face 'shadow))
    (when progress
      (insert (widgetry-meter-string progress 12) " "))
    (insert (propertize (or (plist-get c :detail) "") 'face (if dim 'shadow 'default)))
    (when-let* ((why (plist-get c :why))) (insert (propertize (concat " · " why) 'face (neomoon-updates--state-face state))))
    (insert "\n")))

(defun neomoon-updates--glance (data phone)
  "The verdict with its one action, then one line per channel."
  (let* ((verdict (plist-get data :verdict)) (action (plist-get verdict :action))
         (state (pcase (plist-get verdict :kind) ("good" "good") ("ready" "warn") ("broken" "bad") (_ "unknown"))))
    (insert "\n  " (neomoon-updates--chip (plist-get verdict :text) state) " ")
    (when (plist-get action :kind)
      (insert (neomoon-button (plist-get action :label) 'primary
                            (lambda () (funcall neomoon-updates-act-function action)) phone)))
    (insert "\n")
    (when-let* ((cmd (plist-get action :command)) ((equal (plist-get action :kind) "host")))
      (insert "  on the host: " (propertize cmd 'face 'font-lock-constant-face) "\n"))
    (insert "\n")
    (mapc #'neomoon-updates--channel-line (plist-get data :channels))
    (insert "\n")))

(defun neomoon-updates--log-fold (log)
  (let ((rows (append (plist-get log :rows) nil)))
    (neomoon-log-box-insert
     (plist-get log :title)
     (mapcar (lambda (row) (if (string-match-p "\\<\\(?:error\\|failed\\|fatal\\)\\>" row)
                               (propertize row 'face 'error) row))
             rows)
     12)))

(defun neomoon-updates--rollback-buttons (roles phone)
  "A hold-to-confirm rollback button per role in ROLES; on the phone the command."
  (dolist (role roles)
    (let ((command (format "homun image rollback %s" role)))
      (insert "  ")
      (if (or phone (not (fboundp 'neomoon-button-insert)))
          (insert (propertize command 'face 'font-lock-constant-face))
        (neomoon-button-insert (format "Roll back %s" role) 'danger
                             (lambda () (kill-new command) (message "Copied: %s (run it on the host)" command))
                             :confirm 'hold
                             :help (concat "Hold to copy: " command)))
      (insert "\n"))))

(defvar neomoon-updates-model-function (lambda () (neomoon-updates-data t))
  "Where the view's data comes from; the phone binds the glance's.")

(defun neomoon-updates--text (data viewport)
  "The nodes of DATA; VIEWPORT's :phone pads buttons, :header draws a header."
  (let ((phone (plist-get viewport :phone)) (head (plist-get viewport :header))
        (verdict (plist-get data :verdict)) (roles (append (plist-get data :rollbacks) nil)))
    (append
     (and head (list (list 'header nil head)))
     (and verdict (list (list 'glance (list phone verdict (plist-get data :channels))
                              (lambda () (neomoon-updates--glance data phone)))))
     (mapcar (lambda (log) (neomoon-updates--fold (format "Log: %s" (plist-get log :title)) log
                                                  (lambda () (neomoon-updates--log-fold log))))
             (append (plist-get data :logs) nil))
     (list (neomoon-updates--fold "Changes" (list phone data) (lambda () (neomoon-updates--changes data phone))))
     (and roles (list (neomoon-updates--fold "Rollback" (list phone roles)
                                             (lambda () (neomoon-updates--rollback-buttons roles phone))))))))

(neomoon-view-define 'updates :model (lambda () (funcall neomoon-updates-model-function))
                     :layout (lambda (data _width) data) :text #'neomoon-updates--text)

(defun neomoon-updates--changes (data phone)
  "The commits between running and staged as a stepper, the old action, the revs
and each phone's Elisp."
  (let* ((action (plist-get data :action)) (kind (neomoon-updates--kind action))
         (rows (append (plist-get data :rows) nil))
         (revs (plist-get data :revs)))
    (insert "\n  ")
    (if (memq kind '(none wait))
        (insert (propertize (plist-get action :label) 'face (if (eq kind 'none) 'success 'shadow)))
      (insert (neomoon-button (plist-get action :label) 'primary
                            (lambda () (funcall neomoon-updates-act-function action)) phone)))
    (insert "\n")
    (when-let* ((cmd (plist-get action :command)) ((eq kind 'host)))
      (insert "  on the host: " (propertize cmd 'face 'font-lock-constant-face) "\n"))
    (when-let* ((status (plist-get data :status)) ((stringp status)))
      (insert "  " (propertize status 'face 'warning) "\n"))
    (when-let* ((alarm (plist-get data :alarm)) ((stringp alarm)))
      (insert "  " (propertize (truncate-string-to-width alarm 120 nil nil "…") 'face 'shadow) "\n"))
    (insert "\n" (propertize (concat "  " (mapconcat (lambda (s) (substring (cdr s) 0 (min 3 (length (cdr s)))))
                                                     neomoon-updates-steps " ")
                                     "  change")
                             'face '(shadow bold))
            "\n")
    (if (null rows)
        (insert (propertize "  No changes known (no launcher checkout here).\n" 'face 'shadow))
      (dolist (r rows)
        (insert "  " (mapconcat (lambda (s) (concat " " (neomoon-updates--mark s) "  ")) (plist-get r :steps) "")
                (propertize (plist-get r :sha) 'face 'shadow) " " (or (plist-get r :subject) "") "\n")))
    (insert "\n" (propertize "  revs  " 'face 'shadow)
            (mapconcat (lambda (s) (format "%s %s" (cdr s)
                                           (let ((v (plist-get revs (intern (format ":%s" (car s))))))
                                             (if (stringp v) v "?"))))
                       (cdr neomoon-updates-steps) " · ")
            "\n")
    (let ((served (plist-get data :served)))
      (dolist (p (append (plist-get data :phones) nil))
        (let ((ok (and (stringp served) (equal (plist-get p :loaded) served))))
          (insert "  " (propertize (format "%-6s" (plist-get p :name)) 'face 'shadow)
                  (neomoon-updates--mark (if ok "done" (if (stringp served) "todo" "unknown")))
                  (format " loaded %s, served %s (said %ds ago)\n"
                          (or (plist-get p :loaded) "?") (if (stringp served) served "?")
                          (or (plist-get p :age) 0))))))))

;;;; The buffer (desktop)

(defconst neomoon-updates-buffer "*homun updates*")

(defun neomoon-updates-redraw ()
  "Redraw the Updates page, reading the sources again."
  (interactive)
  (when-let* ((buffer (get-buffer neomoon-updates-buffer)))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (neomoon-view-render 'updates buffer '(:width 80))
        (when (fboundp 'claude-touch) (claude-touch))))))

(defun neomoon-updates-run ()
  "Run the page's one action."
  (interactive)
  (funcall neomoon-updates-act-function (plist-get (neomoon-updates-data) :action)))

(defvar neomoon-updates-mode-map
  (let ((map (make-sparse-keymap)))
    (when (fboundp 'neomoon-bind-common) (neomoon-bind-common map #'neomoon-updates-redraw))
    (define-key map (kbd "x") #'neomoon-updates-run)
    map))

(with-eval-after-load 'evil
  (when (fboundp 'evil-define-key*)
    (evil-define-key* '(normal motion) neomoon-updates-mode-map (kbd "x") #'neomoon-updates-run)))

(define-derived-mode neomoon-updates-mode special-mode "Updates"
  "Each launcher change from main to live: published, pin, manager, editor,
mechanic, and the phone's loaded Elisp.  x runs the one action, g redraws,
q quits.
\\{neomoon-updates-mode-map}"
  (setq truncate-lines t)
  (setq-local revert-buffer-function (lambda (&rest _) (neomoon-updates-redraw)))
  (when (fboundp 'claude-header) (claude-header "Updates" "x action · gr redraw · q quit")))

;;;###autoload
(defun neomoon-updates ()
  "Show the Updates page."
  (interactive)
  (with-current-buffer (get-buffer-create neomoon-updates-buffer)
    (unless (derived-mode-p 'neomoon-updates-mode) (neomoon-updates-mode)))
  (neomoon-updates-redraw)
  (pop-to-buffer neomoon-updates-buffer))

(provide 'neomoon-updates)
;;; neomoon-updates.el ends here
