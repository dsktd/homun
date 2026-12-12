;;; claude-compose.el --- Compose Markdown messages to the manager's main session -*- coding: utf-8; lexical-binding: t -*-

;; `claude-compose' opens *claude-compose* in a bottom side window under a transcript of the main session (or
;; from the board's "Manager (main)" row); C-c C-c pipes the text to `claude-cal send', which
;; delivers it over the private cal socket as <channel source="cal"> (see docs/development.md of the
;; launcher: only this Emacs writes to that socket).  Agent transcripts are read-only.

(require 'claude-transcript-faces)
(require 'neomoon-paths)
(require 'neomoon-host)
(require 'neomoon-usage)
(require 'neomoon-layout)
(require 'neomoon-apps)
(require 'ring)
(require 'claude)
(require 'claude-agent)
(require 'claude-outbox)
(require 'claude-identity)
(require 'neomoon-menu)
(require 'neomoon-button)
(require 'neomoon-box-chat)
(require 'subr-x)
(require 'neomoon-data)
(require 'neomoon-draft)
(require 'claude-compose-model)
(require 'claude-compose-status)
(require 'claude-compose-queue)
(declare-function claude-bus-roles "claude-bus")
(declare-function claude-bus-user-dir "claude-bus")

(defgroup claude-compose nil "Messages from the user to the manager's main session." :group 'tools)

(defcustom claude-compose-auto-open t
  "Non-nil: showing the main session's transcript also opens the compose split."
  :type 'boolean)

(defcustom claude-compose-program
  (list "python3" (neomoon-launcher-file "bin/claude-cal") "send")
  "The command that reads a message on stdin and delivers it."
  :type '(repeat string))

(defcustom claude-compose-height 0.33
  "Height of the compose window: a fraction of the frame (0.33) or a number of
lines.
Only the first display uses it; resize the window freely after that."
  :type '(choice (float :tag "Fraction of the frame") (integer :tag "Lines")))

(defcustom claude-compose-mechanic-program
  (list "python3" (neomoon-launcher-file "bin/claude-mechanic-request"))
  "the Mechanic's request command; the route adds `repair from cal -' to send and
`who' to ask."
  :type '(repeat string))

(defvar claude-compose-history-file
  (expand-file-name "state/compose-history" (bound-and-true-p claude-service-dir))
  "Where sent messages are kept between sessions, as one Lisp list.")

(defvar claude-compose-history-size 100 "How many sent messages are remembered.")

(defvar claude-compose--history nil "Ring of sent messages, newest first; nil until used.")
(defvar-local claude-compose--index nil "Position in the history while browsing, else nil.")
(defvar-local claude-compose--draft nil "The text typed before browsing the history.")

(defvar claude-board-main-dir)
(declare-function claude-board--task "claude-board")
(declare-function claude-board-open "claude-board")
(declare-function claude-board--mains "claude-board")
(declare-function claude-board--role-file "claude-board")
(declare-function claude-bus-user-withdraw "claude-bus")
(declare-function claude-transcript-open "claude-transcript")
(declare-function claude-transcript-view-node-at "claude-transcript-view")
(declare-function claude-transcript-view--section "claude-transcript-view")
(declare-function claude-transcript-buffer "claude-transcript")
(declare-function evil-insert-state "evil-states")
(declare-function evil-define-minor-mode-key "evil-core")
(declare-function neomoon-layout-focus-toggle "neomoon-layout")
(declare-function neomoon-layout-clear "neomoon-layout")

;;; Routes
;; Each box has a route: the role it talks to, the command that sends, the command that says who
;; is on the other end.  *claude-compose* is the Manager's; *claude-compose: Mechanic* the mechanic's
;; (the user's words go through `claude-mechanic-request cal', which writes the Mechanic's cal-inbox: only this container mounts it writable).
;; The queue is the Manager's only: the Mechanic's box sends at once, and refuses while it is offline.
;;
;; The bus (stage 5): while a role's channel server shows its bus/<role>/reader-ok heartbeat,
;; any role's box sends by writing bus/<role>/user/host/<ns> (`claude-bus-user-write'); the
;; box is read-only to the role, whose reader marks each message in bus/<role>/user-state/host/
;; (sending/, then claimed/ or failed/); the compose box shows where it is from those markers
;; and prunes delivered messages from the box every minute.  The cal socket and the send state machine below stay only as the fallback
;; while that heartbeat is missing.

(require 'cl-lib)
(defvar claude-compose--outbox)
(defvar claude-compose--bus-watches)
(cl-defstruct (claude-compose-route (:constructor claude-compose-route--make))
  role buffer send who)

(defun claude-compose-route (role)
  "The route of ROLE (the symbol `manager' or `mechanic'), or nil."
  (pcase role
    ('manager (claude-compose-route--make
               :role 'manager :buffer "*claude-compose*" :send claude-compose-program
               :who (append (butlast claude-compose-program) '("who"))))
    ('mechanic (claude-compose-route--make
                :role 'mechanic :buffer (format "*claude-compose: %s*" (claude-role-name 'mechanic))
                :send (append claude-compose-mechanic-program '("cal" "-"))
                :who (append claude-compose-mechanic-program '("who"))))
    ((pred symbolp)
     ;; A box role with a chat socket sends there: its `send' is a function of the text and DONE
     (claude-compose-route--make
      :role role :buffer (format "*claude-compose: %s*" (claude-role-name role))
      :send (and (neomoon-box-chat-socket role)
                 (lambda (text done) (neomoon-box-chat-send role text done)))))))

(defvar-local claude-compose--route nil "The route of this compose box.")

(defun claude-compose--route ()
  "The route of the current box (the Manager's outside one)."
  (or claude-compose--route (claude-compose-route 'manager)))

(defun claude-compose--manager-p ()
  (eq (claude-compose-route-role (claude-compose--route)) 'manager))

(defun claude-compose--route-for-file (file)
  "The route of the role whose main session transcript is FILE, or nil (an
agent's)."
  (require 'claude-board)
  (when file
    (or (and (claude-compose--main-file-p file) (claude-compose-route 'manager))
        (when-let* ((task (seq-find (lambda (task)
                                      (and (eq (plist-get task :kind) 'main)
                                           (plist-get task :transcript)
                                           (file-equal-p (plist-get task :transcript) file)))
                                    (claude-board--mains))))
          (claude-compose-route (plist-get task :role))))))

;;; Which session

(defun claude-compose--main-file ()
  "The main session's transcript: the pinned one, else the newest in
`claude-board-main-dir'."
  (require 'claude)
  (require 'claude-board)
  (claude-board--role-file 'manager claude-board-main-dir))

(defun claude-compose--main-file-p (file)
  "Non-nil when FILE is the main session's transcript."
  (when-let* ((file) (main (claude-compose--main-file)))
    (file-equal-p file main)))

;;; The box

(defun claude-compose--input ()
  "The text being composed."
  (buffer-substring-no-properties (point-min) (point-max)))

(defun claude-compose--set-input (text)
  "Replace the text being composed with TEXT; the same text leaves point and undo
alone."
  (unless (equal text (claude-compose--input))
    (erase-buffer)
    (insert text)))

;;; History

(defun claude-compose--load-history ()
  "The history ring, read from `claude-compose-history-file' on first use."
  (or claude-compose--history
      (let ((ring (make-ring claude-compose-history-size)))
        (when (file-readable-p claude-compose-history-file)
          (dolist (text (reverse (neomoon-data-read-eld claude-compose-history-file)))
            (when (stringp text) (ring-insert ring text))))
        (setq claude-compose--history ring))))

(defun claude-compose--remember (text)
  "Add TEXT to the history and save it."
  (let ((ring (claude-compose--load-history)))
    (ring-insert ring text)
    (neomoon-data-write-atomic
     claude-compose-history-file
     (let ((print-length nil) (print-level nil) (print-circle nil))
       (prin1-to-string (ring-elements ring))))))

(defun claude-compose--browse (step)
  "Show the history entry STEP places older (negative: newer); before the newest,
the draft."
  (let* ((ring (claude-compose--load-history))
         (index (+ (or claude-compose--index -1) step)))
    (when (and (null claude-compose--index) (> step 0))
      (setq claude-compose--draft (claude-compose--input)))
    (cond ((>= index (ring-length ring)) (user-error "No older message"))
          ((< index 0) (setq claude-compose--index nil)
           (claude-compose--set-input claude-compose--draft))
          (t (setq claude-compose--index index)
             (claude-compose--set-input (ring-ref ring index))))))

(defun claude-compose-previous ()
  "Replace the text with the previous (older) sent message."
  (interactive)
  (claude-compose--browse 1))

(defun claude-compose-next ()
  "Replace the text with the next (newer) sent message, then the draft."
  (interactive)
  (unless claude-compose--index (user-error "Already at the draft"))
  (claude-compose--browse -1))

;;; Recipient: who is listening on the cal socket (`claude-cal who'), shown on the header line

(defvar-local claude-compose--who nil
  "The last answer of `claude-cal who': a plist (:role :name :emoji) or (:error
TEXT).")

(defun claude-compose--who-parse (output status)
  "Parse OUTPUT of `claude-cal who' (exit STATUS) into a plist, or (:error TEXT)."
  (let ((text (string-trim output)))
    (condition-case nil
        (if (or (eql status 0) (string-prefix-p "{" text))
            (let* ((j (json-parse-string text :object-type 'alist))
                   (who (list :role (alist-get 'role j) :name (alist-get 'name j)
                              :emoji (alist-get 'emoji j) :session (alist-get 'session j))))
              ;; An offline answer still names the role: the header says so
              (if (eq (alist-get 'online j t) :false)
                  (append (list :error (or (alist-get 'reason j) "offline")) who)
                who))
          (list :error (string-remove-prefix "claude-cal: " text)))
      (error (list :error (if (string-empty-p text) "nobody listening" text))))))

(defun claude-compose--send-button ()
  "The Send button, a tap target, on the phone and in a terminal frame.
A tap sends this window's draft.  A graphic desktop frame has none: C-c C-c."
  (when (or (bound-and-true-p neomoon-layout-phone) (not (display-graphic-p)))
    (propertize (neomoon-button "Send" 'primary #'claude-compose-send t) 'help-echo "Send (C-c C-c)")))

(defconst claude-compose--header-heights
  '((1.5 1.3 1.15 1.05 1.0 1.0) (1.2 1.1 1.05 1.0 1.0 1.0))
  "Heights of header levels 1 to 6: the desktop's, then the phone's (53 columns).")

(defun claude-compose--style ()
  "Show Markdown markup, richly styled, in this buffer only.
Headers scale by face remapping, so other Markdown buffers keep their faces."
  (setq-local markdown-hide-markup nil
              markdown-header-scaling t
              markdown-fontify-code-blocks-natively t)
  (let ((heights (nth (if (bound-and-true-p neomoon-layout-phone) 1 0)
                      claude-compose--header-heights)))
    (cl-loop for level from 1 to 6
             for height in heights
             do (face-remap-add-relative (intern (format "markdown-header-face-%d" level))
                                         :height height))))

(defun claude-compose--header ()
  "Header line text, the recipient, and on the phone its Send button."
  (let ((m (claude-compose-model)))
    (claude-compose--memo
     'who (list (plist-get m :who) (bound-and-true-p neomoon-layout-phone) (display-graphic-p))
     (lambda ()
       (concat (claude-compose--header-who)
               (when-let* ((b (claude-compose--send-button))) (concat "  " b)))))))

(defun claude-compose--header-who ()
  "The recipient, in its role colour, or the reason nobody takes the message."
  (let ((who claude-compose--who))
    (cond
     ((null who) " → …")
     ((and (plist-get who :error) (plist-get who :name))
      (propertize (format " → %s%s (offline)"
                          (if-let* ((e (plist-get who :emoji)) ((stringp e))) (concat e " ") "")
                          (plist-get who :name))
                  'face 'shadow))
     ((plist-get who :error) (propertize " → nobody listening" 'face 'error))
     (t (let* ((role (plist-get who :role))
               (color (and (stringp role) (fboundp 'neomoon-tools-role-colour)
                           (neomoon-tools-role-colour role))))
          (propertize (format " → %s%s" (if-let* ((e (plist-get who :emoji)) ((stringp e))) (concat e " ") "")
                              (plist-get who :name))
                      'face (if color `(:foreground ,color :weight bold) 'bold)))))))

(defun claude-compose--who-refresh ()
  "Ask the listener who it is, asynchronously; the header updates when it answers."
  (if (or (null (claude-compose-route-who (claude-compose--route)))
          (claude-compose--stream-dir))
      ;; No listener to ask (the Mechanic) or a headless role (its stream, not a cal socket,
      ;; is its reader): name the role from its style
      (let* ((role (symbol-name (claude-compose-route-role (claude-compose--route))))
             (style (and (fboundp 'neomoon-tools-role-style) (neomoon-tools-role-style role))))
        (setq claude-compose--who
              (append (unless (or (claude-compose--stream-dir)
                                  (functionp (claude-compose-route-send (claude-compose--route)))
                                  (claude-compose--bus-p (claude-compose--route)))
                        (list :error "no reader"))
                      (list :role role :name (or (plist-get style :name) role)
                            :emoji (plist-get style :emoji)))))
  (let ((out (generate-new-buffer " *claude-who*" t))
        (buffer (current-buffer)))
    (condition-case nil
        (make-process
         :name "claude-who" :buffer out :noquery t :connection-type 'pipe
         :command (claude-compose-route-who (claude-compose--route))
         :sentinel
         (lambda (proc _event)
           (unless (process-live-p proc)
             (let ((who (claude-compose--who-parse
                         (with-current-buffer out (buffer-string)) (process-exit-status proc))))
               (kill-buffer out)
               (when (buffer-live-p buffer)
                 (with-current-buffer buffer
                   (setq claude-compose--who who)
                   (force-mode-line-update)))))))
      (file-missing (kill-buffer out)
                    (setq claude-compose--who (list :error "cannot run the who command")))))))

;;; Reference chips

(defun claude-compose--ref-here ()
  "The typed reference at point of the current buffer as (KIND . TARGET), or nil.
A stage node (text property `neomoon-node', a SCENE/NODE string), a board row, a
transcript entry, else the visiting file with its line."
  (cond ((get-text-property (point) 'neomoon-node)
         (cons "stage" (get-text-property (point) 'neomoon-node)))
        ((and (fboundp 'claude-board--task-at-point) (claude-board--task-at-point))
         (cons "board" (format "%s" (plist-get (claude-board--task-at-point) :id))))
        ((and (claude-transcript-buffer-p)
              (let ((v (and-let* ((node (claude-transcript-view-node-at)))
                         (cdr (claude-transcript-view--section node)))))
                (and (stringp v) (cons "transcript" v)))))
        (buffer-file-name
         (cons "file" (format "%s:%d" buffer-file-name (line-number-at-pos))))))

(defun claude-compose-ref-insert ()
  "Insert a chip for what point is on in the most recent other window."
  (interactive)
  (let* ((window (or (get-mru-window nil nil t) (user-error "No other window")))
         (ref (with-selected-window window (claude-compose--ref-here))))
    (unless ref (user-error "Nothing to refer to there"))
    (insert (propertize (format "[%s:%s]" (car ref) (cdr ref))
                        'neomoon-ref ref 'face 'link 'rear-nonsticky t))))

(defun claude-compose--refs (&optional beg end)
  "The chips between BEG and END (default: the buffer) as \"kind:target\" strings, in
order."
  (let (refs (pos (or beg (point-min))) (end (or end (point-max))))
    (while (< pos end)
      (let ((ref (get-text-property pos 'neomoon-ref))
            (next (next-single-property-change pos 'neomoon-ref nil end)))
        (when ref (push (format "%s:%s" (car ref) (cdr ref)) refs))
        (setq pos next)))
    (nreverse refs)))

(defun claude-compose--wire (text refs)
  "TEXT as the cal channel reads it: a JSON envelope whose `client' attribute
names this Emacs (`neomoon-client') and whose `ref' attribute lists REFS when
there are any."
  (json-serialize
   `((meta . ((client . ,(neomoon-client))
              ,@(and refs `((ref . ,(string-join refs ","))))))
     (text . ,text))))

;;; Sending

(defun claude-compose--stream-dir ()
  "The stream directory of the box's role when it runs headless, else nil."
  (let* ((role (symbol-name (claude-compose-route-role (claude-compose--route))))
         (base (neomoon-service-file (concat role "/")))
         (mode (expand-file-name "session-mode" base)))
    (and (file-readable-p mode)
         (equal "headless" (string-trim (neomoon-data-slurp mode)))
         (file-exists-p (expand-file-name "stream/in" base))
         (expand-file-name "stream" base))))

(defun claude-compose--stream-turn (text)
  "TEXT as the user's words, marked as the cal channel marks them."
  (format "<channel source=\"cal\" client=\"%s\" ts=\"%s\">%s</channel>"
          (neomoon-client) (format-time-string "%FT%T%z") text))

(defun claude-compose--send-direct (text &optional stream)
  "Send TEXT through the box's route at once (the Mechanic's), or onto STREAM, a
headless role's stream directory; on a refusal show it and put TEXT back in an
empty box."
  (let* ((buffer (current-buffer))
         (name (or (plist-get claude-compose--who :name) "the session"))
         ;; The Manager's words show in its transcript as sending, then sent, until it logs them
         (item (and (claude-compose--manager-p)
                    (prog1 (claude-compose--add (neomoon-data-id) text 'sending)
                      (claude-compose--changed)))))
    (funcall
     (if stream
         (lambda (text done)
           (claude-agent-stream-send
            stream (claude-agent-stream-user-turn (claude-compose--stream-turn text)) done))
       (lambda (text done)
         (claude-compose--start (claude-compose-route-send (claude-compose--route)) text done)))
     text
     (lambda (error)
       (when item (claude-compose--settle item error))
       (if (null error)
           (message "sent to %s" name)
         (message "Not sent to %s: %s" name error)
         (when (buffer-live-p buffer)
           (with-current-buffer buffer
             (when (string-blank-p (claude-compose--input))
               (claude-compose--set-input text)))))))))

;; A send puts every window on the sender's transcript at the end; the transcript's own
;; follow logic (`claude-transcript--keeping-windows') then keeps them there.
(defun claude-compose--stick-transcripts ()
  "Jump the windows showing the current route's transcript to its end."
  (let ((route (claude-compose--route)))
    (dolist (buffer (buffer-list))
      (with-current-buffer buffer
        (when (and (claude-transcript-buffer-p)
                   (get-buffer-window buffer t)
                   (eq route (claude-compose--route-for-file (claude-transcript-file))))
          (claude-transcript-goto-end))))))

(defun claude-compose-send ()
  "Send the text: onto the stream FIFO of a headless role (the Manager's too: its
claude reads no bus nor outbox then), else over the bus when the role reads it
there, else the fallback: to the manager through the outbox (never waits), to
the Mechanic at once."
  (interactive)
  (let ((text (string-trim (claude-compose--input))))
    (when (string-empty-p text) (user-error "Nothing to send"))
    (when (equal text (string-trim neomoon-layout-placeholder-text))
      (user-error "That is a placeholder, not a message"))
    (cond ((claude-compose--stream-dir)
           (claude-compose--send-direct text (claude-compose--stream-dir)))
          ((claude-compose--bus-p (claude-compose--route))
           (claude-compose--bus-send (claude-compose--route) text))
          ((claude-compose--manager-p)
           (claude-compose--enqueue (claude-compose--wire text (claude-compose--refs))))
          ((claude-compose-route-send (claude-compose--route))
           (claude-compose--send-direct text))
          (t (user-error "%s reads no messages now (no bus/%s/reader-ok)"
                         (claude-compose-route-role (claude-compose--route))
                         (claude-compose-route-role (claude-compose--route)))))
    (claude-compose--remember text)
    (claude-compose--stick-transcripts)
    (neomoon-draft-clear)
    (claude-compose--set-input "")
    (setq claude-compose--index nil)
    (claude-compose--who-refresh)))

(defun claude-compose-cancel ()
  "Close the compose window; the draft stays."
  (interactive)
  (quit-window))

;;; Background

(defun claude-compose-background ()
  "Move the box's role's running foreground commands to the background, as
Claude Code's C-b does: a `background_tasks' control request on its stream."
  (interactive)
  (if-let* ((stream (claude-compose--stream-dir)))
      (claude-agent-stream-send
       stream '((type . "control_request") (request . ((subtype . "background_tasks"))))
       (lambda (error) (message (if error "Not sent: %s" "Backgrounded") error)))
    (user-error "This role does not run headless")))

;;; Mode

(defvar-keymap claude-compose-send-map
  :doc "The one C-c C-c entry: desktop compose and the phone's compose buffer share it.
The phone remaps `claude-compose-send' to its own Send."
  "C-c C-c" #'claude-compose-send)

(autoload 'neomoon-switch-role "neomoon-role" nil t)
(autoload 'neomoon-switch-role-previous "neomoon-role" nil t)
(defvar-keymap claude-compose-mode-map
  :parent claude-compose-send-map
  "M-j" #'neomoon-switch-role "M-k" #'neomoon-switch-role-previous
  "C-c C-k" #'claude-compose-cancel
  "C-c C-r" #'claude-compose-retry
  "C-c C-d" #'claude-compose-drop
  "C-c C-b" #'claude-compose-background
  "C-c C-u" #'neomoon-draft-recover
  "M-RET" #'claude-compose-ref-insert
  "M-p" #'claude-compose-previous
  "M-n" #'claude-compose-next
  "C-c a" #'neomoon-ask
  "C-c ?" #'neomoon-menu-compose)

(defun claude-compose-header-click (event)
  "Send when EVENT, a click in the header line, is on the Send button.
A terminal reports a header click without the string under it, so the
button's own key map is not found; the column tells."
  (interactive "e")
  (let* ((header (claude-compose--header))
         (at (next-single-property-change 0 'keymap header))
         (col (car (posn-col-row (event-start event)))))
    (when (and at col (>= col at)) (claude-compose-send))))

(define-key claude-compose-mode-map [header-line mouse-1] #'claude-compose-header-click)

(define-minor-mode claude-compose-mode
  "C-c C-c sends to the manager, C-c C-k closes (keeps the draft), M-p/M-n browse
history, C-c C-r retries a failed message, C-c C-d drops it, C-c C-b
backgrounds the role's running commands."
  :lighter " Compose" :keymap claude-compose-mode-map)

(with-eval-after-load 'evil
  (evil-define-minor-mode-key '(normal insert) 'claude-compose-mode
    (kbd "C-c C-c") #'claude-compose-send
    (kbd "C-c C-k") #'claude-compose-cancel
    (kbd "C-c C-r") #'claude-compose-retry
    (kbd "C-c C-d") #'claude-compose-drop
    (kbd "C-c C-b") #'claude-compose-background
    (kbd "M-RET") #'claude-compose-ref-insert
    (kbd "M-p") #'claude-compose-previous
    (kbd "M-n") #'claude-compose-next)
  ;; Doom's edit-buffer convention
  (evil-define-minor-mode-key 'normal 'claude-compose-mode
    (kbd "ZZ") #'claude-compose-send
    (kbd "ZQ") #'claude-compose-cancel
    (kbd "TAB") #'neomoon-layout-focus-toggle))

(defun claude-compose--buffer (&optional route)
  "The compose buffer of ROUTE (default: the Manager's), set up on first use."
  (let ((route (or route (claude-compose-route 'manager))))
    (or (get-buffer (claude-compose-route-buffer route))
      (with-current-buffer (get-buffer-create (claude-compose-route-buffer route))
        (cond ((fboundp 'gfm-mode) (gfm-mode))
              ((fboundp 'markdown-mode) (markdown-mode))
              (t (text-mode)))
        (claude-compose-mode)
        (neomoon-apps-run 'compose-buffer-setup)
        ;; After the major mode: it kills buffer-local variables
        (setq claude-compose--route route)
        ;; The unsent text survives a restart: one draft per target
        (neomoon-draft-attach (symbol-name (claude-compose-route-role route)))
        (claude-compose--style)
        (setq-local header-line-format '(:eval (claude-compose--header))
                    neomoon-label-state '((:eval (claude-compose--state)))
                    revert-buffer-function #'claude-compose--revert)
        (when (executable-find "aspell")
          (setq-local ispell-program-name "aspell")
          ;; Flyspell's default waits with `sit-for' after each typed word, inside the command
          ;; loop: a timer does the same check without blocking
          (setq-local flyspell-delay-use-timer t)
          (flyspell-mode 1))
        (current-buffer)))))

(defun claude-compose--revert (&rest _)
  "A compose box visits no file: keep the draft." (message "Compose box: no file, draft kept"))

(defun claude-compose--label-open-boxes ()
  "Give the boxes already open (their header line is this file's) label and revert."
  (dolist (buffer (buffer-list))
    (with-current-buffer buffer
      (when (equal header-line-format '(:eval (claude-compose--header)))
        (setq-local neomoon-label-state '((:eval (claude-compose--state)))
                    revert-buffer-function #'claude-compose--revert)))))

;; A reload: a box opened by older code kept its state on the header line
(claude-compose--label-open-boxes)

(defun claude-compose--show (&optional route)
  "Show the compose box of ROUTE (default: the Manager's) in the bottom side
window, slot 0, replacing the box there; enter it.  Never in the main area,
whatever action the caller bound."
  (let* ((buffer (claude-compose--buffer route))
         (window (neomoon-layout-place buffer t)))
    (with-current-buffer buffer
      (claude-compose--who-refresh)
      ;; In the box only: when it could not be shown, the current buffer is another one
      (when (and window (fboundp 'evil-insert-state)) (evil-insert-state)))
    window))

;;;###autoload
(defun claude-compose ()
  "Compose a Markdown message to the manager's main session in a split below.
In an agent's transcript this refuses: only the main session takes messages."
  (interactive)
  (cond
   ((claude-transcript-buffer-p)
    (claude-compose--show
     (or (claude-compose--route-for-file (claude-transcript-file))
         (user-error "This is an agent transcript: read-only, only a role's main session takes messages"))))
   ((derived-mode-p 'claude-board-mode)
    (unless (eq (plist-get (claude-board--task) :kind) 'main)
      (user-error "Only a role's main row takes messages"))
    (claude-board-open))
   (t
    ;; A box shows only beside its transcript (`claude-compose--pair'): open that first
    (let ((file (claude-compose--main-file)))
      (unless (or (null file)
                  (assoc (claude-compose-route-buffer (claude-compose-route 'manager))
                         (claude-compose--visible-routes (selected-frame))))
        (claude-transcript-open file)))
    (claude-compose--show))))

(defun claude-compose--roles ()
  "The roles a message can go to: the Manager, the Mechanic where this host has
one, and every role on the bus."
  (delete-dups (append (cons "manager" (and (neomoon-has 'mechanic) '("mechanic")))
                       (and (require 'claude-bus nil t)
                            (remove "user" (claude-bus-roles))))))

;;;###autoload
(defun claude-compose-to (role)
  "Compose a message to ROLE (any role on the bus, or the Manager or Mechanic's
fallback)."
  (interactive
   (list (intern (completing-read "Message to: " (claude-compose--roles) nil t))))
  ;; The phone composes in its own buffer, to `claude-remote-home-role'
  (when (boundp 'claude-remote-home-role)
    (setq claude-remote-home-role (symbol-name role)))
  (claude-compose--follow-transcript role)
  (claude-compose--show (claude-compose-route role)))

(defun claude-compose--follow-transcript (role)
  "Switch the windows showing a transcript to ROLE's main session; other buffers
stay put.
Nothing changes when ROLE has no readable transcript."
  (when-let* ((windows (seq-filter (lambda (w)
                                     (with-current-buffer (window-buffer w)
                                       (or (claude-transcript-buffer-p) neomoon-box-chat--role)))
                                   (window-list)))
              (buffer (if (neomoon-box-chat-socket role)
                          (neomoon-box-chat-buffer (symbol-name role))
                        (when-let* ((file (plist-get (seq-find (lambda (m) (eq (plist-get m :role) role))
                                                               (claude-board--mains))
                                                     :transcript))
                                    ((file-readable-p file)))
                          (claude-transcript-buffer file)))))
    (progn
      (dolist (w windows)
        ;; A locked layout dedicates the transcript region; a role switch keeps that.
        (let ((dedicated (window-dedicated-p w)))
          (set-window-dedicated-p w nil)
          (set-window-buffer w buffer)
          (set-window-dedicated-p w dedicated))))))

;;; A box is visible only while its transcript is

(defvar claude-compose--pairing nil "Non-nil while `claude-compose--pair' changes windows.")
(defvar claude-compose--pair-timer nil)

(defun claude-compose--visible-routes (frame)
  "The routes of the main transcripts the windows of FRAME show, one per box."
  (let (routes)
    (dolist (window (window-list frame 'no-minibuf))
      (with-current-buffer (window-buffer window)
        ;; The focus view reads a transcript too: its box stays
        (when-let* ((route (if neomoon-box-chat--role
                               (claude-compose-route (intern neomoon-box-chat--role))
                             (when-let* ((file (cond ((claude-transcript-buffer-p)
                                                      (claude-transcript-file))
                                                     ((neomoon-apps-first 'compose-file)))))
                               (ignore-errors (claude-compose--route-for-file file))))))
          (unless (assoc (claude-compose-route-buffer route) routes)
            (push (cons (claude-compose-route-buffer route) route) routes)))))
    (nreverse routes)))

(defun claude-compose--box-p (window)
  "Non-nil when WINDOW shows a compose box."
  (with-current-buffer (window-buffer window)
    (and (bound-and-true-p claude-compose-mode) claude-compose--route t)))

(defun claude-compose--pair-frame (frame)
  "In FRAME, close each box whose transcript is not shown, and with
`claude-compose-auto-open' show the box of a transcript that just appeared."
  (let* ((routes (claude-compose--visible-routes frame))
         (before (frame-parameter frame 'claude-compose-boxes))
         (boxes nil))
    (dolist (window (window-list frame 'no-minibuf))
      (when (claude-compose--box-p window)
        (let ((name (buffer-name (window-buffer window))))
          (if (assoc name routes)
              (push name boxes)
            (neomoon-layout-close window)))))
    (set-frame-parameter frame 'claude-compose-boxes (mapcar #'car routes))
    (when claude-compose-auto-open
      (pcase-dolist (`(,name . ,route) routes)
        (unless (or (member name boxes) (member name before))
          (with-selected-frame frame
            (save-selected-window (claude-compose--show route))))))))

(defun claude-compose--pair ()
  "Pair the compose boxes of every frame with the transcripts it shows."
  (setq claude-compose--pair-timer nil)
  (unless claude-compose--pairing
    (let ((claude-compose--pairing t))
      (dolist (frame (frame-list))
        (when (frame-live-p frame)
          (ignore-errors (claude-compose--pair-frame frame)))))))

(defun claude-compose--pair-soon (&rest _)
  "Run `claude-compose--pair' once the command that changed a window is over."
  ;; Bare timer: pairs in the command that changed the window, a busy wait would show the box unpaired
  (unless (or claude-compose--pairing (timerp claude-compose--pair-timer))
    (setq claude-compose--pair-timer (run-with-timer 0 nil #'claude-compose--pair))))

(add-hook 'window-buffer-change-functions #'claude-compose--pair-soon)

(defun claude-compose--auto (file &rest _)
  "After `claude-transcript-open' of a role's main session FILE: show that role's
box."
  (when claude-compose-auto-open
    (when-let* ((route (claude-compose--route-for-file file)))
      (claude-compose--show route))))

(advice-add 'claude-transcript-open :after #'claude-compose--auto)

;;; Keys: C-c m in the transcript and the board, SPC m c under evil

(declare-function evil-define-key* "evil-core")

(defun claude-compose--bind (feature map)
  "Bind `claude-compose' in MAP of FEATURE once it is loaded."
  (with-eval-after-load feature
    (define-key (symbol-value map) (kbd "C-c m") #'claude-compose)
    (with-eval-after-load 'evil
      (evil-define-key* '(normal motion) (symbol-value map)
        (kbd "SPC m c") #'claude-compose))))

(claude-compose--bind 'claude-transcript 'claude-transcript-mode-map)
(claude-compose--bind 'claude-board 'claude-board-mode-map)

(ignore-errors (claude-compose--recover))
(ignore-errors (claude-compose--queue-watch))
(ignore-errors (claude-compose--sync))
(ignore-errors (claude-compose--status-start))
(ignore-errors (claude-compose--claim-timer))
(ignore-errors
  (when (and (require 'claude-bus nil t) (file-directory-p (claude-bus-user-dir 'manager)))
    (claude-compose--bus-watch 'manager)))

(provide 'claude-compose)
;;; claude-compose.el ends here
