;;; homun-report-menu.el --- Lab: report a Neomoon issue from the right-click menu -*- lexical-binding: t -*-

;; An experiment, off until `homun-report-menu-mode' is turned on.  In a Neomoon buffer, a
;; right-click opens `context-menu-mode's menu with three Neomoon entries added through
;; `context-menu-functions' (the buffer's own entries stay):
;;
;;   Report an issue here...   one line from the minibuffer, prefilled "<buffer>: <text at point>"
;;   Fix it now (hotfix)       the same, flagged so the manager spawns homun:hotfix at once
;;   Copy context              the captured context as JSON, to the kill ring
;;
;; The context is captured at the click, not at point: buffer and mode, the line and about 80
;; characters around, the text properties and faces with resolved colours and their contrast
;; ratio, the layout slot, the last 5 Neomoon errors, the live rev, the editor flavour, a time.
;; A report is written to ~/claude/.services/reports/<stamp>.json and sent to the manager as the
;; bus alarm `cal-report' with the JSON {text, hotfix, context}, through `claude-bus-send' (the
;; user's own part of the bus, which only Neomoon writes).
;;
;; Load it, then turn it on:
;;   (load "<homun>/container/experiments/report-menu/homun-report-menu.el")
;;   M-x homun-report-menu-mode
;;
;; Neomacs: the menu stays the default popup.  Neomacs draws `x-popup-menu' from its own display
;; protocol (popup_placement.rs), with no child-frame path that the Elisp side could give the open
;; animation to, so the minibuffer asks for the line there as well.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'json)

(declare-function claude-bus-send "claude-bus")
(declare-function claude-errwatch-list "claude-errwatch")
(declare-function neomoon-layout-region "neomoon-layout")

(defgroup homun-report-menu nil "Report a Neomoon issue from the context menu (a lab)."
  :group 'tools)

(defcustom homun-report-menu-dir (expand-file-name "~/claude/.services/reports")
  "Directory the reports are written to, one JSON file each."
  :type 'directory :group 'homun-report-menu)

(defcustom homun-report-menu-live-file (expand-file-name "~/claude/.services/host/live.json")
  "The host's live.json, whose `rev' is the Neomoon revision it runs."
  :type 'file :group 'homun-report-menu)

(defcustom homun-report-menu-buffer-regexp "\\`\\*?\\(homun\\|claude\\)"
  "Buffers (besides those with a layout region) that get the Neomoon entries."
  :type 'regexp :group 'homun-report-menu)

(defcustom homun-report-menu-around 80
  "Characters of the buffer kept on each side of the click."
  :type 'integer :group 'homun-report-menu)

(defvar homun-report-menu--click nil "The event of the last menu, for its commands.")
(defvar homun-report-menu--enabled-menu nil "Non-nil when this mode turned on `context-menu-mode'.")

;;;; Capture

(defun homun-report-menu--luminance (color)
  "Relative luminance (0 to 1) of COLOR, or nil when it has no value."
  (when-let* ((v (and (stringp color) (ignore-errors (color-values color)))))
    (let ((c (mapcar (lambda (x) (let ((s (/ x 65535.0)))
                                   (if (<= s 0.03928) (/ s 12.92) (expt (/ (+ s 0.055) 1.055) 2.4))))
                     v)))
      (+ (* 0.2126 (nth 0 c)) (* 0.7152 (nth 1 c)) (* 0.0722 (nth 2 c))))))

(defun homun-report-menu-contrast (fg bg)
  "WCAG contrast ratio of the colours FG and BG (1 to 21, 2 places), or nil."
  (when-let* ((a (homun-report-menu--luminance fg)) (b (homun-report-menu--luminance bg)))
    (/ (round (* 100 (/ (+ (max a b) 0.05) (+ (min a b) 0.05)))) 100.0)))

(defun homun-report-menu--faces (pos)
  "The face symbols at POS, text properties and overlays alike."
  (let ((f (get-char-property pos 'face)))
    (seq-filter #'facep (flatten-tree (if (and (consp f) (keywordp (car f))) nil f)))))

(defun homun-report-menu--attr (faces attr)
  "First set ATTR in FACES, inheritance followed, else that of `default'."
  (let ((v (seq-find (lambda (x) (and (stringp x) (not (string-prefix-p "unspecified" x))))
                     (mapcar (lambda (f) (face-attribute f attr nil t)) faces))))
    (or v (let ((d (face-attribute 'default attr nil t))) (and (stringp d) d)))))

(defun homun-report-menu--trim (value)
  "VALUE as a string of at most 200 characters."
  (truncate-string-to-width (format "%S" value) 200 nil nil "..."))

(defun homun-report-menu--props (pos)
  "The text properties at POS as an alist of name and printed value."
  (let (out)
    (cl-loop for (k v) on (text-properties-at pos) by #'cddr
             do (push (cons (intern (symbol-name k)) (homun-report-menu--trim v)) out))
    (nreverse out)))

(defun homun-report-menu--errors ()
  "The last 5 Neomoon errors, a vector of alists."
  (vconcat
   (when (fboundp 'claude-errwatch-list)
     (mapcar (lambda (r) (mapcar (lambda (k) (cons k (or (alist-get k r) :null)))
                                 '(source message count last)))
             (seq-take (append (ignore-errors (claude-errwatch-list 5)) nil) 5)))))

(defun homun-report-menu--rev ()
  "The Neomoon live rev from live.json, or nil."
  (when (file-readable-p homun-report-menu-live-file)
    (ignore-errors
      (with-temp-buffer
        (insert-file-contents homun-report-menu-live-file)
        (alist-get 'rev (json-parse-buffer :object-type 'alist :null-object nil))))))

(defun homun-report-menu-flavour ()
  "\"neomacs\" or \"gnu\"."
  (if (fboundp 'neomacs-surface-create) "neomacs" "gnu"))

(defun homun-report-menu--slot (buffer window)
  "The layout slot of BUFFER, shown in WINDOW, or nil."
  (or (and (window-live-p window) (window-parameter window 'homun-region))
      (and (fboundp 'neomoon-layout-region) (ignore-errors (neomoon-layout-region buffer)))))

(defun homun-report-menu--click-point (event)
  "(WINDOW . POS) of the mouse EVENT, else the selected window and point."
  (let* ((posn (and (eventp event) (ignore-errors (event-start event))))
         (win (and posn (window-live-p (posn-window posn)) (posn-window posn)))
         (pos (and win (posn-point posn))))
    (if (and win (integerp pos))
        (cons win pos)
      (cons (selected-window) (point)))))

(defun homun-report-menu-capture (&optional event)
  "The context at the click EVENT (point when nil), for `json-serialize'."
  (let* ((wp (homun-report-menu--click-point event)) (win (car wp))
         (buf (window-buffer win)))
    (with-current-buffer buf
      (let* ((pos (max (point-min) (min (cdr wp) (point-max))))
             (faces (homun-report-menu--faces pos))
             (fg (homun-report-menu--attr faces :foreground))
             (bg (homun-report-menu--attr faces :background))
             (slot (homun-report-menu--slot buf win)))
        `((buffer . ,(buffer-name)) (mode . ,(symbol-name major-mode))
          (line . ,(save-excursion
                     (goto-char pos)
                     (buffer-substring-no-properties (line-beginning-position) (line-end-position))))
          (around . ,(buffer-substring-no-properties
                      (max (point-min) (- pos homun-report-menu-around))
                      (min (point-max) (+ pos homun-report-menu-around))))
          (position . ,pos)
          (properties . ,(homun-report-menu--props pos))
          (faces . ,(vconcat (mapcar #'symbol-name faces)))
          (foreground . ,(or fg :null)) (background . ,(or bg :null))
          (contrast . ,(or (homun-report-menu-contrast fg bg) :null))
          (slot . ,(if slot (format "%s" slot) :null))
          (errors . ,(homun-report-menu--errors))
          (rev . ,(or (homun-report-menu--rev) :null))
          (flavour . ,(homun-report-menu-flavour))
          (time . ,(format-time-string "%FT%T%z")))))))

;;;; Report

(defun homun-report-menu-payload (text hotfix context)
  "The `cal-report' payload as JSON: TEXT, boolean HOTFIX and CONTEXT."
  (json-serialize `((text . ,text) (hotfix . ,(if hotfix t :false)) (context . ,context))))

(defun homun-report-menu--guess (context)
  "The prefilled line for CONTEXT: \"<buffer>: <text at point>\"."
  (format "%s: %s" (alist-get 'buffer context)
          (truncate-string-to-width (string-trim (or (alist-get 'line context) "")) 60)))

(defun homun-report-menu-submit (text hotfix context)
  "Write the report and send it to the manager as `cal-report'; return the file."
  (let* ((json (homun-report-menu-payload text hotfix context))
         (file (expand-file-name (format-time-string "%Y%m%dT%H%M%S.json") homun-report-menu-dir))
         (coding-system-for-write 'utf-8-unix))
    (make-directory homun-report-menu-dir t)
    (write-region json nil file nil 'silent)
    (claude-bus-send "manager" "cal-report" json)
    file))

(defun homun-report-menu--ask (hotfix)
  "Ask for the line, then submit the report for the last click, flagged HOTFIX."
  (let* ((context (homun-report-menu-capture homun-report-menu--click))
         (text (string-trim (read-string (if hotfix "Fix now: " "Report: ")
                                         (homun-report-menu--guess context)))))
    (if (string-empty-p text)
        (message "Nothing to report")
      (homun-report-menu-submit text hotfix context)
      (message "Sent to the manager%s" (if hotfix " (hotfix)" "")))))

(defun homun-report-menu-report ()
  "Report an issue at the last right-click."
  (interactive) (homun-report-menu--ask nil))

(defun homun-report-menu-hotfix ()
  "Report an issue at the last right-click and ask the manager to hotfix it now."
  (interactive) (homun-report-menu--ask t))

(defun homun-report-menu-copy ()
  "Copy the context of the last right-click, as JSON, to the kill ring."
  (interactive)
  (kill-new (json-serialize (homun-report-menu-capture homun-report-menu--click)))
  (message "Context copied"))

;;;; Menu

(defun homun-report-menu--cockpit-p ()
  "Non-nil in a Neomoon buffer."
  (or (string-match-p homun-report-menu-buffer-regexp (buffer-name))
      (and (fboundp 'neomoon-layout-region) (ignore-errors (neomoon-layout-region (current-buffer))))))

(defun homun-report-menu-add (menu click)
  "A `context-menu-functions' entry: add the Neomoon items to MENU for CLICK."
  (when (homun-report-menu--cockpit-p)
    (setq homun-report-menu--click click)
    (define-key-after menu [homun-report-separator] menu-bar-separator)
    (define-key-after menu [homun-report-issue]
      '(menu-item "Report an issue here..." homun-report-menu-report))
    (define-key-after menu [homun-report-hotfix]
      '(menu-item "Fix it now (hotfix)" homun-report-menu-hotfix))
    (define-key-after menu [homun-report-copy]
      '(menu-item "Copy context" homun-report-menu-copy)))
  menu)

;;;###autoload
(define-minor-mode homun-report-menu-mode
  "Add report entries to the right-click menu in Neomoon buffers (a lab)."
  :global t :group 'homun-report-menu
  (if homun-report-menu-mode
      (progn
        (setq homun-report-menu--enabled-menu (not context-menu-mode))
        (add-hook 'context-menu-functions #'homun-report-menu-add 90)
        (context-menu-mode 1))
    (remove-hook 'context-menu-functions #'homun-report-menu-add)
    (when homun-report-menu--enabled-menu (context-menu-mode -1))
    (setq homun-report-menu--enabled-menu nil)))

(provide 'homun-report-menu)
;;; homun-report-menu.el ends here
