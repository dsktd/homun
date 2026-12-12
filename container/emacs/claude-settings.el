;;; claude-settings.el --- the user's settings page for Neomoon -*- coding: utf-8; lexical-binding: t -*-

;; One buffer of the options worth changing, grouped under headings, each a
;; control of the Stage scene `claude-settings-scene' with a one-line description and a reset.
;; A change applies at once (the variable is set and widgetry buffers and the
;; board are redrawn) and is saved to `claude-settings-file', which
;; `claude-settings-load' reads at startup (neomoon.el).  Never Doom's custom-file.

;;; Code:

(require 'neomoon-paths)
(require 'neomoon-data)
(require 'neomoon-sched)
(require 'neomoon-fold)
(require 'neomoon-dir)
(require 'cl-lib)
(require 'subr-x)
(require 'neomoon-stage-store)
(require 'neomoon-apps)
(autoload 'claude-pair-phone "claude-pair" nil t)

(defvar claude-settings-file (neomoon-service-file "emacs/settings.eld")
  "Where changed settings are kept: an alist of (VARIABLE . VALUE).")

(defconst claude-settings-scene "settings" "The id of the settings scene on the Stage.")

(defconst claude-settings-groups
  '(("Look"
     (neomoon-facelift-oled boolean "OLED black: a pure black background instead of the calm grey (on by default on the phone).")
     (widgetry-corner-radius integer "Pixels of the rounded widget corners." :min 0 :max 12 :step 0.1)
     (widgetry-flash-style set "How a widget shows it activated; several draw together."
                           :choices (border flash tick sweep))
     (neomoon-layout-orientation choice "Layout family: by the frame's shape, or always wide or portrait."
                                :choices (auto wide portrait))
     (neomoon-layout-board-width number "Fraction of the frame the left board takes." :min 0.08 :max 0.6 :step 0.01)
     (neomoon-layout-right-width number "Fraction of the frame the right activity column takes." :min 0.08 :max 0.6 :step 0.01)
     (neomoon-layout-lock boolean "Slot windows keep their buffer, cannot be deleted, and have no clickable mode line.")
     (neomoon-stage-tools set "Tool tabs pinned first in the stage region."
                         :choices (agenda todos questions live)))
    ("Motion"
     (claude-transcript-fade-style choice "How a new transcript entry comes in; off for rapid replies."
                                   :choices (off fade fade-swipe stagger))
     (claude-transcript-fade-seconds number "Seconds an entry, or each line of a stagger, takes to fade in."
                                     :min 0.05 :max 2.0)
     (claude-transcript-fade-stagger number "Seconds between two lines of a stagger." :min 0.005 :max 0.3 :step 0.005)
     (widgetry-hover-time number "Seconds a widget takes to light up on hover." :min 0.02 :max 1.0)
     (widgetry-button-hold-time number "Seconds to hold a hold button to arm it." :min 0.1 :max 3.0))
    ("Transcript"
     (claude-transcript-tail-turns integer "Turns rendered on open and refresh." :min 20 :max 1000 :step 5)
     (neomoon-transcript-tools choice "Tool calls the transcript shows: summary (rows while the turn works, one summary row once the reply is written), only while running (a failed one stays as a row), all, or none; the Activity box keeps them all."
                               :choices (summary running all none))
     (neomoon-living boolean "Living conversation: insert state or e edits past messages as a draft (C-c C-c sends, C-c C-k drops); the agent revises its own entries in place.")
     (claude-transcript-result-lines integer "Lines of a tool result before it is cut." :min 5 :max 200 :step 1)
     (claude-transcript-noop-display choice "What a \"No response requested.\" turn shows, dim on the assistant's side; none hides it."
                                     :choices ("🫡" "o7" "No response requested." nil))
     (claude-transcript-receipt-style choice "The mark at the end of each of your messages: sent, seen, answered, or flagged when a turn ended without a reply; none hides it."
                                      :choices (ticks dots off))
     (claude-transcript-emphasis choice "Emphasis in assistant Markdown: bold, italic, code, headings, links, numbers, hashes, paths and status lines in their own faces; neomacs adds rounded code and heading gradients; none keeps the plain look."
                                 :choices (nil plain neomacs))
     (claude-compose-auto-open boolean "Opening the main transcript also opens the compose split.")
     (claude-compose-emoji-enabled boolean "Typing : and two letters in a compose box offers emoji (RET or TAB inserts it).")
     (neomoon-harper-modes set "Check spelling and grammar with harper-ls in these (needs harper-ls; applies to buffers opened next); none turns it off."
                         :choices (compose org text))
     (claude-follow-display choice "What an agent's new edit shows while auto-follow is on."
                            :choices (file diff nil)))
    ("Board and work"
     (claude-board-visible-columns set "Optional columns the board shows (c on the board); Task stays."
                                   :choices (type model age context activity tokens)))
    ("Apps"
     (neomoon-vibe-show boolean "Show the Vibe row at the top of the board (M-x neomoon-vibe-on works without it).")
     (neomoon-apps-disabled set "Optional apps that are switched off; a restart or live reload applies it."
                            :choices neomoon-apps-names))
    ("Attention"
     (claude-attn-quiet boolean "Hold interrupt pushes to the phone during the quiet hours (off by default).")
     (claude-attn-quiet-start integer "Hour the quiet hours start (equal to the end: none)." :min 0 :max 23 :step 1)
     (claude-attn-quiet-end integer "Hour the quiet hours end." :min 0 :max 23 :step 1))
    ("Self-healing"
     (claude-livefix choice claude-livefix-description :choices (off ask auto))
     (claude-livefix-daily-cap integer "Model calls per day; the live fixer pauses at it." :min 1 :max 200 :step 1)
     (claude-livefix-burst integer "Live patches the fixer may load within the burst window." :min 1 :max 10 :step 1)
     (claude-livefix-burst-window integer "Seconds the burst limit counts over." :min 60 :max 3600 :step 60))
    ("Advanced"
     (claude-transcript-poll-interval number "Seconds between transcript checks without file notification."
                                      :min 0.5 :max 10.0 :step 0.05)
     (claude-board-interval integer "Seconds between redraws of a visible board." :min 1 :max 60 :step 0.1)
     (neomoon-layout-narrow-width integer "Width in px where Neomoon turns single-column (with a margin either side)." :min 400 :max 2400 :step 20)
     (claude-attn-desk-idle integer "Seconds idle after which the user no longer counts as at the desktop." :min 30 :max 3600 :step 30)
     (claude-auto-reload boolean "Load a Neomoon Elisp file again when it changes on disk.")
     (neomoon-live-reload-auto boolean "Load each live landing's Elisp in order and in slices.")
     (neomoon-local-model boolean "Local model: let roles and jobs use the local model (off writes .services/local-model/off).")))
  "Headings and their rows: (VARIABLE KIND DESCRIPTION . PROPS).
KIND is boolean, choice, set, number, integer or distance (nil shown as 0).
The group named in `claude-settings-collapsed' starts folded.")

(defconst claude-settings-retired
  '(widgetry-button-motion-time widgetry-button-press-time widgetry-button-ease-time
    widgetry-button-hint-time widgetry-button-confirm-distance widgetry-flash-time
    widgetry-drag-threshold widgetry-slider-drag-step claude-compose-height
    neomoon-layout-settle-seconds claude-board-throttle neomoon-facelift
    claude-compose-harper-enabled)
  "Settings the page no longer offers: a saved value of one is ignored and dropped
on the next save, so its default rules.")

;; The local model's switch is a file the container CLI neomoon-ask-local reads.
(defcustom neomoon-local-model t
  "Non-nil: roles and jobs may use the local model.
Nil writes .services/local-model/off."
  :type 'boolean :group 'claude)

(defun neomoon-local-model--apply (_symbol value operation _where)
  "Write or delete the off file as VALUE says (a variable watcher)."
  (unless (memq operation '(makunbound let unlet))
    (let ((off (neomoon-service-file "local-model/off")))
      (if value
          (when (file-exists-p off) (delete-file off))
        (make-directory (file-name-directory off) t)
        (write-region "" nil off nil 'silent)))))

(add-variable-watcher 'neomoon-local-model #'neomoon-local-model--apply)

(defconst claude-settings-collapsed "Advanced" "The group shown folded until opened.")

(defvar claude-settings--open nil "Non-nil when the folded group is open.")

;;;; Storage

(defun claude-settings--saved ()
  "The saved alist, or nil."
  (when (file-readable-p claude-settings-file)
    (condition-case err
        (with-temp-buffer
          (insert-file-contents claude-settings-file)
          (read (current-buffer)))
      (error (message "claude-settings: cannot read %s: %s"
                      claude-settings-file (error-message-string err))
             nil))))

(defun claude-settings--write (alist)
  "Write ALIST to `claude-settings-file', through a temp file."
  (neomoon-data-write-atomic
   claude-settings-file
   (with-temp-buffer
     (insert ";; claude-settings: written by the settings page  -*- lisp-data -*-\n")
     (let ((print-length nil) (print-level nil) (print-circle nil))
       (pp alist (current-buffer)))
     (buffer-string))))

(defun claude-settings-load ()
  "Set every saved setting; before a library loads, its defcustom keeps it."
  (pcase-dolist (`(,var . ,value) (claude-settings--saved))
    (when (and (symbolp var) (not (memq var claude-settings-retired)))
      (set-default var value))))

(defun claude-settings--default (var)
  "The default value of VAR: its defcustom's, else its value."
  (if-let* ((standard (get var 'standard-value)))
      (eval (car standard) t)
    (default-value var)))

(defvar claude-settings--defaults nil
  "Defaults of plain defvars, kept before the first change: (VARIABLE . VALUE).")

(defun claude-settings--default-of (var)
  (if (get var 'standard-value)
      (claude-settings--default var)
    (alist-get var claude-settings--defaults (default-value var))))

;;;; Applying

(defun claude-settings--redraw ()
  "Redraw every widgetry widget outside the settings scene, and the board."
  (let ((page (get-buffer (neomoon-stage-buffer-name claude-settings-scene))))
    (dolist (buffer (buffer-list))
      (unless (eq buffer page)
        (with-current-buffer buffer
          (dolist (overlay (overlays-in (point-min) (point-max)))
            (when-let* ((widget (overlay-get overlay 'widgetry)))
              (ignore-errors (widgetry-redraw widget))))))))
  (when (fboundp 'claude-board--refresh)
    (when-let* ((board (get-buffer "*claude-board*")))
      (claude-board--refresh board))))

(defvar claude-settings--pending nil
  "Variables changed since the last save.")

(defun claude-settings-set (var value)
  "Set VAR to VALUE now, redraw, and save it (a slider drag saves once, when idle)."
  (unless (or (get var 'standard-value) (assq var claude-settings--defaults))
    (push (cons var (default-value var)) claude-settings--defaults))
  (set-default var value)
  (claude-settings--redraw)
  (cl-pushnew var claude-settings--pending)
  (neomoon-sched-cancel 'settings-save)
  (neomoon-sched-after-idle 0.5 #'claude-settings--flush 'settings-save))

(defun claude-settings--store (var alist)
  "ALIST with VAR saved, or dropped when it is back at its default."
  (let ((alist (assq-delete-all var (copy-alist alist))))
    (if (equal (default-value var) (claude-settings--default-of var))
        alist
      (append alist (list (cons var (default-value var)))))))

(defun claude-settings--flush ()
  "Save every pending variable in one write."
  (neomoon-sched-cancel 'settings-save)
  (when claude-settings--pending
    (let ((alist (seq-remove (lambda (cell) (memq (car-safe cell) claude-settings-retired))
                             (claude-settings--saved))))
      (dolist (var (reverse claude-settings--pending))
        (setq alist (claude-settings--store var alist)))
      (setq claude-settings--pending nil)
      (claude-settings--write alist)))
  (claude-settings-refresh))

(add-hook 'kill-emacs-hook #'claude-settings--flush)

;;;; The scene

(defconst claude-settings-labels '((active . "while active"))
  "Choice symbols shown under another name than their own.")

(defun claude-settings--label (choice)
  (cond ((null choice) "none") ((stringp choice) choice)
        (t (or (alist-get choice claude-settings-labels) (symbol-name choice)))))

(defun claude-settings--choices (props)
  "The :choices of PROPS; a function symbol there is called (the apps' names)."
  (let ((choices (plist-get props :choices)))
    (if (and choices (symbolp choices) (fboundp choices)) (funcall choices) choices)))

(defun claude-settings--shown (var kind props)
  "The value of VAR as its scene node holds it: strings for symbols, a number, a
boolean or a list."
  (let ((value (default-value var)))
    (pcase kind
      ('choice (claude-settings--label value))
      ('set (mapcar #'symbol-name (seq-filter (lambda (c) (memq c (ensure-list value)))
                                              (claude-settings--choices props))))
      ('distance (or value 0))
      ('boolean (if value t :false))
      (_ value))))

(defun claude-settings--from-node (_var kind props value)
  "VALUE, as a scene control reports it, turned back into the Lisp value of VAR."
  (let ((choices (claude-settings--choices props)))
    (pcase kind
      ('choice (seq-find (lambda (c) (equal (claude-settings--label c) value)) choices))
      ('set (seq-filter (lambda (c) (member (symbol-name c) (ensure-list value))) choices))
      ('boolean (and value (not (eq value :false))))
      ((or 'integer 'distance)
       (let ((n (round value))) (if (and (eq kind 'distance) (zerop n)) nil n)))
      (_ value))))

(defun claude-settings--control (var kind props)
  "The scene node of the control of VAR, and its action."
  (let ((id (format "set-%s" var)))
    (puthash id (lambda (value) (claude-settings-set var (claude-settings--from-node var kind props value)))
             neomoon-stage-actions)
    `((type . "widget") (id . ,id)
      (kind . ,(pcase kind ('boolean "toggle") ('choice "selector") ('set "chips") (_ "slider")))
      (label . ,(symbol-name var)) (value . ,(claude-settings--shown var kind props))
      ,@(when (memq kind '(choice set))
          `((choices . ,(mapcar (lambda (c) (if (eq kind 'choice) (claude-settings--label c) (symbol-name c)))
                                (claude-settings--choices props)))))
      ,@(when (memq kind '(number integer distance))
          `((min . ,(plist-get props :min)) (max . ,(plist-get props :max))
            ,@(when (plist-get props :step) `((step . ,(plist-get props :step))))
            ,@(when (memq kind '(integer distance)) '((decimals . 0))))))))

(defun claude-settings--row (row)
  "The nodes of the settings ROW: its name, control and reset on one line, then its
description."
  (pcase-let* ((`(,var ,kind ,doc . ,props) row)
               (reset (format "reset-%s" var)))
    (puthash reset (lambda ()
                     (claude-settings-set var (claude-settings--default-of var))
                     (claude-settings-refresh))
             neomoon-stage-actions)
    `(((type . "row")
       (children . (((type . "text") (face . "accent") (text . ,(symbol-name var)))
                    ,(claude-settings--control var kind props)
                    ((type . "widget") (kind . "button") (id . ,reset) (label . "reset") (tag . " ↺ ")))))
      ((type . "text") (face . "dim") (text . ,(concat "  " (if (functionp doc) (funcall doc) doc)))))))

(defun claude-settings-scene ()
  "The settings scene tree: a heading per group, its rows under it."
  `((type . "col")
    (children
     ((type . "text") (face . "title") (text . "Settings"))
     ((type . "text") (face . "dim")
      (text . ,(format "Every control applies at once; ↺ restores a row's default. Kept in %s."
                       (abbreviate-file-name claude-settings-file))))
     ,@(unless (bound-and-true-p claude-bus-transport) ; the desktop Neomoon, not a remote one
         (puthash "pair-phone" #'claude-pair-phone neomoon-stage-actions)
         '(((type . "widget") (kind . "button") (id . "pair-phone") (label . "Pair phone"))))
     ,@(mapcan (pcase-lambda (`(,heading . ,rows))
                 (let ((rows (seq-filter (lambda (row) (boundp (car row))) rows))
                       (folded (and (equal heading claude-settings-collapsed)
                                    (not claude-settings--open))))
                   (when rows
                     `(((type . "text") (text . ""))
                       ,(if (not (equal heading claude-settings-collapsed))
                            `((type . "text") (face . "title") (text . ,heading))
                          (puthash "fold" #'claude-settings-toggle-advanced neomoon-stage-actions)
                          `((type . "widget") (kind . "button") (id . "fold") (confirm . "hold")
                            (label . ,(format "%s %s" (neomoon-fold-glyph (not folded)) heading))))
                       ,@(unless folded (mapcan #'claude-settings--row rows))))))
               claude-settings-groups))))

(defun claude-settings-toggle-advanced ()
  "Open or fold the group named by `claude-settings-collapsed'."
  (interactive)
  (setq claude-settings--open (not claude-settings--open))
  (claude-settings-refresh))

(defun claude-settings-refresh ()
  "Draw the scene again from the current values, when it is open and changed."
  (when-let* ((open (gethash claude-settings-scene neomoon-stage-scenes)))
    (let ((root (claude-settings-scene)))
      (unless (equal root (neomoon-stage-scene-root open))
        (neomoon-stage-show "cal" claude-settings-scene "Settings" root "system")))))

;;;###autoload
(defun claude-settings ()
  "Show the settings scene on the Stage; return its buffer."
  (interactive)
  (neomoon-stage-show "cal" claude-settings-scene "Settings" (claude-settings-scene) "system")
  (neomoon-stage-display claude-settings-scene)
  (get-buffer (neomoon-stage-buffer-name claude-settings-scene)))

(provide 'claude-settings)
;;; claude-settings.el ends here
