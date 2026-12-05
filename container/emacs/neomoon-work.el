;;; neomoon-work.el --- The Work page of the stage: all work in flight, by group -*- lexical-binding: t -*-

;; One `neomoon-view' node per group of `neomoon-work-groups-file', a list of plists
;; (:id SYMBOL :name STRING :keys (WORD...) [:repos (BARE...)] [:milestones FILE]).
;; Each group shows its progress bars (milestones and tracker entries done of all),
;; its milestone grid and timeline when it has a milestones file, the agents running
;; now with their age, the queued items (the Mechanic's queue and the open tracker
;; entries) and the newest commits of its repositories.  Every part folds in place
;; (TAB, evil za; S-TAB / zR all), closed by default where it is long; see Folds.
;;
;; Grouping is the explicit mapping only: an item belongs to the first group with a
;; key among the item's words (a tracker section or tag, a repository name, a word of
;; an agent's description); anything else goes to Other.
;;
;; Sources are files on disk: the tracker org, the Mechanic's queue.jsonl, the
;; runner's jobs (running/*.json and inbox/*.md, in a Runner group of their own unless
;; a group has the key "runner"), the
;; refs of the bare clones, the milestone files and the main session's transcript
;; (through `claude-agent-tasks--list', which tails it).  Their directories are
;; watched (file-notify); a one-second tick while the page is shown checks their
;; modification times as a fallback and refreshes the agents.  A source that fails
;; shows its error in the groups it feeds.  Only groups whose content changed redraw.

;;; Code:

(require 'homun-obsolete)
(eval-and-compile (mapc #'require '(neomoon-paths neomoon-backend neomoon-sched)))

(require 'cl-lib)
(require 'subr-x)
(require 'filenotify)
(require 'neomoon-view)
(require 'neomoon-fold)
(require 'neomoon-work-activity)
(require 'neomoon-apps)
(require 'neomoon-stage)
(require 'claude-errwatch)
(require 'neomoon-button)
(require 'claude-transcript-blocks)
(require 'widgetry-activity)
(require 'widgetry-scene)
(require 'neomoon-work-turn)

(defvar neomoon-label-state)
(defvar claude-board--state-faces)
(defvar claude-board--finished)
(defvar claude-board--requests)
(defvar claude-board-role-dirs)
(declare-function claude-board--read-requests "claude-board")
(declare-function claude-board--live-p "claude-board")
(declare-function claude-board-activity-text "claude-board")
(declare-function claude-board--state "claude-board")
(declare-function claude-board--background-status "claude-board")
(declare-function claude-board--attention "claude-board")
(declare-function claude-board--mains "claude-board")
(declare-function claude-board--tasks "claude-board")
(declare-function claude-board--role-file "claude-board")

(defvar neomoon-work-groups-file (neomoon-root-file "design/homun-neomacs/work-groups.eld")
  "The groups, a list of plists (:id :name :keys [:repos] [:milestones]).")
(defvar neomoon-work-tracker-file (neomoon-root-file "context/tracker.org"))
(defvar neomoon-work-queue-file (neomoon-service-file "mechanic/queue.jsonl"))
(defvar neomoon-work-queue-keys '("homun") "Keys of every Mechanic queue item.")
(defvar neomoon-work-runner-dir (neomoon-service-file "runner/")
  "The runner's directory: running/<id>.json (taken jobs) and inbox/<id>.md
\(queued).")
(defvar neomoon-work-bare-dir (neomoon-root-file ".bare/"))
(defvar neomoon-work-errors-file (neomoon-service-file "errwatch/state.json")
  "The error watch's state (services/errwatch): the errors of the last day.")
(defvar neomoon-work-commits 3 "Commits shown per group.")
(declare-function neomoon-agenda-open "neomoon-agenda")
(defvar-keymap neomoon-work-agenda-map
  "<mouse-1>" #'neomoon-agenda-open
  "RET" #'neomoon-agenda-open)
(require 'widgetry-click)
(widgetry-click-bind neomoon-work-agenda-map)
(defconst neomoon-work-buffer "*stage work*")

;;;; Data

(defun neomoon-work-read-file (file reader)
  "READER called in a buffer holding FILE, or (:error MESSAGE)."
  (condition-case err
      (with-temp-buffer
        (insert-file-contents (expand-file-name file))
        (goto-char (point-min))
        (funcall reader))
    (error (list :error (format "%s: %s" (abbreviate-file-name file) (error-message-string err))))))

(defun neomoon-work-words (text)
  "The lower-case words of TEXT."
  (split-string (downcase (or text "")) "[^a-z0-9_-]+" t))

(defun neomoon-work-group-of (keys groups)
  "The :id of the first of GROUPS with one of KEYS, else `other'."
  (or (plist-get (cl-find-if (lambda (g) (cl-intersection keys (plist-get g :keys) :test #'equal))
                             groups)
                 :id)
      'other))

(defconst neomoon-work--heading
  "^\\*+ \\(TODO\\|NEXT\\|DOING\\|WAIT\\|DONE\\|DROP\\) \\(?:\\[#.\\] \\)?\\(.*?\\)\\(?:[ \t]+\\(:[^ \t\n]+:\\)\\)?[ \t]*$")

(defun neomoon-work-parse-tracker ()
  "The entries of the tracker org in this buffer: plists (:state :title :keys)."
  (let (section out)
    (while (re-search-forward (concat "^\\* \\(.+\\)$\\|" neomoon-work--heading) nil t)
      (if (match-beginning 1) (setq section (downcase (string-trim (match-string 1))))
        (push (list :state (intern (downcase (match-string 2))) :title (match-string 3)
                    :keys (cons section (split-string (or (match-string 4) "") ":" t)))
              out)))
    (nreverse out)))

(defun neomoon-work-parse-queue ()
  "The open items of the queue.jsonl in this buffer: plists (:state :title :keys).
A line that is not JSON is an item of state `bad', so nothing is dropped."
  (let (out)
    (dolist (line (split-string (buffer-string) "\n" t "[ \t]+"))
      (let ((row (ignore-errors (json-parse-string line :object-type 'plist))))
        (cond ((not row) (push (list :state 'bad :title (truncate-string-to-width line 60)
                                     :keys neomoon-work-queue-keys)
                               out))
              ((not (member (plist-get row :status) '("done" "dropped")))
               (push (list :state (intern (or (plist-get row :status) "queued"))
                           :title (plist-get row :title) :keys neomoon-work-queue-keys)
                     out)))))
    (nreverse out)))

(defun neomoon-work-parse-log ()
  "The commits of `git log --format=%ct%x09%s' in this buffer.
Plists (:ts :subject)."
  (let (out)
    (while (re-search-forward "^\\([0-9]+\\)\t\\(.*\\)$" nil t)
      (push (list :ts (string-to-number (match-string 1)) :subject (match-string 2)) out))
    (nreverse out)))

(defvar neomoon-work-errors-show-warnings nil "Non-nil: the Errors group lists warnings.")
(defvar neomoon-work-errors-show-resolved nil "Non-nil: the Errors group lists resolved errors, dimmed.")

(defconst neomoon-work-errors-grace 300
  "Seconds after a fix is recorded in which a repeat does not reopen it.
The fix may not be loaded yet.")

(defun neomoon-work-parse-errors (&optional now)
  "The errors of the error watch's state in this buffer, newest first.
Rows are plists (:text :resolved :warning).  Resolved: unseen for
`claude-errwatch-resolve-hours' (`claude-errwatch-expired-p'), or not seen
again after its fix; seen again after its fix is reopened (the text names
the fix).  Derived from timestamps only, at NOW."
  (let* ((now (or now (float-time)))
         (state (json-parse-buffer :object-type 'plist :array-type 'list))
         (fixes (plist-get state :resolved))
         (all (cl-loop for (_ e) on (plist-get state :seen) by #'cddr
                       collect (cons e (plist-get fixes (intern (concat ":" (or (plist-get e :id) ""))))))))
    (mapcar (pcase-lambda (`(,e . ,fix))
              (let* ((last (plist-get e :last))
                     (st (plist-get e :state))
                     (hist (car (last (plist-get e :history)))))
                (list :text (format "%s %s %s%s%s: %s%s%s" (or (plist-get e :id) "------")
                                    (neomoon-work--age (- now last))
                                    (if (eq (plist-get e :warning) t) "warning " "")
                                    (pcase st ("fixing" "fixed? ") ("workaround" "⚒ workaround: ") (_ ""))
                                    (plist-get e :source) (plist-get e :line)
                                    (if (> (plist-get e :count) 1) (format " (×%d)" (plist-get e :count)) "")
                                    (if (and fix (> last (+ (plist-get fix :at) neomoon-work-errors-grace)))
                                        (format " (reopened, resolved by %s)" (plist-get fix :commit)) ""))
                      :id (plist-get e :id)
                      :help (and hist (format "%s: %s" st (nth 2 hist)))
                      :resolved (if st (and (member st '("resolved" "archived")) t)
                                  (and (or (claude-errwatch-expired-p last now)
                                           (and fix (<= last (+ (plist-get fix :at) neomoon-work-errors-grace))))
                                       t))
                      :warning (eq (plist-get e :warning) t))))
            (seq-sort-by (lambda (c) (- (plist-get (car c) :last))) #'< all))))

(defvar neomoon-work-errors-expanded nil "Non-nil: the Errors group lists every error, not the newest few.")
(defconst neomoon-work-errors-shown 5 "Errors listed before the \"N more\" line.")

(defun neomoon-work-errors-more ()
  "Show every error of the Errors group, or only the newest few again."
  (interactive)
  (setq neomoon-work-errors-expanded (not neomoon-work-errors-expanded))
  (neomoon-work-refresh))

(defvar-keymap neomoon-work-errors-more-map
  "<mouse-1>" #'neomoon-work-errors-more
  "RET" #'neomoon-work-errors-more)
(widgetry-click-bind neomoon-work-errors-more-map)

(defun neomoon-work--error-line (r)
  "The text of the row R: its help-echo is its latest state and reason.
A workaround (patched live, not fixed) is in the warning face, a resolved one
dimmed."
  (let ((line (propertize (plist-get r :text) 'help-echo (plist-get r :help)
                          'face (cond ((plist-get r :resolved) 'shadow)
                                      ((string-match-p "⚒ workaround" (plist-get r :text)) 'warning)))))
    (or (and (plist-get r :id) (neomoon-apps-first 'work-error-item line (plist-get r :id))) line)))

(defun neomoon-work-errors-group (rows warnings resolved)
  "The Errors group of ROWS (see `neomoon-work-parse-errors'), or nil without rows.
Warnings are listed only when WARNINGS, resolved errors (dimmed) only when
RESOLVED; the name counts open, resolved and the warnings hidden.  Newest first,
the first `neomoon-work-errors-shown' and a \"N more ▸\" line unless
`neomoon-work-errors-expanded'."
  (when rows
    (let ((open 0) (res 0) (hid 0) lines)
      (dolist (r rows)
        (cond ((and (plist-get r :warning) (not warnings)) (cl-incf hid))
              (t (if (plist-get r :resolved) (cl-incf res) (cl-incf open))
                 (when (or (not (plist-get r :resolved)) resolved)
                   (push (neomoon-work--error-line r) lines)))))
      (setq lines (nreverse lines))
      (when (and (not neomoon-work-errors-expanded) (> (length lines) neomoon-work-errors-shown))
        (setq lines (append (seq-take lines neomoon-work-errors-shown)
                            (list (propertize (format "%d more ▸" (- (length lines) neomoon-work-errors-shown))
                                              'mouse-face 'highlight 'keymap neomoon-work-errors-more-map
                                              'help-echo "Show all errors")))))
      (list :id 'errors :open 0 :done 0 :errors lines
            :name (format "Errors (%d open · %d resolved · %d warning%s hidden)"
                          open res hid (if (= hid 1) "" "s"))))))

(defun neomoon-work-toggle-warnings ()
  "Show or hide the warnings in the Errors group."
  (interactive)
  (setq neomoon-work-errors-show-warnings (not neomoon-work-errors-show-warnings))
  (neomoon-work-refresh))

(defun neomoon-work-toggle-resolved ()
  "Show or hide the resolved errors in the Errors group."
  (interactive)
  (setq neomoon-work-errors-show-resolved (not neomoon-work-errors-show-resolved))
  (neomoon-work-refresh))

(defun neomoon-work-git-log (repo)
  "The newest commits of the bare clone REPO, each with :repo, or (:error MESSAGE)."
  (let ((dir (expand-file-name (concat repo ".git") neomoon-work-bare-dir)))
    (with-temp-buffer
      (if (eq 0 (ignore-errors
                  (call-process "git" nil t nil "--git-dir" dir "log"
                                (format "-%d" neomoon-work-commits) "--format=%ct%x09%s" "HEAD")))
          (progn (goto-char (point-min))
                 (mapcar (lambda (c) (plist-put c :repo repo)) (neomoon-work-parse-log)))
        (list :error (format "%s: git log failed" repo))))))

(defvar neomoon-work-finished nil "Non-nil also lists the subagents that finished today.")

(defvar neomoon-work--doing nil
  "Per transcript file: (SIZE . DOING); a file is read again only when it grew.")
(defvar claude-agent-info-bytes)
(declare-function claude-agent-info--scan "claude-agent-info")
(declare-function claude-agent-info--records "claude-agent-info")

(defconst neomoon-work-doing-bytes 65536 "Bytes read from the end of a transcript for its last tool.")

(defun neomoon-work-doing-text (tool)
  "TOOL, \"Name: target\" from `claude-agent-info--scan', made short: a path
target becomes its file name after a space (\"Edit neomoon-work.el\"), any
other target is cut to 40 columns."
  (when (stringp tool)
    (if (string-match "\\`\\([^:]+\\): \\(.*\\)\\'" tool)
        (let ((name (match-string 1 tool)) (target (match-string 2 tool)))
          (if (string-prefix-p "/" target)
              (concat name " " (file-name-nondirectory target))
            (concat name ": " (truncate-string-to-width target 40 nil nil "…"))))
      tool)))

(defun neomoon-work-doing (file)
  "What the agent of the transcript FILE does now or did last, \"Edit x.el\", or nil.
Reads only the tail, and only when the size changed since the last read."
  (when-let* ((size (and (stringp file) (file-attribute-size (file-attributes file)))))
    (let ((hit (assoc file neomoon-work--doing)))
      (if (eql (cadr hit) size) (cddr hit)
        (require 'claude-agent-info)
        (let* ((claude-agent-info-bytes neomoon-work-doing-bytes)
               (doing (ignore-errors
                        (neomoon-work-doing-text
                         (plist-get (claude-agent-info--scan (claude-agent-info--records file nil)) :tool)))))
          (setf (alist-get file neomoon-work--doing nil nil #'equal) (cons size doing))
          doing)))))

(defvar neomoon-work-stall-seconds 600
  "Seconds without new output after which a running agent is stalled.")

(defun neomoon-work--stalled-p (file now)
  "Non-nil when FILE is `neomoon-work-stall-seconds' or more older than NOW.
Only stats FILE; a missing file is not stalled (nothing to tell)."
  (when-let* ((file)
              (mtime (file-attribute-modification-time (file-attributes file))))
    (>= (- now (float-time mtime)) neomoon-work-stall-seconds)))

(defun neomoon-work-agents ()
  "Every running agent and job of the board as plists
\(:title :started :keys :task), or (:error MESSAGE).
:stalled is non-nil when the transcript has not changed for
`neomoon-work-stall-seconds' (a stat, never a read)."
  (condition-case err
      (progn
        (require 'claude-board)
        (let ((claude-board--finished neomoon-work-finished)
              (now (float-time))
              (claude-board--requests (claude-board--read-requests)))
          (mapcar (lambda (task)
                    (list :title (format "%s" (plist-get task :desc))
                          :started (let ((s (plist-get task :started))) (if (numberp s) s (and s (float-time s))))
                          :type (plist-get task :type) :task task
                          :activity (and (claude-board--live-p task)
                                         (claude-board-activity-text task))
                          :doing (and (claude-board--live-p task)
                                      (neomoon-work-doing (plist-get task :transcript)))
                          :stalled (and (claude-board--live-p task)
                                        (neomoon-work--stalled-p (plist-get task :transcript) now))
                          :state (claude-board--state task (claude-board--background-status task))
                          :attention (claude-board--attention task)
                          :keys (neomoon-work-words (format "%s" (plist-get task :desc)))))
                  (append (neomoon-sessions) (neomoon-board)))))
    (error (list :error (format "agents: %s" (error-message-string err))))))

;;;; The runner's jobs

(defun neomoon-work-runner-jobs ()
  "The runner's jobs as plists (:source :state :title :keys [:started :type]):
running/*.json first, then the queued inbox/*.md by their title line.  Nil
without a runner; an unreadable file is an item of state `bad'."
  (let ((dir (expand-file-name neomoon-work-runner-dir)) out)
    (dolist (f (ignore-errors (directory-files (expand-file-name "running" dir) t "\\.json\\'")))
      (let ((job (ignore-errors (json-parse-string
                                 (with-temp-buffer (insert-file-contents f) (buffer-string))
                                 :object-type 'plist))))
        (push (if job
                  (list :source 'runner :state 'running :title (format "%s" (plist-get job :title))
                        :started (plist-get job :started) :keys '("runner")
                        :type (format "%s/%s" (plist-get job :model) (plist-get job :effort)))
                (list :source 'runner :state 'bad :title (file-name-base f) :keys '("runner")))
              out)))
    (dolist (f (ignore-errors (directory-files (expand-file-name "inbox" dir) t "\\.md\\'")))
      (push (list :source 'runner :state 'queued :keys '("runner")
                  :title (or (neomoon-work-read-file
                              f (lambda () (and (re-search-forward "^title: *\\(.+\\)$" nil t)
                                                (match-string 1))))
                             (file-name-base f)))
            out))
    (nreverse out)))

;;;; Assembly

(defun neomoon-work--error (result) (and (keywordp (car-safe result)) (plist-get result :error)))

(defun neomoon-work--state-rank (item)
  (or (cl-position (plist-get item :state) '(bad running doing next queued wait todo)) 9))

(defun neomoon-work-assemble (groups sources)
  "The groups to show: GROUPS, then Other, with the items of SOURCES.
SOURCES is a plist :agents :queue :tracker :runner LIST, :commits (REPO . LIST)
alist and :milestones (FILE . LIST) alist; a LIST may be (:error MESSAGE).
Each group comes back as a plist :id :name :agents :queued :open :done
:commits :milestones :file :errors.  The runner's jobs get a Runner group
unless one of GROUPS has the key \"runner\"; its running jobs are agents."
  (let* ((groups (append groups
                         (unless (cl-some (lambda (g) (member "runner" (plist-get g :keys))) groups)
                           '((:id runner :name "Runner" :keys ("runner"))))
                         '((:id other :name "Other" :keys nil))))
         (out (mapcar (lambda (g) (list :id (plist-get g :id) :name (plist-get g :name)
                                        :file (plist-get g :milestones) :open 0 :done 0))
                      groups))
         (all-errors nil))
    (cl-flet ((group (id) (cl-find id out :key (lambda (g) (plist-get g :id))))
              (add (g key item) (plist-put g key (append (plist-get g key) (list item)))))
      (dolist (source '(:agents :queue :tracker :runner))
        (let ((items (plist-get sources source)))
          (if-let* ((e (neomoon-work--error items))) (push e all-errors)
            (dolist (item items)
              (let ((g (group (neomoon-work-group-of (plist-get item :keys) groups)))
                    (state (plist-get item :state)))
                (pcase source
                  (:agents (add g (if (memq state '(done failed stopped)) :ended :agents) item))
                  (:queue (add g :queued item))
                  (:runner (add g (if (memq state '(running bad)) :agents :queued) item))
                  (_ (cond ((eq state 'done) (cl-incf (plist-get g :done)))
                           ((eq state 'drop))
                           (t (cl-incf (plist-get g :open)) (add g :queued item))))))))))
      (dolist (g groups)
        (let ((mine (group (plist-get g :id))))
          (dolist (repo (plist-get g :repos))
            (let ((log (cdr (assoc repo (plist-get sources :commits)))))
              (if-let* ((e (neomoon-work--error log))) (add mine :errors e)
                (dolist (c log) (add mine :commits c)))))
          (when-let* ((file (plist-get g :milestones)))
            (let ((ms (cdr (assoc file (plist-get sources :milestones)))))
              (if-let* ((e (neomoon-work--error ms))) (add mine :errors e)
                (plist-put mine :milestones ms))))))
      (dolist (g out)
        (plist-put g :queued (seq-sort-by #'neomoon-work--state-rank #'< (plist-get g :queued)))
        (plist-put g :commits (seq-take (seq-sort-by (lambda (c) (- (plist-get c :ts))) #'<
                                                     (plist-get g :commits))
                                        neomoon-work-commits))
        (dolist (e all-errors) (add g :errors e)))
      out)))

;;;; Drawing

(defun neomoon-work--age (seconds)
  "SECONDS as the one time format of the Work page: <1m, 3m, 2h."
  (if (< seconds 60) "<1m" (neomoon-stage-age seconds)))

(defvar neomoon-work--seen(make-hash-table :test #'equal)
  "Section key to the state last drawn, to light what just changed (see
`neomoon-work-flash-if-changed').")

(defconst neomoon-work-flash-time 1.0 "Seconds a changed section stays lit.")

(defun neomoon-work-flash-if-changed (key state start end &optional seen)
  "Remember STATE of KEY in SEEN (default `neomoon-work--seen'); if it changed
since the last draw, light START..END briefly.  The first sight never flashes."
  (let* ((seen (or seen neomoon-work--seen))
         (old (gethash key seen)))
    (puthash key state seen)
    (when (and old (not (equal old state)) widgetry-flash-style)
      (let ((overlay (make-overlay start end)))
        (overlay-put overlay 'face 'highlight)
        (overlay-put overlay 'evaporate t)
        (push (cons overlay (+ (float-time) neomoon-work-flash-time)) widgetry-activity--pulses)
        (neomoon-clock-register 'widgetry-pulse #'widgetry-activity--pulse-frame 0.1)))))

(defconst neomoon-work--ms-looks
  '((done "✓" success) (doing "▸" bold) (todo "·" shadow))
  "Per milestone state: its chip mark and face.  Chips and counts both read it.")

(defun neomoon-work--ms-state (m)
  "The state of the milestone M as one of `neomoon-work--ms-looks', todo when
unknown."
  (let ((s (plist-get m :state)))
    (setq s (if (stringp s) (intern s) s))
    (if (assq s neomoon-work--ms-looks) s 'todo)))

(defun neomoon-work--ms-count (ms state)
  (cl-count state ms :key #'neomoon-work--ms-state))

(defun neomoon-work--bar-rows (g)
  "The progress rows (LABEL DONE TOTAL STATE) of the group G."
  (let ((ms (plist-get g :milestones)))
    (delq nil
          (list (and ms (list "Milestones" (neomoon-work--ms-count ms 'done) (length ms) 'doing))
                (let ((total (+ (plist-get g :open) (plist-get g :done))))
                  (and (> total 0) (list "Tracker" (plist-get g :done) total 'doing)))))))

(defun neomoon-work--bars-image (rows columns)
  (and rows (display-images-p) (image-type-available-p 'svg)
       (claude-transcript-blocks--progress-svg rows 10 columns)))

(defun neomoon-work--bars (g columns)
  "Insert the progress bars of the group G, COLUMNS wide: its :rows, as scene
bars (shader surfaces) in Neomacs, an SVG where images show, else text."
  (when-let* ((rows (or (plist-get g :rows) (neomoon-work--bar-rows g))))
    (if-let* (((eq (widgetry-scene-backend-for) 'gpu))
              (nodes (neomoon-sched-guard "work bars scene"
                       (widgetry-scene-parse (claude-transcript-blocks-progress-scene-form rows)))))
        (widgetry-scene-insert nodes "  ")
     (let ((text (claude-transcript-blocks--progress-text rows 10))
          (image (neomoon-work--bars-image rows columns)))
      (insert (if image
                  (concat (propertize (string-remove-suffix "\n" text) 'display image) "\n")
                text))))))

;;;; Folds
;; Every section folds in place: a group, its agents, its queue, its milestones,
;; its commits, and each agent.  A key is (KIND . ID); `neomoon-work--folds' holds
;; the keys toggled away from their default, so the state survives every redraw.

(defface neomoon-work-heading '((t :inherit bold :height 1.3))
  "A group's heading on the Work page."
  :group 'neomoon-layout)

(defface neomoon-work-fold-arrow '((t :inherit neomoon-fold-glyph))
  "The fold arrow of every stage page section; both arrows share it, so a toggle
keeps the row height."
  :group 'neomoon-layout)

(defvar neomoon-work-fold-map
  (widgetry-click-bind
   (define-keymap "<down-mouse-1>" #'ignore "<mouse-1>" #'mouse-set-point
                  "<triple-mouse-1>" #'mouse-set-point))
  "Keymap on every fold line as a `keymap' text property: it outranks the mode and
evil maps, so nothing shadows the click.")

(defun neomoon-work-arrow (open)
  "The fold arrow for a section that is OPEN or closed."
  (concat (neomoon-fold-glyph open 'neomoon-work-fold-arrow #'neomoon-work-glyph-toggle)
          (propertize " " 'face 'neomoon-work-fold-arrow 'mouse-face 'highlight
                      'keymap neomoon-work-fold-map)))

(defvar neomoon-work--folds nil "Alist of a section key to t (open) or `closed'.")

(defun neomoon-work--default-open (key g)
  "Whether the section KEY of the group G is open when never toggled."
  (pcase (car key)
    ('group (if (eq (plist-get g :id) 'errors)
                (<= (length (plist-get g :errors)) 3)
              (and (plist-get g :agents) t)))
    ('turn (plist-get (neomoon-work-turn-state) :running))
    (_ (neomoon-apps-first 'work-default-open key))))

(defun neomoon-work--open-p (key g)
  (pcase (alist-get key neomoon-work--folds nil nil #'equal)
    ('t t) ('closed nil) (_ (neomoon-work--default-open key g))))

(defun neomoon-work--group-folds (g)
  "The fold entries that concern the group G, for its node's signature."
  (let ((id (plist-get g :id)))
    ;; a copy: `setf' on `alist-get' changes the cells in place, and a shared cell
    ;; would change the signature stored at the last draw too, so no redraw
    (copy-tree (cl-remove-if-not (lambda (f) (equal (cadr (car f)) id)) neomoon-work--folds))))

(defun neomoon-work--key (kind g &optional sub)
  (if sub (list kind (plist-get g :id) sub) (list kind (plist-get g :id))))

(defun neomoon-work--fold-line (key open text &optional face)
  "Insert a foldable section line for KEY: a triangle, TEXT in FACE."
  (let ((start (point)))
    (insert (neomoon-work-arrow open) (if face (propertize text 'face face) text) "\n")
    (add-text-properties start (point) (list 'neomoon-work-fold key 'keymap neomoon-work-fold-map))
    ;; The glyph keeps its own keymap: the hold.
    (put-text-property start (1+ start) 'keymap neomoon-fold-glyph-map)))

(defun neomoon-work--fold (key open text face body)
  "A foldable section: its heading line first, then, when OPEN, what BODY inserts."
  (neomoon-work--fold-line key open text face)
  (when open (funcall body)))

(defun neomoon-work-toggle()
  "Fold or unfold the section at point (its line or any line inside it)."
  (interactive)
  (let ((key (or (get-text-property (point) 'neomoon-work-fold)
                 (get-text-property (point) 'neomoon-work-in))))
    (unless key (user-error "No section here"))
    (setf (alist-get key neomoon-work--folds nil nil #'equal)
          (if (neomoon-work--open-p key (neomoon-work--group-at key)) 'closed t))
    (neomoon-work--redraw key)))

(defvar-local neomoon-work-fold-command #'neomoon-work-toggle
  "The command `neomoon-work-click' folds with.
A page that reuses the fold lines sets its own.")

(defun neomoon-work-glyph-toggle ()
  "Fold or unfold the section of the glyph at point, as the page does."
  (funcall neomoon-work-fold-command))

(defun neomoon-work-click (event)
  "Move point to the click EVENT and fold or unfold the section on that line."
  (interactive "e")
  (mouse-set-point event)
  (cond ((get-text-property (point) 'neomoon-work-activity-toggle) (neomoon-work-activity-toggle))
        ((get-text-property (point) 'neomoon-work-fold) (funcall neomoon-work-fold-command))))

(defun neomoon-work--group-at (key)
  (cl-find (cadr key) (neomoon-work--groups-now) :key (lambda (g) (plist-get g :id))))

(defun neomoon-work--keys-in-buffer ()
  (let (keys (pos (point-min)))
    (while (setq pos (next-single-property-change pos 'neomoon-work-fold))
      (when-let* ((k (get-text-property pos 'neomoon-work-fold))) (cl-pushnew k keys :test #'equal)))
    keys))

(defun neomoon-work-expand-all ()
  "Open every section; when all are open already, fold them all."
  (interactive)
  (let* ((keys (neomoon-work--keys-in-buffer))
         (state (if (cl-every (lambda (k) (neomoon-work--open-p k (neomoon-work--group-at k))) keys)
                    'closed t)))
    ;; twice: an opened group shows sections of its own
    (dotimes (_ 2)
      (dolist (k (neomoon-work--keys-in-buffer))
        (setf (alist-get k neomoon-work--folds nil nil #'equal) state))
      (neomoon-work-draw))))

(defun neomoon-work-fold-all ()
  "Fold every section."
  (interactive)
  (dolist (k (neomoon-work--keys-in-buffer))
    (setf (alist-get k neomoon-work--folds nil nil #'equal) 'closed))
  (neomoon-work-draw))

(defun neomoon-work--redraw (key)
  "Redraw and keep point on the line of the section KEY."
  (neomoon-work-draw)
  (let ((pos (point-min)))
    (while (and pos (not (equal (get-text-property pos 'neomoon-work-fold) key)))
      (setq pos (next-single-property-change pos 'neomoon-work-fold)))
    (when pos (goto-char pos))))

;;;; Rows

(defun neomoon-work--line (face mark text &optional right row-face width)
  "Insert a row: MARK in FACE (a MARK with a face of its own keeps it), TEXT cut
at WIDTH (default 70) columns, RIGHT dimmed where it has no face, the whole row
in ROW-FACE."
  (let ((start (point)) (right (and right (concat "  " right))))
    (when right (add-face-text-property 0 (length right) 'shadow t right))
    (insert "  " (if (get-text-property 0 'face mark) mark (propertize mark 'face face))
            " " (if (eq width t) text (truncate-string-to-width text (or width 70) nil nil t))
            (or right "") "\n")
    (when row-face (add-face-text-property start (point) row-face t))))

(defun neomoon-work--agent (a now g)
  "Insert the block of the agent A, tagged with its board task: a pulsing dot while
it runs (amber when stalled), else the dot of its state, its title; a dim second
line with its attention, current or last tool, type and age.  Open, it shows
the full title and start."
  (let* ((start (point))
         (stalled (plist-get a :stalled))
         (state (plist-get a :state))
         (key (neomoon-work--key 'agent g (plist-get a :title)))
         (open (neomoon-work--open-p key g))
         (age (and (plist-get a :started) (neomoon-work--age (- now (plist-get a :started)))))
         (note (if stalled (propertize "stalled" 'face 'warning)
                 (and (plist-get a :attention) (symbol-name (plist-get a :attention)))))
         (sub (string-join (delq nil (list note (plist-get a :doing) (plist-get a :type) age)) " · ")))
    (neomoon-work--line nil (propertize "●" 'face (if (eq state 'running)
                                                (if stalled 'warning 'success)
                                              (alist-get state claude-board--state-faces)))
                      (plist-get a :title) nil (plist-get a :glow)
                      (if open t 70))
    (put-text-property start (point) 'neomoon-work-fold key)
    (let ((s (point)))
      (insert "    " (if (string-empty-p (or (plist-get a :activity) "")) ""
                          (concat (plist-get a :activity) "  "))
              sub
              (if (and open (plist-get a :started))
                  (format-time-string " · since %H:%M" (plist-get a :started)) "")
              (if open (format " · %s" (or state "")) "")
              "\n")
      (add-face-text-property s (point) 'shadow t)
      (put-text-property s (point) 'neomoon-work-in key))
    (add-text-properties start (point) (list 'claude-board-task (plist-get a :task)))
    ;; What lights is a change of state, attention or tool, not the age that ticks
    (neomoon-work-flash-if-changed key (list state stalled (plist-get a :attention) (plist-get a :doing))
                                   start (1- (point)))))

(defun neomoon-work--chips (ms columns file)
  "Insert the milestones MS as chips wrapped at COLUMNS, each tagged for RET."
  (let ((col 2))
    (insert "  ")
    (dolist (m ms)
      (let* ((state (neomoon-work--ms-state m))
             (label (concat (car (alist-get state neomoon-work--ms-looks)) " " (plist-get m :name)))
             (chip (neomoon-button label (if (eq state 'done) 'chip-selected 'chip))))
        (when (and (> col 2) (> (+ col (string-width label) 3) columns))
          (insert "\n  ") (setq col 2))
        (insert (propertize chip 'neomoon-progress m 'neomoon-work-file file 'rear-nonsticky t)
                " ")
        (cl-incf col (+ 3 (string-width label)))))
    (insert "\n  " (propertize (neomoon-work--ms-tally ms) 'face 'shadow) "\n")))

(defun neomoon-work--ms-tally (ms)
  "The milestones MS counted per state with the chips' marks: \"2 ✓ · 3 ▸ · 1 ·\"."
  (string-join (delq nil (mapcar (lambda (look)
                                   (let ((n (neomoon-work--ms-count ms (car look))))
                                     (and (> n 0) (format "%d %s" n (cadr look)))))
                                 neomoon-work--ms-looks))
               " · "))

(defun neomoon-work--counts (g)
  "The counts of the group G, (RUNNING QUEUED DONE TOTAL)."
  (list (length (plist-get g :agents))
        (length (plist-get g :queued))
        (plist-get g :done)
        (+ (plist-get g :open) (plist-get g :done))))

(defun neomoon-work--summary (g)
  (pcase-let ((`(,n ,q ,done ,total) (or (plist-get g :counts) (neomoon-work--counts g))))
    (string-join (delq nil (list (and (> n 0) (format "%d running" n))
                                 (and (> q 0) (format "%d queued" q))
                                 (and (> total 0) (format "%d/%d done" done total))
                                 (and (plist-get g :errors) (propertize "errors" 'face 'error))))
                 " · ")))


(defun neomoon-work--print (data)
  "Insert one group, DATA (GROUP WIDTH NOW EASE).  Closed, a group is its heading
with a summary; open, its bars, milestone chips, agents, queue and commits, each
a section of its own."
  (pcase-let ((`(,g ,width ,now) data))
    (let* ((agents (plist-get g :agents)) (queued (plist-get g :queued))
           (columns (/ width (max 1 (frame-char-width))))
           (gkey (neomoon-work--key 'group g)))
      (let ((start (point)) (summary (let ((s (neomoon-work--summary g))) (if (string-empty-p s) "idle" s))))
        (neomoon-work--fold-line gkey (neomoon-work--open-p gkey g)
                               (concat (propertize (plist-get g :name) 'face 'neomoon-work-heading)
                                       (propertize (concat "   " summary) 'face 'shadow)))
        (neomoon-work-flash-if-changed gkey summary start (1- (point))))
      (when (neomoon-work--open-p gkey g)
        (neomoon-work--bars g columns)
        (when-let* ((ms (plist-get g :milestones)))
          (neomoon-work--chips ms columns (plist-get g :file))
          (let ((key (neomoon-work--key 'timeline g)))
            (neomoon-work--fold key (neomoon-work--open-p key g) "milestone notes" 'shadow
              (lambda ()
                (let ((start (point)))
                  (neomoon-apps-run 'work-ms-notes ms width)
                  (put-text-property start (point) 'neomoon-work-file (plist-get g :file)))))))
        (when agents
          (insert "\n")
          (dolist (a agents) (neomoon-work--agent a now g)))
        (when queued
          (insert "\n" (if (neomoon-app-enabled-p 'agenda)
                           (propertize (format "  %d queued  → agenda\n" (length queued))
                                       'face 'shadow 'mouse-face 'highlight 'keymap neomoon-work-agenda-map)
                         (propertize (format "  %d queued\n" (length queued)) 'face 'shadow))))
        (when-let* ((commits (plist-get g :commits)))
          (let* ((key (neomoon-work--key 'commits g)) (open (neomoon-work--open-p key g)))
            (dolist (c commits)
              (let ((s (point)))
                (neomoon-work--line 'shadow "✓" (plist-get c :subject)
                                  (format "%s %s" (plist-get c :repo) (neomoon-work--age (- now (plist-get c :ts))))
                                  'shadow (if open t 48))
                (put-text-property s (point) 'neomoon-work-in key))))))
      (when (or (not (eq (plist-get g :id) 'errors)) (neomoon-work--open-p gkey g))
        (dolist (e (plist-get g :errors)) (neomoon-work--line 'error "!" e nil nil t)))
      (when (neomoon-work--open-p gkey g) (insert "\n")))))

;;;; The manager's live turn

(defun neomoon-work--turn-file ()
  "The manager session's transcript, as the board finds it."
  (ignore-errors
    (require 'claude-board)
    (when-let* ((dir (alist-get 'manager claude-board-role-dirs)))
      (claude-board--role-file 'manager dir))))

(defun neomoon-work--turn-print (data)
  "Insert the card of the manager's turn, DATA (STATE NOW)."
  (pcase-let* ((`(,s ,now) data) (key '(turn manager)) (open (neomoon-work--open-p key nil)))
    (neomoon-work--fold-line key open
                           (concat (propertize "Manager turn" 'face 'neomoon-work-heading)
                                   (propertize (concat "   " (neomoon-work-turn-summary s now)) 'face 'shadow)))
    (let ((start (point)))
      (neomoon-work-turn-print s open #'neomoon-work--line)
      (put-text-property start (point) 'neomoon-work-in key))
    (when open (insert "\n"))))

;;;; Sources and refresh

(defvar neomoon-work--sources nil "The plist of the last read, see `neomoon-work-assemble'.")
(defvar neomoon-work--stamps nil "Alist of file to its modification time at the last read.")
(defvar neomoon-work--watches nil)
(defvar neomoon-work--groups nil "The groups read last, or (:error MESSAGE).")

(defun neomoon-work--repos () (cl-loop for g in neomoon-work--groups append (plist-get g :repos)))

(defun neomoon-work--files ()
  "Alist of each file the page reads to the source it feeds."
  (append `((,neomoon-work-groups-file . groups) (,neomoon-work-tracker-file . tracker)
            (,neomoon-work-queue-file . queue) (,neomoon-work-errors-file . errors)
            (,(expand-file-name "running" neomoon-work-runner-dir) . runner)
            (,(expand-file-name "inbox" neomoon-work-runner-dir) . runner))
          (mapcar (lambda (r) (cons (expand-file-name (concat r ".git/refs/heads") neomoon-work-bare-dir) 'commits))
                  (neomoon-work--repos))
          (cl-loop for g in neomoon-work--groups when (plist-get g :milestones)
                   collect (cons (plist-get g :milestones) 'milestones))))

(defun neomoon-work--put (key value)
  (setq neomoon-work--sources (plist-put neomoon-work--sources key value)))

(defun neomoon-work--read (source)
  (pcase source
    ('groups (setq neomoon-work--groups (neomoon-work-read-file neomoon-work-groups-file
                                                            (lambda () (read (current-buffer)))))
             (neomoon-work--watch)
             (dolist (s '(commits milestones)) (neomoon-work--read s)))
    ('tracker (neomoon-work--put :tracker
                         (neomoon-work-read-file neomoon-work-tracker-file #'neomoon-work-parse-tracker)))
    ('runner (neomoon-work--put :runner (neomoon-work-runner-jobs)))
    ('errors (neomoon-work--put :errors
                        (neomoon-work-read-file neomoon-work-errors-file #'neomoon-work-parse-errors)))
    ('queue (neomoon-work--put :queue
                       (neomoon-work-read-file neomoon-work-queue-file #'neomoon-work-parse-queue)))
    ('commits (neomoon-work--put :commits
                         (mapcar (lambda (r) (cons r (neomoon-work-git-log r))) (neomoon-work--repos))))
    ('milestones (neomoon-work--put :milestones
                            (cl-loop for g in neomoon-work--groups for f = (plist-get g :milestones)
                                     when f collect (cons f (let ((ms (neomoon-apps-first 'work-ms-read f)))
                                                              (if (stringp ms) (list :error ms) ms))))))))

(defun neomoon-work--stamp (file) (file-attribute-modification-time (file-attributes (expand-file-name file))))

(defun neomoon-work--watch ()
  "Watch the directory of every file the page reads."
  (mapc #'file-notify-rm-watch neomoon-work--watches)
  (setq neomoon-work--watches
        (delq nil (mapcar (lambda (dir)
                            (ignore-errors (file-notify-add-watch dir '(change) #'neomoon-work--event)))
                          (delete-dups (mapcar (lambda (f) (let ((f (expand-file-name (car f))))
                                                             (if (file-directory-p f) f (file-name-directory f))))
                                               (neomoon-work--files)))))))

(defvar neomoon-work--changed t "Non-nil when a watched directory changed since the last tick.")
(defvar neomoon-work-agents-seconds 5
  "Seconds between reads of the agents while no watched file changed.")
(defvar neomoon-work--agents-at 0 "When the agents were read last.")
(defvar neomoon-work--drawn-at 0 "When the tick drew the page last.")

(defun neomoon-work--event (_)
  "Note a change; the next tick reads it, so a burst of events costs one read."
  (setq neomoon-work--changed t))

(defun neomoon-work-tick ()
  "Read again each source whose file changed, then draw what changed."
  (when-let* ((buf (get-buffer neomoon-work-buffer)))
    (if (not (buffer-live-p buf)) (neomoon-work--stop)
      (let (dirty)
        (when (or neomoon-work--changed (null neomoon-work--watches))
          (setq neomoon-work--changed nil)
          (dolist (f (neomoon-work--files))
          (let ((stamp (neomoon-work--stamp (car f))) (old (assoc (car f) neomoon-work--stamps)))
            (unless (and old (equal (cdr old) stamp))
              (setf (alist-get (car f) neomoon-work--stamps nil nil #'equal) stamp)
              (cl-pushnew (cdr f) dirty)))))
        ;; the groups name the repositories and milestone files: they read those too
        (when (memq 'groups dirty)
          (neomoon-work--read 'groups)
          (setq dirty (cl-set-difference dirty '(groups commits milestones))))
        (mapc #'neomoon-work--read dirty)
        (let* ((turn (when-let* ((file (neomoon-work--turn-file))) (neomoon-work-turn-update file)))
               (now (float-time))
               (agents (or dirty (> now (+ neomoon-work--agents-at neomoon-work-agents-seconds)))))
          ;; a hidden page reads its files (cheap after the flag) but no agents and draws nothing
          (when (get-buffer-window buf t)
            (when agents
              (setq neomoon-work--agents-at now)
              (neomoon-work--put :agents (neomoon-work-agents)))
            ;; draw on news, a running turn's clock, or a new minute (the ages)
            (when (or agents turn (plist-get (neomoon-work-turn-state) :running)
                      (/= (floor now 60) (floor neomoon-work--drawn-at 60)))
              (setq neomoon-work--drawn-at now)
              (neomoon-work-draw buf))))))))

(defun neomoon-work--groups-now ()
  (if (neomoon-work--error neomoon-work--groups) nil
    (neomoon-work-assemble neomoon-work--groups neomoon-work--sources)))

(defvar-local neomoon-work--drawn nil
  "((WIDTH . MINUTE) (ID . GROUP)...) of the last full draw, for
`neomoon-work-draw-nodes'.")

(defun neomoon-work--turn-node (now)
  (when-let* ((s (neomoon-work-turn-state))
              (s (append (list :tools (or (plist-get s :tools) 0)) s)))
    (list 'turn (list (neomoon-work-turn-signature s now)
                      (alist-get '(turn manager) neomoon-work--folds nil nil #'equal))
          (list 'turn s now))))

(defun neomoon-work--group-node (g width minute now)
  (list (plist-get g :id) (list g width minute (display-images-p) (neomoon-work--group-folds g))
        (list g width now)))

(defun neomoon-work-draw-nodes (ids &optional buf)
  "Redraw only the nodes IDS (group ids, or `turn') of BUF from the last full draw.
An animation frame moves a few nodes: it neither assembles nor diffs the rest."
  (with-current-buffer (or buf (get-buffer neomoon-work-buffer))
    (let ((now (float-time)))
      (dolist (id ids)
        (when-let* ((n (if (eq id 'turn) (neomoon-work--turn-node now)
                         (when-let* ((g (alist-get id (cdr neomoon-work--drawn))))
                           (neomoon-work--group-node g (caar neomoon-work--drawn) (cdar neomoon-work--drawn) now)))))
          (neomoon-view-update n))))))

(defun neomoon-work-draw (&optional buf)
  "Draw the page BUF from the sources read last."
  (with-current-buffer (or buf (get-buffer neomoon-work-buffer))
    (let* ((w (get-buffer-window (current-buffer) t))
           (width (max 200 (- (if w (window-body-width w t) 900) 16)))
           (now (float-time))
           (groups (if-let* ((e (neomoon-work--error neomoon-work--groups)))
                       (list (list :id 'groups :name "Groups" :open 0 :done 0 :errors (list e)))
                     ;; groups with work running first, else in their configured order
                     (append
                      ;; the error watch's open errors, one group above the work
                      (when-let* ((errs (plist-get neomoon-work--sources :errors))
                                  ((consp (car-safe errs)))
                                  (g (neomoon-work-errors-group errs neomoon-work-errors-show-warnings
                                                              neomoon-work-errors-show-resolved)))
                        (list g))
                      (seq-sort-by (lambda (g) (if (plist-get g :agents) 0 1)) #'<
                                   (neomoon-work-assemble neomoon-work--groups neomoon-work--sources)))))
           (minute (floor now 60)))
      (setq neomoon-work--drawn (cons (cons width minute)
                                    (mapcar (lambda (g) (cons (plist-get g :id) g)) groups)))
      (neomoon-view-draw
       (append (when-let* (((fboundp 'claude-preview-node)) (n (claude-preview-node))) (list n))
               (neomoon-apps-collect 'work-nodes)
               (when-let* ((n (neomoon-work--turn-node now))) (list n))
               (list (neomoon-work-activity-node)) ; the one call site of the Activity box
               (mapcar (lambda (g) (neomoon-work--group-node g width minute now)) groups))
       (lambda (data) (cond ((eq (car data) 'turn) (neomoon-work--turn-print (cdr data)))
                            ((eq (car data) 'activity) (neomoon-work-activity-print (cdr data)))
                            ((eq (car data) 'preview) (claude-preview-print (cadr data)))
                            ((neomoon-apps-first 'work-print data))
                            (t (neomoon-work--print data)))))
      (widgetry-activity-blink))))

(defun neomoon-work-refresh ()
  "Read every source again and redraw."
  (interactive)
  (setq neomoon-work--stamps nil neomoon-work--changed t)
  (neomoon-work-tick))

(defun neomoon-work--stop ()
  (neomoon-apps-run 'work-stop)
  (neomoon-work-activity-stop)
  (mapc #'file-notify-rm-watch neomoon-work--watches)
  (setq neomoon-work--watches nil))

(defun neomoon-work-open ()
  "Open the agent at point, else the notes of the milestone at point."
  (interactive)
  (cond ((get-text-property (point) 'neomoon-work-activity-toggle) (neomoon-work-activity-toggle))
        ((get-text-property (point) 'claude-board-task) (claude-board-open))
        ((get-text-property (point) 'neomoon-activity)
         (neomoon-activity--visit (get-text-property (point) 'neomoon-activity)))
        (t (neomoon-work-open-milestone))))

(defun neomoon-work-toggle-finished ()
  "Show or hide the subagents that finished today."
  (interactive)
  (setq neomoon-work-finished (not neomoon-work-finished))
  (neomoon-work-refresh))

(defun neomoon-work-open-milestone ()
  "Open the notes of the milestone at point."
  (neomoon-apps-run 'work-ms-open (get-text-property (point) 'neomoon-work-file)))

(defvar neomoon-stage-tab)
(autoload 'claude-board-stop "claude-board" nil t)
(autoload 'claude-board-open "claude-board" nil t)
(autoload 'claude-board-open-todo "claude-board" nil t)
(autoload 'claude-board-detail "claude-board" nil t)

(autoload 'neomoon-menu-work "neomoon-menu" nil t)
(autoload 'claude-preview-node "claude-preview")
(autoload 'claude-preview-print "claude-preview")

(defvar-keymap neomoon-work-mode-map
  :parent special-mode-map
  "RET" #'neomoon-work-open
  "TAB" #'neomoon-work-toggle
  "<backtab>" #'neomoon-work-expand-all
  "g" #'neomoon-work-refresh
  "a" #'neomoon-activity
  "f" #'neomoon-work-toggle-finished
  "w" #'neomoon-work-toggle-warnings
  "r" #'neomoon-work-toggle-resolved
  "x" #'claude-board-stop
  "t" #'claude-board-open-todo
  "i" #'claude-board-detail
  "?" #'neomoon-menu-work)
;; keys the apps add: (KEY . COMMAND)
(pcase-dolist (`(,key . ,command) (neomoon-apps-data 'work-keys))
  (keymap-set neomoon-work-mode-map key command))
(widgetry-click-bind neomoon-work-mode-map)

(declare-function evil-define-key* "evil-core")
(with-eval-after-load 'evil
  (pcase-dolist (`(,key . ,command) (neomoon-apps-data 'work-keys))
    (evil-define-key* '(normal motion) neomoon-work-mode-map (kbd key) command))
  (evil-define-key* '(normal motion) neomoon-work-mode-map
    (kbd "RET") #'neomoon-work-open (kbd "TAB") #'neomoon-work-toggle
    (kbd "za") #'neomoon-work-toggle (kbd "zR") #'neomoon-work-expand-all (kbd "zM") #'neomoon-work-fold-all(kbd "<backtab>") #'neomoon-work-expand-all
    (kbd "x") #'claude-board-stop (kbd "t") #'claude-board-open-todo
    (kbd "i") #'claude-board-detail (kbd "a") #'neomoon-activity (kbd "f") #'neomoon-work-toggle-finished
    (kbd "w") #'neomoon-work-toggle-warnings (kbd "r") #'neomoon-work-toggle-resolved
    (kbd "?") #'neomoon-menu-work))

(define-derived-mode neomoon-work-mode special-mode "Work"
  "All work in flight, one group per project.
\\{neomoon-work-mode-map}"
  (setq-local truncate-lines t)
  (setq neomoon-stage-tab "work")
  (setq header-line-format nil)
  (setq-local neomoon-label-state
              '(:eval (if neomoon-work-finished " · finished today shown" "")))
  (setq-local revert-buffer-function (lambda (&rest _) (neomoon-work-refresh)))
  (add-hook 'kill-buffer-hook #'neomoon-work--stop nil t))

;;;###autoload
(defun neomoon-work-page ()
  "The Work page buffer, watched and drawn."
  (with-current-buffer (get-buffer-create neomoon-work-buffer)
    (unless (derived-mode-p 'neomoon-work-mode) (neomoon-work-mode))
    (neomoon-view-tick-while-shown #'neomoon-work-tick)
    (neomoon-apps-run 'work-start)
    (neomoon-work-tick)
    (neomoon-work--put :agents (neomoon-work-agents))
    (neomoon-work-draw)
    (current-buffer)))

(provide 'neomoon-work)
;;; neomoon-work.el ends here
