;;; nm-modal.el --- Leave, enter, search and select in a transcript -*- lexical-binding: t -*-

;; The old tree's interface state, as keys of the transcript view on Emacs's
;; own tools.  ESC leaves: it drops the region, else folds the open row at
;; point, else goes to the start of its node.  RET enters: it presses the
;; button at point, else opens the row.  / is `isearch-forward', and n and N
;; repeat the last search outside isearch.  v sets the mark and V marks the
;; line, so the region is the selection; y copies it.  Under evil the
;; transcript's normal and motion states already search and select; only
;; ESC and RET are bound there.

;;; Code:

(require 'nm-state)
(require 'nm-view)
(require 'nm-inline)
(require 'nm-apps)
(require 'nm-transcript)

(declare-function evil-define-key* "evil-core")

(defun nm-modal--fold-at ()
  "The fold key of the row at point, a symbol, or nil."
  (let ((id (nm-view-key-at)))
    (or (get-text-property (point) 'nm-fold)
        (and id (not (equal id "more")) (intern id)))))

(defun nm-modal--node-start ()
  "Where the node at point starts, or nil."
  (let ((id (nm-view-key-at))) (and id (nm-view-pos id))))

(defun nm-modal-leave ()
  "Drop the region, else fold the open row, else go to its node's start.
Already there, or off any node, it does nothing: ESC at rest is not an error."
  (interactive)
  (let ((fold (nm-modal--fold-at)) (start (nm-modal--node-start)))
    (cond ((region-active-p) (deactivate-mark))
          ((and fold (alist-get fold (nm-get "ui/folds")))
           (nm-inline-fold-toggle fold)
           (when start (goto-char start)))
          ((and start (/= start (point))) (goto-char start)))))

(defun nm-modal-enter ()
  "Press the button at point, else open or fold the row."
  (interactive)
  (if (button-at (point)) (push-button) (nm-transcript-fold)))

(defun nm-modal--repeat (forward)
  "Go to the next match of the last search, FORWARD or back."
  (let* ((rx (and isearch-regexp regexp-search-ring t))
         (query (or (car (if rx regexp-search-ring search-ring))
                    (user-error "No search yet")))
         (case-fold-search t)
         (from (point)))
    (if forward
        (progn
          (when (< (point) (point-max)) (forward-char))
          (unless (if rx (re-search-forward query nil t) (search-forward query nil t))
            (goto-char from) (user-error "No more \"%s\"" query))
          (goto-char (match-beginning 0)))
      (unless (if rx (re-search-backward query nil t) (search-backward query nil t))
        (goto-char from) (user-error "No more \"%s\"" query)))))

(defun nm-modal-search-next ()
  "Go to the next match of the last search."
  (interactive)
  (nm-modal--repeat t))

(defun nm-modal-search-previous ()
  "Go to the previous match of the last search."
  (interactive)
  (nm-modal--repeat nil))

(defun nm-modal-select ()
  "Start a selection at point: the region, by character."
  (interactive)
  (push-mark (point) t t))

(defun nm-modal-select-line ()
  "Select the line at point; moving extends the region."
  (interactive)
  (push-mark (line-beginning-position) t t)
  (goto-char (line-end-position)))

(defun nm-modal-copy ()
  "Copy the region and drop it."
  (interactive)
  (unless (region-active-p) (user-error "No selection"))
  (kill-ring-save (region-beginning) (region-end))
  (message "Copied"))

(defun nm-modal--prompt-p ()
  "Whether the node at point is a message the user wrote."
  (let ((cell (assoc (nm-view-key-at) nm-view--cells)))
    (eq (car-safe (cadr cell)) 'user)))

(defun nm-modal-next-prompt (&optional count)
  "Go to the start of the user's next own message, COUNT times (back if < 0)."
  (interactive "p")
  (let* ((n (or count 1)) (dir (if (> n 0) 1 -1)) (start (point)))
    (dotimes (_ (abs n))
      (let ((from (point)) (last -1))
        (while (and (/= (point) last) (progn (setq last (point)) t)
                    (progn (nm-view-node-next dir) (/= (point) last))
                    (not (nm-modal--prompt-p))))
        (unless (and (/= (point) from) (nm-modal--prompt-p))
          (goto-char start)
          (user-error "No more messages"))))))

(defun nm-modal-previous-prompt (&optional count)
  "Go to the start of the user's previous own message, COUNT times."
  (interactive "p")
  (nm-modal-next-prompt (- (or count 1))))

(let ((map (nm-view-keymap 'transcript)))
  (keymap-set map "M-j" #'nm-modal-next-prompt)
  (keymap-set map "M-k" #'nm-modal-previous-prompt)
  (keymap-set map "<escape>" #'nm-modal-leave)
  (keymap-set map "RET" #'nm-modal-enter)
  (keymap-set map "/" #'isearch-forward)
  (keymap-set map "n" #'nm-modal-search-next)
  (keymap-set map "N" #'nm-modal-search-previous)
  (keymap-set map "v" #'nm-modal-select)
  (keymap-set map "V" #'nm-modal-select-line)
  (keymap-set map "y" #'nm-modal-copy)
  (with-eval-after-load 'evil
    (evil-define-key* '(normal motion) map
      [escape] #'nm-modal-leave (kbd "RET") #'nm-modal-enter)))

(nm-app nm-modal)

(provide 'nm-modal)
;;; nm-modal.el ends here
