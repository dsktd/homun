;;; homun-presets.el --- Lab: presets as frame tabs, Blender style -*- lexical-binding: t -*-

;; An experiment, off until `homun-presets-mode' is turned on; nothing here changes the default
;; layout.  A preset is a named window arrangement, shown as a tab along the top of the frame
;; (`tab-bar-mode', drawn by `tab-bar-format' from the presets, not Emacs's own tabs).  The
;; built-in ones: Talk (the flanks layout: board | transcript and compose | activity) and Work
;; (the Work page | trains | agent activity).  Both are built by neomoon-layout and the flanks lab
;; and carry the dock above their right-hand window.  `homun-preset-save' keeps the arrangement
;; on screen as a new preset, in `homun-presets-file' as window state (shapes and buffer names).
;; Switching (a click, C-1 .. C-9, SPC TAB n) keeps the window state of the preset left and
;; puts back that of the one chosen.  Only the wide shape has presets: the phone and the
;; narrow shapes ignore them.  Turning the mode off removes the tab bar and brings back the
;; layout that was there.
;;
;;   (load "<homun>/container/experiments/ws-tabs/homun-presets.el")
;;   M-x homun-presets-mode

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'tab-bar)
(require 'transient)
(require 'neomoon-layout)
(require 'neomoon-data)
(load (expand-file-name "../flanks/homun-flanks" (file-name-directory (or load-file-name buffer-file-name)))
      nil t)

(declare-function neomoon-dock-show "neomoon-dock")
(declare-function neomoon-work-page "neomoon-work")
(declare-function homun-trains-read "homun-trains")
(declare-function homun-trains-print "homun-trains")
(defvar neomoon-layout-phone)
(defvar neomoon-layout-flanks-mode)
(declare-function neomoon-layout-flanks-mode "homun-flanks")

(defgroup homun-presets nil "Presets as frame tabs (a lab)." :group 'neomoon-layout)

(defcustom homun-presets-file (neomoon-service-file "emacs/homun-presets.eld")
  "Where the presets you saved are kept: ((NAME . WINDOW-STATE) ...)."
  :type 'file :group 'homun-presets)

(defvar homun-presets-mode)

(defvar homun-presets--saved nil "The presets you saved: ((NAME . STATE) ...), oldest first.")
(defvar homun-presets--states nil "Per preset left once, its window state: ((NAME . STATE) ...).")
(defvar homun-presets--current nil "The name of the preset on screen.")
(defvar homun-presets--before nil "What the tab bar and the flanks were before the mode.")

;;;; The built-in presets

(defun homun-presets--trains-buffer ()
  "The `*homun: trains*' buffer, the trains of the schedule printed."
  (require 'homun-trains)
  (with-current-buffer (get-buffer-create "*homun: trains*")
    (let ((inhibit-read-only t))
      (unless (derived-mode-p 'special-mode) (special-mode))
      (erase-buffer)
      (let ((trains (homun-trains-read)))
        (if trains (homun-trains-print trains) (insert "No trains scheduled.\n"))))
    (current-buffer)))

(defun homun-presets--fill-talk ()
  "Fill the regions as the cockpit does."
  (neomoon-layout--fill))

(defun homun-presets--fill-work ()
  "Work page on the left, trains in the middle, agent activity on the right."
  (require 'neomoon-work)
  (neomoon-layout--fill '(stage dock compose))
  (when-let* ((window (neomoon-layout-window 'board)))
    (neomoon-layout-show (neomoon-work-page) window))
  (when-let* ((window (neomoon-layout-window 'transcript)))
    (neomoon-layout-show (homun-presets--trains-buffer) window)))

(defconst homun-presets-builtin
  '(("Talk" . homun-presets--fill-talk) ("Work" . homun-presets--fill-work))
  "The built-in presets: (NAME . FILL-FUNCTION).")

(defun homun-presets-names ()
  "The preset names in tab order: the built-in ones, then the saved."
  (append (mapcar #'car homun-presets-builtin) (mapcar #'car homun-presets--saved)))

(defun homun-presets--dock ()
  "Give the right flank a one-line dock above its stage, when it has none."
  (when-let* (((not (neomoon-layout-window 'dock)))
              (stage (neomoon-layout-window 'stage))
              ;; Emacs refuses to split a side window unless its parameters are ignored
              (dock (let ((ignore-window-parameters t)) (cdar (neomoon-layout--dock stage)))))
    (neomoon-layout--mark dock 'dock 'wide)
    (set-window-buffer dock (neomoon-layout--placeholder))
    dock))

(defun homun-presets--build (fill)
  "Build the flanked layout with its dock and fill it with FILL."
  (let ((neomoon-layout--busy t) (display-buffer-overriding-action nil))
    (neomoon-layout--install)
    (neomoon-layout--build)
    (homun-presets--dock)
    (condition-case err (funcall fill)
      (error (message "Preset: not filled: %s" (error-message-string err)))))
  (when (and (featurep 'neomoon-dock) (neomoon-layout-window 'dock))
    (ignore-errors (neomoon-dock-show))))

(defun homun-presets--put (state)
  "Put window STATE over the frame, locked and with its dock row drawn."
  (let ((neomoon-layout--busy t) (ignore-window-parameters t))
    (neomoon-layout--state-put state)
    (dolist (r (neomoon-layout--windows)) (neomoon-layout--lock-window (cdr r))))
  (when (and (featurep 'neomoon-dock) (neomoon-layout-window 'dock))
    (ignore-errors (neomoon-dock-show))))

(defun homun-presets--capture ()
  "The window state of the frame."
  (window-state-get (frame-root-window) t))

;;;; Switching

(defun homun-presets-active-p (&optional frame)
  "Non-nil when presets apply to FRAME: the mode is on, the shape the wide one."
  (and homun-presets-mode (not neomoon-layout-phone)
       (eq (neomoon-layout--shape frame) 'wide) t))

(defun homun-presets--state-of (name)
  "The state to put for NAME, nil when it has to be built."
  (or (cdr (assoc name homun-presets--states))
      (cdr (assoc name homun-presets--saved))))

;;;###autoload
(defun homun-preset-switch (name)
  "Show preset NAME; the one left keeps its window state for the way back."
  (interactive (list (completing-read "Preset: " (homun-presets-names) nil t)))
  (unless (member name (homun-presets-names)) (user-error "No preset %s" name))
  (cond
   ((not (homun-presets-active-p)) (message "Presets work in the wide layout only"))
   ((equal name homun-presets--current) nil)
   (t
    (when homun-presets--current
      (setf (alist-get homun-presets--current homun-presets--states nil nil #'equal)
            (homun-presets--capture)))
    (if-let* ((state (homun-presets--state-of name)))
        (homun-presets--put state)
      (homun-presets--build (cdr (assoc name homun-presets-builtin))))
    (setq homun-presets--current name)
    (when-let* ((window (or (neomoon-layout-window 'compose) (neomoon-layout-window 'transcript))))
      (select-window window))
    (force-mode-line-update t))))

(defun homun-preset-switch-nth (n)
  "Show the Nth preset (from 1)."
  (if-let* ((name (nth (1- n) (homun-presets-names))))
      (homun-preset-switch name)
    (message "No preset %d" n)))

;;;; Saving

(defun homun-presets--write ()
  "Write the saved presets to `homun-presets-file'."
  (neomoon-data-write-eld homun-presets-file homun-presets--saved))

(defun homun-presets--read ()
  "Read the presets from `homun-presets-file', dropping what is no preset."
  (setq homun-presets--saved
        (seq-filter (lambda (e) (and (consp e) (stringp (car e)) (consp (cdr e))))
                    (let ((data (neomoon-data-read-eld homun-presets-file)))
                      (and (listp data) data)))))

;;;###autoload
(defun homun-preset-save (name)
  "Save the arrangement on screen as preset NAME, a new tab kept across restarts."
  (interactive "sSave the arrangement as preset: ")
  (when (string-empty-p name) (user-error "A preset needs a name"))
  (when (assoc name homun-presets-builtin) (user-error "%s is a built-in preset" name))
  (unless (homun-presets-active-p) (user-error "Presets work in the wide layout only"))
  (setf (alist-get name homun-presets--saved nil nil #'equal) (homun-presets--capture))
  (setq homun-presets--states (assoc-delete-all name homun-presets--states))
  (homun-presets--write)
  (setq homun-presets--current name)
  (force-mode-line-update t)
  name)

(defun homun-preset-delete (name)
  "Forget the saved preset NAME."
  (interactive (list (completing-read "Delete preset: " (mapcar #'car homun-presets--saved) nil t)))
  (setq homun-presets--saved (assoc-delete-all name homun-presets--saved)
        homun-presets--states (assoc-delete-all name homun-presets--states))
  (homun-presets--write)
  (when (equal name homun-presets--current) (setq homun-presets--current nil))
  (force-mode-line-update t))

;;;; The tab bar

(defun homun-presets--tab (name n)
  "The tab-bar item of preset NAME, number N: the active one is bold with a bar."
  (let ((active (equal name homun-presets--current)))
    `(,(intern (format "homun-preset-%d" n)) menu-item
      ,(propertize (format (if active " ▎%d %s " "  %d %s ") n name)
                   'face (if active '(tab-bar-tab bold) 'tab-bar-tab-inactive))
      ,(lambda () (interactive) (homun-preset-switch name))
      :help ,(format "Preset %s (C-%d)" name n))))

(defun homun-presets--tab-bar ()
  "`tab-bar-format' function: one item per preset; none outside the wide layout."
  (when (homun-presets-active-p)
    (let ((n 0))
      (mapcar (lambda (name) (homun-presets--tab name (cl-incf n))) (homun-presets-names)))))

;;;; Keys

(defvar homun-presets-mode-map
  (let ((map (make-sparse-keymap)))
    (dotimes (i 9)
      (let ((n (1+ i)))
        (define-key map (kbd (format "C-%d" n))
                    (lambda () (interactive) (homun-preset-switch-nth n)))))
    map)
  "C-1 to C-9 show the preset of that number.")

(defmacro homun-presets--define-menu ()
  "Define `homun-presets-menu': the digits 1 to 9 and s."
  `(transient-define-prefix homun-presets-menu ()
     "Presets (SPC TAB): a number shows that preset, s saves the arrangement."
     ["Presets"
      ,@(mapcar (lambda (n)
                  `(,(number-to-string n) ,(format "Preset %d" n)
                    (lambda () (interactive) (homun-preset-switch-nth ,n))))
                (number-sequence 1 9))
      ("s" "Save this arrangement" homun-preset-save)]))
(homun-presets--define-menu)

(defun homun-presets--leader (on)
  "Add SPC TAB to the leader menu when ON, take it out again when not."
  (when (fboundp 'neomoon-leader)
    (ignore-errors
      (if on
          (transient-append-suffix 'neomoon-leader '(0 2 -1) '("TAB" "+preset" homun-presets-menu))
        (transient-remove-suffix 'neomoon-leader "TAB")))))

;;;; The mode

(defun homun-presets--enable ()
  "Switch on: the flanks, the tab bar, and the Talk preset."
  (homun-presets--read)
  (setq homun-presets--states nil
        homun-presets--before (list :tab-bar tab-bar-mode :format tab-bar-format
                                    :flanks neomoon-layout-flanks-mode))
  (unless neomoon-layout-flanks-mode (neomoon-layout-flanks-mode 1))
  (setq tab-bar-format '(homun-presets--tab-bar))
  (tab-bar-mode 1)
  (homun-presets--leader t)
  (when (and (neomoon-layout--windows) (not neomoon-layout-phone)
             (eq (neomoon-layout--pick nil (neomoon-layout--shape)) 'wide))
    (homun-presets--build #'homun-presets--fill-talk)
    (setq homun-presets--current "Talk")))

(defun homun-presets--disable ()
  "Switch off: the tab bar goes, the flanks go, the layout from before comes back."
  (homun-presets--leader nil)
  (let ((before homun-presets--before))
    (setq homun-presets--before nil homun-presets--current nil homun-presets--states nil)
    (unless (plist-get before :tab-bar) (tab-bar-mode -1))
    (setq tab-bar-format (plist-get before :format))
    (unless (plist-get before :flanks) (neomoon-layout-flanks-mode -1))))

;;;###autoload
(define-minor-mode homun-presets-mode
  "Frame tabs for presets: Talk, Work and the ones you save.
A lab: the wide layout only; turning it off brings back the layout before it."
  :global t :group 'homun-presets :keymap homun-presets-mode-map
  (if homun-presets-mode (homun-presets--enable) (homun-presets--disable)))

(provide 'homun-presets)
;;; homun-presets.el ends here
