;;; claude.el --- What the claude-emacs CLI calls over emacsclient -*- coding: utf-8; lexical-binding: t -*-

;; Each command is one `emacsclient -e' form from bin/claude-emacs. They show
;; things in a GUI frame, creating one when the daemon has none, and never
;; block: `claude-ask' returns at once and writes the answer to a file under
;; answers/ when the user submits it, which the CLI waits for.

(require 'homun-obsolete)
(require 'claude-transcript-faces)
(require 'neomoon-paths)
(require 'neomoon-sched)
(require 'claude-identity)
(declare-function dbus-call-method-asynchronously "dbus")
(declare-function magit-status-setup-buffer "magit-status")
(declare-function org-table-map-tables "org-table")
(declare-function org-table-align "org-table")
(defvar org-agenda-files)

(defvar claude-service-dir (neomoon-service-file "emacs/")
  "The emacs service's directory: socket/, state/ and answers/ live here.")

(defvar claude-answers-dir (expand-file-name "answers/" claude-service-dir)
  "Where `claude-ask' writes answers: <id> on submit, <id>.declined on decline.")

(defvar claude-main-session-file (expand-file-name "~/.claude/manager-session")
  "The pin file naming the main (Manager) session's id.")

(defun claude-main-session-id ()
  "The id of the pinned main session, or nil without a valid pin."
  (when-let* ((id (ignore-errors
                    (with-temp-buffer
                      (insert-file-contents claude-main-session-file)
                      (string-trim (buffer-string)))))
              ((string-match-p "\\`[[:alnum:]-]+\\'" id)))
    id))

(defun claude-display-reachable-p ()
  "Non-nil when the Wayland socket in WAYLAND_DISPLAY accepts a connection.
A pgtk Emacs exits outright when GTK cannot open a display, so every new
frame is checked first: no display costs a frame, never the daemon."
  (let ((socket (getenv "WAYLAND_DISPLAY")))
    (and socket (file-name-absolute-p socket) (file-exists-p socket)
         (ignore-errors
           (delete-process
            (make-network-process :name "claude-display-probe" :family 'local
                                  :service socket :noquery t))
           t))))

(defun claude--gui-frame ()
  "A frame on the display, made when the daemon only has its terminal frame."
  (or (seq-find (lambda (f) (frame-parameter f 'window-system)) (frame-list))
      (unless (claude-display-reachable-p)
        (user-error "No Wayland display at %s" (getenv "WAYLAND_DISPLAY")))
      (let ((frame (make-frame
                    `((window-system . ,(if (featurep 'pgtk) 'pgtk 'x))))))
        ;; A configuration sets its font and theme from this hook, which
        ;; only `emacsclient -c' frames run
        (with-selected-frame frame
          (run-hooks 'server-after-make-frame-hook))
        frame)))

(defmacro claude--with-frame (&rest body)
  "Run BODY with a GUI frame selected, then give that frame focus.
In batch there is no display: BODY runs in the current frame."
  (declare (indent 0))
  `(if noninteractive
       (progn ,@body)
     (let ((frame (claude--gui-frame)))
       (with-selected-frame frame ,@body)
       (select-frame-set-input-focus frame))))

;;; Buffer look shared by the Neomoon buffers

(defvar-local claude-updated nil
  "When this buffer last redrew, as a time value; see `claude-header'.")

(defun claude-confirm (prompt)
  "Ask PROMPT with `y-or-n-p' before an outward or destructive action; batch runs
say yes."
  (or noninteractive (y-or-n-p prompt)))

;; Every key hint the views show goes through `neomoon-key-hint': one switch, off by default.
(defcustom neomoon-key-hints nil
  "Non-nil shows key hints in header lines, mode lines and buffer text.
The ? menu, `describe-mode' and tooltips name keys regardless."
  :type 'boolean :group 'homun
  :set (lambda (symbol value)
         (set-default symbol value)
         (force-mode-line-update t)))

(defun neomoon-key-hint (text)
  "TEXT when `neomoon-key-hints' is on, else \"\".  Every hint is shown through this."
  (if neomoon-key-hints text ""))

(defvar-local claude--hint-current nil
  "This buffer's hint element of `mode-line-misc-info'.")

(defun claude--hint-fit (text)
  "TEXT, key hints split on \" · \" or \" | \", with leading items dropped until it
fits."
  (let* ((items (split-string text " [·|] " t))
         (room (max 10 (- (window-width) 45))))
    (while (and (cdr items) (> (length (string-join items " · ")) room))
      (setq items (cdr items)))
    (string-join items " · ")))

(defun claude--hint-segment (hint)
  "A `mode-line-misc-info' element showing HINT dim, trimmed from the left when
narrow."
  `(:eval (when-let* ((text (neomoon-key-hint (if (functionp ',hint) (funcall ',hint) ,hint)))
                      ((not (string-empty-p text))))
            (propertize (concat " " (claude--hint-fit text) " ") 'face 'shadow))))

(defvar-local claude-stale-after nil
  "Seconds without a redraw after which the header line says the view is stale;
nil: never.")

(defvar claude--updated-cache nil "(UPDATED . STRING) of `claude--updated-string'.")

(defun claude--updated-string ()
  "The \" · updated HH:MM\" label for `claude-updated', formatted once per value:
the mode line asks for it at every redisplay."
  (when claude-updated
    (unless (eq (car claude--updated-cache) claude-updated)
      (setq claude--updated-cache
            (cons claude-updated (propertize (format-time-string " · updated %R" claude-updated)
                                             'face 'shadow))))
    (cdr claude--updated-cache)))

(defun claude-stale-badge (&optional updated after)
  "The badge \"[stale 3m]\" in the `warning' face when UPDATED (default
`claude-updated') is more than AFTER (default `claude-stale-after') seconds old,
else nil. Every view that polls shows the same badge in its header line."
  (let ((updated (or updated claude-updated)) (after (or after claude-stale-after)))
    (when (and updated after)
      (let ((age (float-time (time-since updated))))
        (when (> age after)
          (propertize (format " [stale %s]" (if (< age 3600)
                                                (format "%dm" (max 1 (round (/ age 60))))
                                              (format "%dh" (round (/ age 3600)))))
                      'face 'warning))))))

(defvar-local claude--header-args nil
  "The (TITLE HINT) this buffer's `claude-header' was built from, for
`neomoon-key-hints-refresh'.")

(defvar neomoon-label-state)

(defun claude-header (title hint)
  "Label this buffer: its state, the redraw time and the stale badge, goes to
`neomoon-label-state' (the mode line, after the buffer name, which is its
identity; TITLE is kept for `neomoon-key-hints-refresh').  Return nil, the
header line: a view has none unless it has a real use for one
(docs/emacs-ui.md).  The key HINT (a string, or a function returning one or
nil) goes to the bottom: it is added to this buffer's `mode-line-misc-info',
which the mode line (doom-modeline too) shows at its right.  Call
`claude-touch' at each redraw to move the time."
  (setq claude--header-args (list title hint))
  ;; set only on change: any set, even to an equal value, redisplays on Neomacs
  (let ((segment (claude--hint-segment hint)))
    (unless (and claude--hint-current (equal segment claude--hint-current)
                 (member segment mode-line-misc-info))
      (setq-local mode-line-misc-info
                  (append (remove claude--hint-current mode-line-misc-info) (list segment))
                  claude--hint-current segment)))
  (let ((state '((:eval (claude--updated-string))
                 (:eval (claude-stale-badge)))))
    (unless (and (boundp 'neomoon-label-state) (equal state neomoon-label-state))
      (setq-local neomoon-label-state state)))
  nil)

(declare-function claude-board--header "claude-board")
(declare-function claude-transcript--set-header "claude-transcript")
(defun neomoon-key-hints-refresh ()
  "Rebuild the header line and mode-line hint of every open view, from the code as
loaded."
  (dolist (buffer (buffer-list))
    (with-current-buffer buffer
      (cond ((and (fboundp 'claude-board--header) (derived-mode-p 'claude-board-mode))
             (setq header-line-format (claude-board--header)))
            ((and (fboundp 'claude-transcript--set-header) (claude-transcript-buffer-p))
             (claude-transcript--set-header (or (car claude--header-args) "Transcript")))
            (claude--header-args
             (setq header-line-format (apply #'claude-header claude--header-args))))))
  (force-mode-line-update t))

(defun claude-touch ()
  "Record now as the redraw time of this buffer."
  (setq claude-updated (current-time)))

(defun claude--notify (summary body)
  "Desktop notification through the container's notify proxy, if there is one."
  (when (executable-find "notify-send")
    (ignore-errors (call-process "notify-send" nil 0 nil summary body))))

(defun claude-open (file &optional line)
  "Visit FILE, at LINE when given, in a frame."
  (claude--with-frame
    (find-file file)
    (when line
      (goto-char (point-min))
      (forward-line (1- line))))
  file)

(defun claude-open-dir (dir)
  "Show DIR in the selected window: magit in a git work tree, else dired.
Used by `claude-frame-start' for a `dir' focus."
  (let ((default-directory (file-name-as-directory dir)))
    (if (and (fboundp 'magit-toplevel) (magit-toplevel))
        (magit-status-setup-buffer default-directory)
      (dired default-directory)))
  dir)

(defun claude-diff (a b)
  "Compare files A and B with ediff."
  (claude--with-frame (ediff-files a b))
  t)

(defun claude--report-buffer (file &optional title)
  "A read-only buffer of FILE named after TITLE (`q' closes it)."
  (let ((buffer (get-buffer-create
                 (format "*claude report: %s*" (or title (file-name-nondirectory file))))))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert-file-contents file))
      (let ((buffer-file-name file))
        (set-auto-mode))
      (view-mode 1))
    buffer))

(defun claude-report (file &optional title)
  "Show FILE read-only in a frame, in a buffer named after TITLE."
  (let ((buffer (claude--report-buffer file title)))
    (claude--with-frame (switch-to-buffer buffer))
    (buffer-name buffer)))

(defun claude-say (text)
  "Show TEXT in the echo area."
  (message "%s" text)
  text)

;;; ask

(defvar-local claude-ask-id nil)
(defvar-local claude-ask-answer-start nil)
(defvar-local claude-ask-timed-out nil)

(defun claude--ask-buffer-name (id)
  (format "*claude ask %s*" id))

(defvar claude-ask-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "C-c C-c") #'claude-ask-submit)
    (define-key map (kbd "C-c C-k") #'claude-ask-decline)
    map))

(declare-function evil-define-key* "evil-core")
(with-eval-after-load 'evil
  (evil-define-key* 'normal claude-ask-mode-map
    (kbd "ZZ") #'claude-ask-submit
    (kbd "ZQ") #'claude-ask-decline))

(define-derived-mode claude-ask-mode text-mode "Claude-Ask"
  "Answer Claude's question below the line; C-c C-c sends it, C-c C-k declines.")

(defun claude-ask (text id)
  "Put question TEXT in its own *claude ask ID* buffer; the answer lands in
answers/ID.
Returns ID."
  (make-directory claude-answers-dir t)
  (let ((buffer (get-buffer-create (claude--ask-buffer-name id))))
    (with-current-buffer buffer
      (claude-ask-mode)
      (setq claude-ask-id id)
      ;; The question is read-only; the answer goes after it (rear-nonsticky)
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (propertize (concat text "\n\n") 'read-only t 'front-sticky t)
                (propertize (concat (make-string 72 ?-) "\n"
                                    (neomoon-key-hint "Answer below. C-c C-c (ZZ) sends it, C-c C-k (ZQ) declines.\n"))
                            'read-only t 'front-sticky t 'rear-nonsticky t
                            'face 'font-lock-comment-face)))
      (setq claude-ask-answer-start (point-marker)))
    (claude--with-frame
      (switch-to-buffer buffer)
      (goto-char (point-max))
      (when (fboundp 'evil-insert-state) (evil-insert-state)))
    (claude--notify "Claude asks" text)
    id))

(defun claude-ask-timeout (id)
  "Mark ask ID's buffer: the CLI stopped waiting, so an answer goes nowhere."
  (when-let* ((buffer (get-buffer (claude--ask-buffer-name id))))
    (with-current-buffer buffer
      ;; `mode-line-process', not `neomoon-label-state': an ask can be in a frame without
      ;; the layout, whose mode line shows only the first
      (setq claude-ask-timed-out t)
      (setq-local mode-line-process
                  (propertize (concat " · Timed out: Claude stopped waiting, an answer here is not delivered"
                                      (neomoon-key-hint " (q or C-c C-k closes)"))
                              'face 'error))))
  id)

(defun claude-ask--finish (answer suffix &optional keep)
  "Write ANSWER to answers/<id><SUFFIX> atomically and drop the buffer unless KEEP.
Nothing is written once the ask timed out: nobody would read it."
  (unless claude-ask-id (user-error "Not a claude ask buffer"))
  (if claude-ask-timed-out
      (message "Claude stopped waiting for this answer; not delivered")
    (let* ((file (expand-file-name (concat claude-ask-id suffix) claude-answers-dir))
           (tmp (concat file ".tmp")))
      (write-region answer nil tmp nil 'silent)
      (rename-file tmp file t)))
  (unless keep (kill-buffer)))

(defun claude-ask-submit ()
  "Send what is below the line to Claude."
  (interactive)
  (claude-ask--finish
   (string-trim (buffer-substring-no-properties claude-ask-answer-start (point-max)))
   ""))

(defun claude-ask-decline ()
  "Tell Claude there is no answer."
  (interactive)
  (unless (claude-confirm "Decline this question? ") (user-error "Not declined"))
  (claude-ask--finish "" ".declined"))

(autoload 'claude-compose "claude-compose" "Compose a message to the manager's main session." t)
;; its advice and keys on the transcript and board maps come with the file
(declare-function org-claude-modern "org-claude")
(defalias 'claude-org-modern #'org-claude-modern
  "Turn on org-modern in this buffer when installed (see `org-claude-modern').")

(autoload 'claude-board "claude-board" "Live table of running agents and jobs." t)

(defgroup claude nil "Claude's Emacs." :group 'tools)

;;; sched: the scheduler's upcoming fires in org-agenda

(defcustom claude-sched-url (neomoon-service-file "scheduler/agenda.org")
  "The scheduler's agenda, an org file of its upcoming fires, written by its
service."
  :type 'string)

(defcustom claude-sched-file (expand-file-name "~/.cache/claude/sched.org")
  "Where `claude-sched-refresh' keeps the agenda; it is in `org-agenda-files'."
  :type 'file)

(defvar claude-sched--fetching nil "The running agenda fetch, or nil.")

(defun claude-sched--run (command done)
  "Run COMMAND in the background; call DONE with its exit status and output."
  (make-process :name "claude-sched" :noquery t :command command
                :buffer (generate-new-buffer " *claude-sched*" t)
                :sentinel (lambda (process _event)
                            (unless (process-live-p process)
                              (let ((buffer (process-buffer process)))
                                (unwind-protect
                                    (funcall done (process-exit-status process)
                                             (with-current-buffer buffer (string-trim (buffer-string))))
                                  (kill-buffer buffer)))))))

(defun claude-sched-refresh ()
  "Fetch the agenda into `claude-sched-file' in the background; on failure keep the
old file."
  (interactive)
  ;; a remote Neomoon has no host agenda to copy: nothing to refresh there
  (when (and (not (process-live-p claude-sched--fetching)) (file-exists-p claude-sched-url))
    (make-directory (file-name-directory claude-sched-file) t)
    ;; A temp name of its own: both Neomoon daemons (GNU and Neomacs) refresh the same
    ;; file, and a shared ".part" was renamed away by one under the other
    (let ((tmp (make-temp-name (concat claude-sched-file ".part-"))))
      (condition-case err
          (setq claude-sched--fetching
                (claude-sched--run
                 (list "cp" claude-sched-url tmp)
                 (lambda (status _out)
                   (if (eq status 0)
                       (rename-file tmp claude-sched-file t)
                     (ignore-errors (delete-file tmp))
                     (message "claude-sched: not refreshed (cp exit %s)" status)))))
        (error (message "claude-sched: not refreshed: %s" (error-message-string err)))))))

(defun claude-sched--arm ()
  "Start the repeating `claude-sched-refresh', replacing a running one."
  (neomoon-sched-every 300 #'claude-sched-refresh 'claude-sched-refresh :delay 0))
(defun claude-sched--before-agenda (&rest _) (claude-sched-refresh))
(unless noninteractive (claude-sched--arm))
(with-eval-after-load 'org-agenda
  (add-to-list 'org-agenda-files claude-sched-file)
  (advice-mapc (lambda (f _)
                 (when (or (eq f #'claude-sched--before-agenda)
                           (and (not (symbolp f)) (string-match-p "claude-sched-refresh" (prin1-to-string f))))
                   (advice-remove 'org-agenda f)))
               'org-agenda)
  (advice-add 'org-agenda :before #'claude-sched--before-agenda))

;;; Org tidy: realign every table when an Org buffer is saved (questions, tracker, notes).
(defun claude-org-tidy ()
  "Align all tables in the current Org buffer."
  (when (derived-mode-p 'org-mode)
    (org-table-map-tables #'org-table-align t)))
(defun claude-org-tidy-on-save ()
  (add-hook 'before-save-hook #'claude-org-tidy nil t))
(add-hook 'org-mode-hook #'claude-org-tidy-on-save)

;;;; Keys every Neomoon view shares

(declare-function evil-define-key* "evil-core")

(defun neomoon-bind-common (map refresh)
  "Give view keymap MAP the keys all Neomoon views share: gr (and g) REFRESH, q, ?.
In Evil's normal and motion states too, so a view differs only in its own keys."
  (define-key map (kbd "g") refresh)
  (define-key map (kbd "q") #'quit-window)
  (define-key map (kbd "?") #'describe-mode)
  (with-eval-after-load 'evil
    (evil-define-key* '(normal motion) map
      (kbd "gr") refresh (kbd "q") #'quit-window (kbd "?") #'describe-mode)))

(autoload 'neomoon-leader-local-define "neomoon-leader")

(defun neomoon-bind-leader (mode map bindings)
  "Under evil, bind BINDINGS, an alist of (KEY . COMMAND), at SPC m KEY in MAP.
MAP is the keymap symbol of MODE.  For keys that would shadow an evil motion
(f n e t s l u ...): Doom's `define-localleader-key!' when there is one, else
the transient SPC m opens (`neomoon-leader-local-define').  The plain MAP keeps
its own bindings for non-evil use."
  (if (fboundp 'define-localleader-key!)
      (eval `(define-localleader-key! :keymaps ',map
               ,@(mapcan (lambda (b) (list (car b) `#',(cdr b))) bindings))
            t)
    ;; SPC is neomoon-leader's intercept map: SPC m opens this transient
    (neomoon-leader-local-define mode bindings)))

(declare-function magit-section-forward "magit-section")
(declare-function magit-section-backward "magit-section")
(declare-function magit-section-forward-sibling "magit-section")
(declare-function magit-section-backward-sibling "magit-section")
(declare-function magit-section-toggle "magit-section")
(declare-function magit-section-show-level-1-all "magit-section")
(declare-function magit-section-show-level-2-all "magit-section")
(declare-function magit-section-show-level-3-all "magit-section")
(declare-function magit-section-show-level-4-all "magit-section")
(declare-function magit-section-show "magit-section")
(declare-function magit-section-hide "magit-section")
(declare-function magit-section-show-children "magit-section")

(defun neomoon-bind-sections (map)
  "Bind section motion and fold levels on magit sections in MAP for evil, as
evil-collection does, with vim's basic fold keys."
  (evil-define-key* '(normal motion) map
    (kbd "C-j") #'magit-section-forward
    (kbd "C-k") #'magit-section-backward
    (kbd "]]") #'magit-section-forward
    (kbd "[[") #'magit-section-backward
    (kbd "gj") #'magit-section-forward-sibling
    (kbd "gk") #'magit-section-backward-sibling
    (kbd "TAB") #'magit-section-toggle
    (kbd "M-1") #'magit-section-show-level-1-all
    (kbd "M-2") #'magit-section-show-level-2-all
    (kbd "M-3") #'magit-section-show-level-3-all
    (kbd "M-4") #'magit-section-show-level-4-all
    (kbd "za") #'magit-section-toggle
    (kbd "zo") #'magit-section-show
    (kbd "zc") #'magit-section-hide
    (kbd "zO") #'magit-section-show-children))

(provide 'claude)

;; After `provide': these libraries require `claude', so with one already loaded a hook that
;; ran earlier would require it again while it loads.
(with-eval-after-load 'claude-transcript (require 'claude-compose))
(with-eval-after-load 'claude-board (require 'claude-compose))
(with-eval-after-load 'claude-transcript (require 'claude-approve))
(with-eval-after-load 'claude-transcript (require 'neomoon-iface))
;;; claude.el ends here
;; Emacs' own D-Bus cannot reach the host's bus from a rootless container (claude-portal.el)
(autoload 'claude-portal-open "claude-portal")

(defun claude-browse-url (url &rest _)
  "Ask the host to open URL with its default handler (OpenURI portal, through
gdbus).  Only http, https, mailto and ftp go to the host.  While the portal is
being repaired the link waits up to 30 s, then is copied to the kill ring."
  (if (not (string-match-p "\\`\\(https?\\|mailto\\|ftp\\):" url))
      (message "Not opening %s on the host: only http, https, mailto and ftp links" url)
    (claude-portal-open url)))
