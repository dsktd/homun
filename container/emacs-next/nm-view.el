;;; nm-view.el --- The render core: keyed nodes, drawn when their paths change -*- lexical-binding: t -*-

;; A view is a pure function from state paths to keyed nodes (P1, P9):
;;
;;   (nm-defview NAME :reads PATHS :nodes FN :draw FN :keys MAP :args FN)
;;
;; PATHS (or a function of the view's argument returning them) are the
;; `nm-subscribe' prefixes the view depends on; FN of :nodes takes the
;; argument and returns a list of (KEY . DATA) in order; FN of :draw takes
;; DATA and the argument and returns the node's text.  A change on a read
;; path only marks the view dirty.  The flush (`nm-state-flush-hook') draws
;; the dirty views that are on screen, once; a hidden one draws when shown.
;; A draw compares the new nodes with those on screen by key and DATA, and
;; replaces, inserts or deletes only the nodes that differ, so a streamed
;; delta costs one node (P9).  Views read the replica and never a file.
;; Windows that sat at the end of the buffer stay there (follow).

;;; Code:

(require 'cl-lib)
(require 'nm-state)
(require 'nm-api)
(require 'nm-theme)

(defvar nm-view--defs (make-hash-table :test #'eq) "The defined views, by name.")
(defvar nm-view--live nil "The view buffers that are open.")
(defvar nm-view-drawn nil "The keys of the nodes the last render of a buffer drew.")

(cl-defstruct (nm-view--def (:constructor nm-view--def-make)) name reads nodes draw keys args)

(defvar-local nm-view--def nil "The definition this buffer shows.")
(defvar-local nm-view--arg nil "The argument this buffer was opened with.")
(defvar-local nm-view--cells nil "The nodes on screen, each (KEY DATA SERIAL).")
(defvar-local nm-view--dirty nil "Non-nil when a read path changed since the last draw.")
(defvar-local nm-view--subs nil "This buffer's subscriptions.")
(defvar-local nm-view--serial 0 "The last serial given to a drawn node.")

(define-derived-mode nm-view-mode special-mode "nm"
  "Major mode of a view buffer."
  (setq header-line-format '(:eval (nm-view-header)))
  (add-hook 'window-buffer-change-functions #'nm-view--shown nil t)
  (add-hook 'kill-buffer-hook #'nm-view--kill nil t))

(declare-function nm-role-colour "nm-tools")
(declare-function nm-role-name "nm-tools")
(defvar-local nm-view-note nil "What the header line says after the view's title, or nil.")

(defun nm-view-header ()
  "The header line of a view: its title, in its role's colour when its
argument names a role, else the accent, then `nm-view-note'."
  (let* ((name (if nm-view--def (symbol-name (nm-view--def-name nm-view--def)) (buffer-name)))
         (role (and nm-view--arg (car (split-string nm-view--arg))))
         (role (and role (fboundp 'nm-role-colour) (nm-get "roles" (intern role)) role)))
    (nm-theme-header (cond ((and role (equal name "transcript")) (nm-role-name role))
                           (role (format "%s · %s" (capitalize name) (nm-role-name role)))
                           (t (capitalize name)))
                     (if role (nm-role-colour role) (nm-theme-color 'accent))
                     nm-view-note)))

(defun nm-view-define (name &rest props)
  "Define the view NAME from the keyword PROPS of `nm-defview'."
  (puthash name (apply #'nm-view--def-make :name name props) nm-view--defs))

(defmacro nm-defview (name &rest props)
  "Define the view NAME; PROPS are :reads, :nodes, :draw, :keys and :args."
  (declare (indent 1))
  `(nm-view-define ',name ,@props))

(defun nm-view-names ()
  "The names of the defined views, sorted."
  (sort (hash-table-keys nm-view--defs) (lambda (a b) (string< (symbol-name a) (symbol-name b)))))

(defun nm-view-args (name)
  "The arguments view NAME can be opened with: its :args, or nil."
  (let ((fn (nm-view--def-args (gethash name nm-view--defs)))) (and fn (funcall fn))))

(defun nm-view-keymap (name)
  "The keymap of view NAME: where an app adds a key on that view's rows."
  (nm-view--def-keys (gethash name nm-view--defs)))

(defun nm-view--skip ()
  "Move point to the end of the node at point."
  (goto-char (or (next-single-property-change (point) 'nm-node) (point-max))))

(defun nm-view--cut ()
  "Delete the node at point."
  (let ((beg (point))) (nm-view--skip) (delete-region beg (point))))

(defun nm-view--put (node)
  "Draw NODE, (KEY . DATA), at point; its cell."
  (let ((text (funcall (nm-view--def-draw nm-view--def) (cdr node) nm-view--arg))
        (serial (cl-incf nm-view--serial)))
    (setq text (copy-sequence text))
    (add-text-properties 0 (length text) (list 'nm-node serial) text)
    (insert text)
    (push (car node) nm-view-drawn)
    (list (car node) (cdr node) serial)))

(defun nm-view--reconcile (new)
  "Make the buffer show the nodes NEW; the cells now on screen."
  (let ((old nm-view--cells) cells)
    (goto-char (point-min))
    (dolist (n new)
      (when (and (assoc (car n) old) (not (equal (car n) (car (car old)))))
        (while (not (equal (car (car old)) (car n))) (nm-view--cut) (pop old)))
      (if (not (equal (car (car old)) (car n)))
          (push (nm-view--put n) cells)
        (let ((o (pop old)))
          (if (equal (nth 1 o) (cdr n))
              (progn (nm-view--skip) (push o cells))
            (nm-view--cut)
            (push (nm-view--put n) cells)))))
    (while old (nm-view--cut) (pop old))
    (nreverse cells)))

(defun nm-view-render ()
  "Bring this buffer up to date with the replica: draw the nodes that differ."
  (setq nm-view--dirty nil nm-view-drawn nil)
  (let* ((new (funcall (nm-view--def-nodes nm-view--def) nm-view--arg))
         (ends (cl-loop for w in (get-buffer-window-list nil nil t)
                        when (= (window-point w) (point-max)) collect w))
         (inhibit-read-only t) (inhibit-modification-hooks t))
    (save-excursion (setq nm-view--cells (nm-view--reconcile new)))
    (setq nm-view-drawn (nreverse nm-view-drawn))
    ;; a draw can outlast a window (a slow flush, a layout in between): only a live one moves
    (dolist (w ends) (when (window-live-p w) (set-window-point w (point-max))))))

(defun nm-view-key-at (&optional pos)
  "The key of the node at POS (default point), or nil."
  (let ((serial (get-text-property (or pos (point)) 'nm-node)))
    (car (cl-find serial nm-view--cells :key #'caddr))))

(defun nm-view-node-next (&optional count)
  "Go to the start of the next node, COUNT times (back when negative)."
  (interactive "p")
  (let ((back (< (or count 1) 0)))
    (dotimes (_ (abs (or count 1)))
      (let ((pos (if back
                     (let ((start (or (previous-single-property-change
                                       (min (1+ (point)) (point-max)) 'nm-node)
                                      (point-min))))
                       (and (> start (point-min))
                            (or (previous-single-property-change start 'nm-node)
                                (point-min))))
                   (next-single-property-change (point) 'nm-node))))
        (when pos (goto-char pos))))))

(defun nm-view-node-prev (&optional count)
  "Go to the start of the previous node, COUNT times."
  (interactive "p")
  (nm-view-node-next (- (or count 1))))

(defun nm-view-pos (key)
  "Where the node KEY starts in this buffer, or nil when it is not drawn."
  (let ((cell (assoc key nm-view--cells)))
    (and cell (text-property-any (point-min) (point-max) 'nm-node (nth 2 cell)))))

(defun nm-view-flush ()
  "Draw every dirty view that is on screen: once per `nm-state-flush'."
  (dolist (buf (copy-sequence nm-view--live))
    (if (not (buffer-live-p buf)) (setq nm-view--live (delq buf nm-view--live))
      (with-current-buffer buf
        (when (and nm-view--dirty (get-buffer-window buf t))
          (condition-case err (nm-view-render)
            (error (display-warning 'nm-view (format "%s failed: %s" (buffer-name)
                                                     (error-message-string err))
                                    :error))))))))

(defun nm-view--shown (_)
  "Draw a view that changed while hidden, the moment it is shown."
  (when (and nm-view--dirty (get-buffer-window (current-buffer) t))
    (condition-case err (nm-view-render)
      (error (display-warning 'nm-view (format "%s failed: %s" (buffer-name)
                                               (error-message-string err))
                              :error)))))

(defun nm-view--kill ()
  "Forget this buffer's subscriptions."
  (mapc #'nm-unsubscribe nm-view--subs)
  (setq nm-view--live (delq (current-buffer) nm-view--live)))

(defun nm-view-open (name &optional arg)
  "The buffer of view NAME for ARG, subscribed and drawn once when new."
  (let ((def (or (gethash name nm-view--defs) (error "No view %s" name)))
        (buf (get-buffer-create (format "*nm:%s%s*" name (if arg (concat " " arg) "")))))
    (with-current-buffer buf
      (unless (derived-mode-p 'nm-view-mode)
        (nm-view-mode)
        (setq nm-view--def def nm-view--arg arg)
        (use-local-map (make-composed-keymap (delq nil (list (nm-view--def-keys def)))
                                             nm-view-mode-map))
        (let ((reads (nm-view--def-reads def)))
          (setq nm-view--subs
                (mapcar (lambda (p) (nm-subscribe p (lambda (_) (when (buffer-live-p buf)
                                                                  (with-current-buffer buf
                                                                    (setq nm-view--dirty t))))))
                        (if (functionp reads) (funcall reads arg) reads))))
        (push buf nm-view--live)
        (add-hook 'nm-state-flush-hook #'nm-view-flush)
        ;; a view that cannot draw is a warning, never a failed open (or boot)
        (condition-case err (nm-view-render)
          (error (display-warning 'nm-view (format "%s failed: %s" (buffer-name)
                                                   (error-message-string err))
                                  :error)))))
    buf))

(nm-api-define "view refresh" "Draw the view BUFFER again (default: the first view open)."
    ((buffer string))
  (let ((buf (if buffer (or (get-buffer buffer) (nm-api-fail 'invalid "no buffer %s" buffer))
               (or (car nm-view--live) (nm-api-fail 'invalid "no view is open")))))
    (with-current-buffer buf (nm-view-render))
    (buffer-name buf)))

(provide 'nm-view)
;;; nm-view.el ends here
