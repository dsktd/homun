;;; neomoon-slot.el --- A/B Neomacs slots: the active one is the user's, the other is for development  -*- lexical-binding: t -*-

;;; Commentary:
;; Two full Neomoon Neomacs daemons run in the editor container: slot a (service
;; `claude-neomacs', bus name `neomacs') and slot b (service `claude-neomacs-b', env
;; NEOMOON_SLOT=b, bus name `b').  The word in ~/claude/.services/editor/use names the active
;; daemon (`neomacs' for slot a, `b', or `gnu', which makes neither slot active).  Only the
;; active slot is the user's: it sends alarms, writes the user's words to the roles, answers
;; approvals, pushes notifications, reports its errors and animates.  The idle slot (the one
;; agents develop and test in) does none of that, keeps its compose drafts under its own
;; directory and pauses the clock (`neomoon-slot-idle-render' lets an agent animate there).
;; Its bus cursors are its own already (`claude-bus-reader' `b', set by the init).  The slot
;; follows `editor/use' within `neomoon-slot-poll' seconds, so a switch (`neom editor use a|b')
;; needs no restart: the slot that becomes active reads the drafts the other one flushed.  A
;; daemon that is not Neomacs (GNU) is not a slot and is left alone.

;;; Code:

(require 'neomoon-paths)
(require 'neomoon-draft)
(require 'neomoon-sched)
(require 'neomoon-host)

(defvar neomoon-slot-use-file (neomoon-service-file "editor/use") "The file naming the active daemon.")
(defvar neomoon-slot-poll 5 "Seconds between looks at the use file.")
(defvar neomoon-slot-idle-render nil "Non-nil lets the idle slot animate (an agent testing animation).")
(defvar neomoon-slot-change-hook nil "Run with the new state, `active' or `idle', after a change.")
(defvar neomoon-slot--state nil "`active', `idle' or nil before the first look.")
(defvar neomoon-slot--shared-drafts neomoon-draft-dir "The user's drafts, kept by the active slot.")
(defvar neomoon-slot--own-drafts nil "The idle slot's drafts directory.")
(defvar claude-compose--route)
(declare-function claude-compose-route-role "claude-compose")

(defun neomoon-slot ()
  "This daemon's slot name, \"a\" or \"b\", or nil when it is not a slot (GNU Emacs)."
  (let ((env (getenv "NEOMOON_SLOT")))
    (cond ((member env '("a" "b")) env)
          ((neomoon-has 'neomacs) "a"))))

(defun neomoon-slot-bus-name ()
  "The name the slot answers to on the bus: slot a keeps `neomacs'."
  (if (equal (neomoon-slot) "b") "b" "neomacs"))

(defun neomoon-slot-wanted ()
  "The active slot the use file names, \"a\" or \"b\", or \"gnu\"; \"a\" without the file."
  (let ((word (or (ignore-errors
                    (string-trim (with-temp-buffer (insert-file-contents neomoon-slot-use-file) (buffer-string))))
                  "")))
    (pcase word ("b" "b") ("gnu" "gnu") (_ "a"))))

(defun neomoon-slot-active-p ()
  "Non-nil when this daemon is the user's.
That is the slot `editor/use' names, or any daemon that is no slot."
  (let ((slot (neomoon-slot)))
    (or (null slot) (equal slot (neomoon-slot-wanted)))))

(defun neomoon-slot-quiet-p ()
  "Non-nil in the idle slot, which must write nothing the user relies on.
Read from the state of the last look, so a call costs no file read."
  (eq neomoon-slot--state 'idle))

(defun neomoon-slot--reload-drafts ()
  "Read the shared drafts into the compose buffers this slot has."
  (dolist (b (buffer-list))
    (with-current-buffer b
      (when (and (bound-and-true-p claude-compose-mode) (bound-and-true-p claude-compose--route))
        (let ((inhibit-modification-hooks t)) (erase-buffer))
        (neomoon-draft-attach (symbol-name (claude-compose-route-role claude-compose--route)))))))

(defun neomoon-slot--apply ()
  "Move this slot to the state the use file asks for, once per change."
  (let ((now (if (neomoon-slot-active-p) 'active 'idle)))
    (unless (eq now neomoon-slot--state)
      (if (eq now 'idle)
          (progn
            (when neomoon-slot--state (neomoon-draft--flush-all))
            (setq neomoon-draft-dir (or neomoon-slot--own-drafts neomoon-draft-dir)))
        (setq neomoon-draft-dir neomoon-slot--shared-drafts)
        (when neomoon-slot--state
          (neomoon-slot--reload-drafts)
          ;; The other slot may flush only at its next look: read again after it
          (neomoon-sched-after-idle 0 (lambda () (when (eq neomoon-slot--state 'active) (neomoon-slot--reload-drafts)))
                                    'slot-reload :wait (1+ neomoon-slot-poll))))
      (setq neomoon-slot--state now)
      (run-hook-with-args 'neomoon-slot-change-hook now))))

;;; The idle slot's gates

(defun neomoon-slot--silent (orig &rest args)
  "Drop the call in the idle slot: alarms, pushes, notifications, error reports."
  (unless (neomoon-slot-quiet-p) (apply orig args)))

(defun neomoon-slot--refused (orig &rest args)
  "Refuse the call in the idle slot.
The user's words and verdicts come from the active one only."
  (when (neomoon-slot-quiet-p)
    (user-error "This is the development slot: switch to it first (neom editor use %s)" (neomoon-slot)))
  (apply orig args))

(defun neomoon-slot--paused (orig &rest args)
  "The idle slot's clock is paused unless `neomoon-slot-idle-render'."
  (or (and (neomoon-slot-quiet-p) (not neomoon-slot-idle-render)) (apply orig args)))

(defconst neomoon-slot-silenced
  '(claude-bus-send claude-errwatch--alarm-manager claude-errwatch--send-mechanic
    claude-attn-handle claude-attn--push claude-attn-heartbeat claude--notify)
  "What the idle slot skips.")

(defconst neomoon-slot-refused '(claude-bus-user-write claude-approve-answer)
  "What the idle slot refuses.")

(defun neomoon-slot-start ()
  "Follow the use file, in a slot daemon only."
  (when (and (daemonp) (neomoon-slot))
    (dolist (f neomoon-slot-silenced) (advice-add f :around #'neomoon-slot--silent))
    (dolist (f neomoon-slot-refused) (advice-add f :around #'neomoon-slot--refused))
    (advice-add 'neomoon-clock--paused-p :around #'neomoon-slot--paused)
    (setq neomoon-slot--own-drafts
          (neomoon-service-file (format "claude-neomacs%s/state/drafts/" (if (equal (neomoon-slot) "b") "-b" ""))))
    (neomoon-slot--apply)
    (neomoon-sched-every neomoon-slot-poll #'neomoon-slot--apply 'slot-poll)))

;;; The badge

(defgroup neomoon-slot nil "The A/B Neomacs slots." :group 'convenience)

(defface neomoon-slot-badge '((t :inherit mode-line-emphasis :weight bold))
  "The slot badge of the active slot."
  :group 'neomoon-slot)

(defface neomoon-slot-badge-idle '((t :inherit shadow))
  "The slot badge of the development slot."
  :group 'neomoon-slot)

(defun neomoon-slot-badge ()
  "The mode line badge: \" A \" or \" B \", dim (with \"dev\") in the development slot.
Empty in a daemon that is no slot."
  (when-let* ((slot (neomoon-slot)))
    (let ((idle (if neomoon-slot--state (neomoon-slot-quiet-p) (not (neomoon-slot-active-p)))))
      (propertize (format " %s%s " (upcase slot) (if idle " dev" ""))
                  'face (if idle 'neomoon-slot-badge-idle 'neomoon-slot-badge)
                  'help-echo (if idle "The development slot: agents work here (neom editor use to switch)"
                               "The active slot: yours")))))

(defconst neomoon-slot-mode-line '(:eval (neomoon-slot-badge)) "The badge's mode line construct.")
(put 'neomoon-slot-mode-line 'risky-local-variable t)

(when (neomoon-slot)
  (add-to-list 'global-mode-string 'neomoon-slot-mode-line))

(neomoon-slot-start)

(provide 'neomoon-slot)
;;; neomoon-slot.el ends here
