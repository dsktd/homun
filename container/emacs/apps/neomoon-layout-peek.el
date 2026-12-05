;;; neomoon-layout-peek.el --- Peek at the other regions of a narrow layout, or pin them -*- lexical-binding: t -*-

;; SPC w o in a narrow or portrait layout (`neomoon-layout-peek'):
;; - a tap shows the wide arrangement squeezed into the frame until the next key or click,
;;   which puts the narrow one back, point and scroll kept (`window-state-get'/`window-state-put').
;;   The "until the next key" is `set-transient-map' with an on-exit restore.
;; - a second tap within `neomoon-layout-peek-double' seconds pins it: it stays until the next
;;   SPC w o, and the selected window's mode line says "pinned".
;; - Too small a frame for the minimum region sizes gets the wide arrangement in a child frame
;;   laid over the frame instead; the narrow windows are not touched at all.
;; Works with the layout lock on: the squeezed windows are locked like any region.
;; In another shape SPC w o is `neomoon-leader-maximize' as before.
;; While it shows, nothing is saved as the user's arrangement (`neomoon-layout--persist').

;;; Code:

(require 'homun-obsolete)
(require 'cl-lib)
(require 'subr-x)
(require 'neomoon-layout)

(declare-function neomoon-leader-maximize "neomoon-leader")

(defcustom neomoon-layout-peek-double 0.4
  "Seconds within which a second SPC w o pins the peek."
  :type 'number :group 'neomoon-layout)

(defcustom neomoon-layout-peek-min-columns 100
  "Columns a frame needs to hold the wide arrangement; less gets a child frame."
  :type 'integer :group 'neomoon-layout)

(defcustom neomoon-layout-peek-min-lines 24
  "Lines a frame needs to hold the wide arrangement; less gets a child frame."
  :type 'integer :group 'neomoon-layout)

(defvar neomoon-layout-peek--time nil "When the last peek began, for the double tap.")

(defvar neomoon-layout-peek--map-function #'neomoon-layout-peek--transient
  "Called with the restore function.
It arranges for that to run on the next key or click.")

(defun neomoon-layout-peek--now () (float-time))

(defun neomoon-layout-peek-pinned-p ()
  "Non-nil while the peek is pinned."
  (plist-get neomoon-layout--peek :pinned))

(defconst neomoon-layout-peek-mode-line
  '(:eval (cond ((neomoon-layout-peek-pinned-p) (propertize " pinned" 'face 'warning))
                (neomoon-layout--peek (propertize " peek" 'face 'shadow))))
  "Mode line segment: `pinned' while the peek is pinned.")

(put 'neomoon-layout-peek-mode-line 'risky-local-variable t)
(unless (member neomoon-layout-peek-mode-line mode-line-misc-info)
  (setq mode-line-misc-info (append mode-line-misc-info (list neomoon-layout-peek-mode-line))))

(defun neomoon-layout-peek--mode ()
  "How the peek shows.
`window' (squeezed into the frame) or `frame' (a child frame)."
  (if (and (>= (frame-width) neomoon-layout-peek-min-columns)
           (>= (frame-height) neomoon-layout-peek-min-lines))
      'window 'frame))

(defun neomoon-layout-peek--make-frame ()
  "A child frame over most of the selected frame."
  (let ((parent (selected-frame)))
    (make-frame `((parent-frame . ,parent) (minibuffer . nil) (undecorated . t)
                  (no-accept-focus . t) (no-other-frame . t)
                  (left . 0) (top . 0)
                  (width . ,(frame-width parent)) (height . ,(frame-height parent))))))

(defun neomoon-layout-peek--delete-frame (frame)
  (when (frame-live-p frame) (delete-frame frame)))

(defun neomoon-layout-peek--build-in (frame)
  "Build the wide arrangement in FRAME (or the selected one).
It shows the buffers of the narrow regions where they have one."
  (let* ((buffers (mapcar (lambda (r) (cons (car r) (window-buffer (cdr r))))
                          (neomoon-layout--windows)))
         (neomoon-layout--busy t)
         (neomoon-layout--force-shape 'wide)
         (neomoon-layout-phone nil)
         (display-buffer-overriding-action nil))
    (with-selected-frame (or frame (selected-frame))
      (neomoon-layout--build)
      (let (todo)
        (dolist (r (neomoon-layout--windows))
          (let ((buffer (cdr (assq (car r) buffers))))
            (if (and buffer (memq (car r) '(transcript compose))
                     (eq (neomoon-layout-region buffer) (car r)))
                (neomoon-layout-show buffer (cdr r))
              (push (car r) todo))))
        (neomoon-layout--fill todo)))))

(defun neomoon-layout-peek--show ()
  "Show the wide arrangement; remember how to go back in `neomoon-layout--peek'."
  (let ((state (window-state-get (frame-root-window) t))
        (mode (neomoon-layout-peek--mode)))
    (if (eq mode 'frame)
        (let ((child (neomoon-layout-peek--make-frame)))
          (setq neomoon-layout--peek (list :child child))
          (neomoon-layout-peek--build-in child))
      (setq neomoon-layout--peek (list :state state))
      (condition-case err
          (neomoon-layout-peek--build-in nil)
        (error (neomoon-layout-peek-restore)
               (signal (car err) (cdr err)))))))

(defun neomoon-layout-peek-restore ()
  "End the peek: the narrow arrangement back, point and scroll as they were."
  (interactive)
  (when-let* ((peek neomoon-layout--peek))
    (let ((neomoon-layout--busy t) (ignore-window-parameters t))
      (setq neomoon-layout--peek nil)
      (if-let* ((child (plist-get peek :child)))
          (neomoon-layout-peek--delete-frame child)
        (neomoon-layout--state-put (plist-get peek :state))
        (dolist (r (neomoon-layout--windows)) (neomoon-layout--lock-window (cdr r)))))
    (force-mode-line-update t)))

(defun neomoon-layout-peek--transient (on-exit)
  "Run ON-EXIT at the next key or click, which then does what it does."
  (set-transient-map (make-sparse-keymap) nil on-exit))

;;;###autoload
(defun neomoon-layout-peek ()
  "Peek at the other regions of a narrow or portrait layout; see the file.
A tap shows them until the next key or click; a second tap within
`neomoon-layout-peek-double' seconds pins them until the next call.  In another
layout this is `neomoon-leader-maximize'."
  (interactive)
  (cond (neomoon-layout--peek
         (setq neomoon-layout-peek--time nil)
         (neomoon-layout-peek-restore))
        ((not (memq (neomoon-layout--shape) '(narrow portrait)))
         (neomoon-leader-maximize))
        (t
         (let* ((now (neomoon-layout-peek--now))
                (double (and neomoon-layout-peek--time
                             (< (- now neomoon-layout-peek--time) neomoon-layout-peek-double))))
           (setq neomoon-layout-peek--time now)
           (neomoon-layout-peek--show)
           (if double
               (setq neomoon-layout--peek (plist-put neomoon-layout--peek :pinned t))
             (funcall neomoon-layout-peek--map-function #'neomoon-layout-peek-restore))
           (force-mode-line-update t)))))

(provide 'neomoon-layout-peek)
;;; neomoon-layout-peek.el ends here
