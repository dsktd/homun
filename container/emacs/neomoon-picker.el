;;; neomoon-picker.el --- A view picker per window, at the left of its header line -*- lexical-binding: t -*-

;; With `neomoon-view-picker' on, each desktop region window has a small view icon
;; at the left of its header line (`neomoon-picker-header'); the rest of that line
;; is the buffer's own header, as text.  A mouse-1 on the icon, or SPC w e, opens a
;; popup at the mouse pointer listing every view: Talk and Bench
;; (`neomoon-layout-narrow-views'), the stage's tools (`neomoon-stage-tool-specs'),
;; its scenes and pages, and the other buffers it showed.  Picking one shows it in
;; that window, which keeps the view's name in its `neomoon-view' parameter: a
;; persistent one, so the saved layout restores it after a restart.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'neomoon-layout)
(require 'neomoon-stage-store)
(require 'neomoon-button)
(require 'neomoon-popup)

(defvar neomoon-dock--extras)
(declare-function claude-transcript-buffer-p "claude-transcript")

(defconst neomoon-picker-icons
  '(("Talk" . "💬") ("Bench" . "📋") ("work" . "🛠") ("activity" . "📈")
    ("agenda" . "📅") ("tree" . "🌳") ("todos" . "☑") ("questions" . "❓")
    ("live" . "📡"))
  "The icon of each view by name; a scene or page has 🎬, another buffer 📄.")

(defun neomoon-picker--displayed (fn)
  "The buffer FN shows (it selects its window), the windows left as they were."
  (save-window-excursion (funcall fn) (window-buffer (selected-window))))

(defun neomoon-picker--entries ()
  "Every view as (NAME ICON BUFFER-FUNCTION PEEK GROUP)."
  (let ((narrow (lambda (name label peek)
                  (list label (cdr (assoc label neomoon-picker-icons))
                        (lambda () (neomoon-picker--displayed
                                    (cdr (assoc name neomoon-layout-narrow-views))))
                        peek "Views"))))
    (append
     (list (funcall narrow "Transcript" "Talk"
                    (lambda (b) (and (fboundp 'claude-transcript-buffer-p)
                                     (with-current-buffer b (claude-transcript-buffer-p)))))
           (funcall narrow "Board" "Bench" (lambda (b) (equal (buffer-name b) "*claude-board*"))))
     (mapcar (pcase-lambda (`(,_ ,label ,peek ,open))
               (list label (cdr (assoc label neomoon-picker-icons)) open
                     (lambda (b) (eq b (funcall peek))) "Views"))
             (neomoon-stage-tool-specs))
     ;; Apps' views: each hook returns one entry of this form
     (neomoon-apps-collect 'picker-views)
     (mapcar (lambda (b) (list (neomoon-stage-label-of b) "🎬" (lambda () b) (lambda (x) (eq x b)) "Scenes"))
             (neomoon-stage-tab-buffers))
     (mapcar (lambda (b) (list (buffer-name b) "📄" (lambda () b) (lambda (x) (eq x b)) "Buffers"))
             (seq-filter #'buffer-live-p (bound-and-true-p neomoon-dock--extras))))))

(defun neomoon-picker--current (window &optional entries)
  "The entry WINDOW shows, or nil."
  (let ((buffer (window-buffer window)))
    (seq-find (lambda (e) (ignore-errors (funcall (nth 3 e) buffer)))
              (or entries (neomoon-picker--entries)))))

(defun neomoon-picker--current-cached (window)
  "`neomoon-picker--current' of WINDOW, kept while its buffer and buffer list stay."
  (let ((key (cons (window-buffer window) (buffer-list))) (hit (window-parameter window 'neomoon-picker-memo)))
    (cdr (if (equal (car hit) key) hit
           (set-window-parameter window 'neomoon-picker-memo
                                 (cons key (neomoon-picker--current window)))))))

(defun neomoon-picker--icon-map ()
  (let ((map (make-sparse-keymap)))
    (define-key map [header-line mouse-1] #'neomoon-picker-click)
    ;; The press is ours: the global `mouse-drag-header-line' would drag the window's top edge
    (define-key map [header-line down-mouse-1] #'ignore)
    (widgetry-click-bind map)))

(defconst neomoon-picker--rest-map
  (let ((map (make-sparse-keymap)))
    (dolist (key '(down-mouse-1 mouse-1 drag-mouse-1))
      (define-key map (vector 'header-line key) #'ignore))
    map)
  "On the header's text: a press there resizes nothing.")

(defun neomoon-picker-header ()
  "The header line of a region window: its view icon, then the buffer's own
header (else the view's name) as plain text."
  (let* ((window (selected-window))
         (current (neomoon-picker--current-cached window))
         (own (buffer-local-value 'header-line-format (window-buffer window)))
         (rest (if own (format-mode-line own nil window (window-buffer window))
                 (if current (car current) (buffer-name (window-buffer window))))))
    (concat (propertize (format " %s▾ " (or (nth 1 current) "▦"))
                        'keymap (neomoon-picker--icon-map) 'mouse-face 'highlight
                        'help-echo "Change this window's view" 'neomoon-picker t)
            " " (propertize (string-replace "%" "%%" rest) 'keymap neomoon-picker--rest-map))))

(defun neomoon-picker-choose (window entry)
  "Show the view ENTRY in WINDOW and remember it there."
  (let ((buffer (funcall (nth 2 entry))))
    (when (buffer-live-p buffer)
      (neomoon-layout-show buffer window)
      (set-window-parameter window 'neomoon-view (car entry))
      (neomoon-layout--save))))

;;;; The popup

(defvar neomoon-picker-popup-function #'neomoon-picker--popup
  "Function of WINDOW and the entries that offers them; tests replace it.")

(defvar vertico-posframe-poshandler)
(defvar vertico-posframe-parameters)
(declare-function vertico-posframe-mode "vertico-posframe")

(defun neomoon-picker--poshandler (info)
  "The pixel position of the popup (a posframe INFO plist): the mouse pointer,
else the top left of the parent frame."
  (let ((pos (mouse-pixel-position)))
    (if (and (eq (car pos) (plist-get info :parent-frame)) (numberp (cadr pos)))
        (cons (cadr pos) (cddr pos))
      (cons 0 0))))

(defun neomoon-picker--candidates (entries)
  "ENTRIES as (CANDIDATE . ENTRY), the candidate being the icon and the name."
  (mapcar (lambda (e) (cons (format "%s %s" (or (nth 1 e) "▦") (car e)) e)) entries))

(defun neomoon-picker--popup (window entries)
  "Read a view with `completing-read' in a child frame at the mouse pointer
\(vertico-posframe, one candidate per row, orderless), with no window split;
without that package or a graphic display, in the minibuffer."
  (let* ((table (neomoon-picker--candidates entries))
         (names (mapcar #'car table))
         (current (neomoon-picker--current window entries))
         (posframe (and (display-graphic-p) (require 'vertico-posframe nil t)))
         (was (bound-and-true-p vertico-posframe-mode))
         (vertico-posframe-poshandler #'neomoon-picker--poshandler)
         (vertico-posframe-parameters
          (append (neomoon-popup-parameters) (bound-and-true-p vertico-posframe-parameters)))
         (completion-styles '(orderless basic))
         (pick (unwind-protect
                   (progn
                     (when (and posframe (not was)) (vertico-posframe-mode 1))
                     (completing-read
                      "View: "
                      (lambda (string pred action)
                        (if (eq action 'metadata)
                            '(metadata (display-sort-function . identity)
                                       (category . neomoon-view))
                          (complete-with-action action names string pred)))
                      nil t nil nil (car (rassq current table))))
                 (when (and posframe (not was)) (vertico-posframe-mode -1)))))
    (when-let* ((e (cdr (assoc pick table)))) (neomoon-picker-choose window e))))

;;;###autoload
(defun neomoon-picker (&optional window)
  "Offer every view for WINDOW (default: the selected one); the pick shows there."
  (interactive)
  (let ((window (or window (selected-window))))
    (funcall neomoon-picker-popup-function window (neomoon-picker--entries))))

(defun neomoon-picker-click (event)
  "Open the view picker of the window whose icon EVENT hit."
  (interactive "e")
  (let ((window (posn-window (event-start event))))
    (when (window-live-p window) (neomoon-picker window))))

;;;; Restore

(defun neomoon-picker-restore (&optional frame)
  "Show again in each region and area window of FRAME the view it remembers, when
its buffer did not come back with the saved layout."
  (dolist (window (neomoon-layout--marked frame))
    (when-let* ((name (window-parameter window 'neomoon-view))
                (entries (neomoon-picker--entries))
                ;; a layout saved before the renames remembers the old names
                (entry (assoc (alist-get name '(("Board" . "Bench") ("Backlog" . "Next") ("Queues" . "Yours"))
                                         name nil #'equal)
                              entries))
                ((not (eq entry (neomoon-picker--current window entries)))))
      (ignore-errors (neomoon-picker-choose window entry)))))

(provide 'neomoon-picker)
;;; neomoon-picker.el ends here
