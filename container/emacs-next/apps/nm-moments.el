;;; nm-moments.el --- Short flourishes for moments: send, agent done, landing, CI, alert -*- lexical-binding: t -*-

;; A moment is one event the state shows once: a turn added to a session
;; (send), a subagent that stopped running (agent done), an entry closed in
;; "queue-done" (landing), a gate of "trains" turning green (CI green) and a
;; new error signature (alert).  Each draws one one-shot mark of `nm-fx' (a
;; glow or a pulse, under a second or two) on the head of the transcript or
;; the top edge of the main region.  There is no timer here: a moment is
;; found in a state flush, and `nm-fx' frees the mark.  The first sight of a
;; document only learns it, so a start fires nothing.  With
;; `nm-reduced-motion' set (nm-theme, the one switch) nothing is drawn.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'nm-state)
(require 'nm-fx)
(require 'nm-apps)
(require 'nm-region)

(defconst nm-moments-kinds
  '((send glow accent 0.5 0.25)
    (agent-done pulse done 1.0 0.35)
    (landing pulse done 1.4 0.45)
    (ci-green glow done 0.9 0.35)
    (alert pulse bad 1.2 0.4))
  "Each moment: (NAME MARK COLOUR SECONDS STRENGTH).")

(defconst nm-moments--green '("landed" "released")
  "Gate states of the trains data that mean the gate passed.")
(defvar nm-moments--seen (make-hash-table :test #'equal) "What each watched value was last flush.")
(defvar nm-moments--sub nil "The subscription of the app.")

(defun nm-moments--edge ()
  "The top edge of the main region as a frame rect, or nil."
  (when-let* ((win (nm-region-window 'main)))
    (let ((e (window-inside-pixel-edges win)))
      (list (nth 0 e) (nth 1 e) (- (nth 2 e) (nth 0 e)) 4))))

(defun nm-moments-fire (name &optional role)
  "Draw the moment NAME, on ROLE's transcript head when it is on screen."
  (pcase-let ((`(,_ ,mark ,color ,secs ,strength) (assq name nm-moments-kinds))
              (buf (and role (get-buffer (format "*nm:transcript %s*" role)))))
    (unless nm-reduced-motion
      (nm-fx-mark (list 'moment name) mark
                  (if (and buf (get-buffer-window buf t)) (list buf "head" 'node) #'nm-moments--edge)
                  (nm-fx-rgb color) :duration secs :strength strength :restart t))))

(defun nm-moments--grew (key value)
  "Non-nil when the number VALUE under KEY is above the last one seen."
  (prog1 (let ((old (gethash key nm-moments--seen))) (and old (> value old)))
    (puthash key value nm-moments--seen)))

(defun nm-moments--running (key)
  "The ids of the running subagents of the session document KEY."
  (cl-loop for a in (nm-get key 'agents)
           when (equal (alist-get 'state a) "running") collect (alist-get 'id a)))

(defun nm-moments--session (key)
  "Look at the session document KEY for a send or an agent that finished."
  (let* ((role (substring key 8)) (now (nm-moments--running key))
         (was (gethash (list 'agents key) nm-moments--seen 'none)))
    (puthash (list 'agents key) now nm-moments--seen)
    (when (nm-moments--grew (list 'turns key) (length (nm-get key 'turns)))
      (nm-moments-fire 'send role))
    (when (and (listp was) (cl-set-difference was now :test #'equal))
      (nm-moments-fire 'agent-done role))))

(defun nm-moments--green-count ()
  "How many gates of \"trains\" are green."
  (cl-count-if (lambda (g) (member (alist-get 'state g) nm-moments--green)) (nm-get "trains" 'gates)))

(defun nm-moments--event (paths)
  "The documents of PATHS changed: fire the moments they hold."
  (dolist (key (delete-dups (mapcar #'car paths)))
    (cond ((string-prefix-p "session/" key) (nm-moments--session key))
          ((equal key "queue-done")
           (when (nm-moments--grew key (length (nm-get key))) (nm-moments-fire 'landing)))
          ((equal key "trains")
           (when (nm-moments--grew key (nm-moments--green-count)) (nm-moments-fire 'ci-green))))))

(defun nm-moments--alert (_record)
  "A new error signature: the alert moment."
  (nm-moments-fire 'alert))

(defun nm-moments-start ()
  "Follow the documents; learn their present values first."
  (unless nm-moments--sub
    (clrhash nm-moments--seen)
    (dolist (key (nm-state-keys))
      (cond ((string-prefix-p "session/" key)
             (puthash (list 'turns key) (length (nm-get key 'turns)) nm-moments--seen)
             (puthash (list 'agents key) (nm-moments--running key) nm-moments--seen))
            ((equal key "queue-done") (puthash key (length (nm-get key)) nm-moments--seen))
            ((equal key "trains") (puthash key (nm-moments--green-count) nm-moments--seen))))
    (setq nm-moments--sub (nm-subscribe nil #'nm-moments--event))))

(defun nm-moments-stop ()
  "Stop following."
  (when nm-moments--sub (nm-unsubscribe nm-moments--sub) (setq nm-moments--sub nil)))

(defvar nm-start-hook)
(defvar nm-heal-signal-hook)
(nm-app nm-moments :points ((nm-start-hook . nm-moments-start) (nm-heal-signal-hook . nm-moments--alert)))

(provide 'nm-moments)
;;; nm-moments.el ends here
