;;; claude-gc.el --- When Neomoon collects garbage: once the user pauses -*- lexical-binding: t -*-

;; Under Neomacs an explicit `garbage-collect' (gcmh's idle one) is a full stop of 0.3 to
;; 7 s (design/neomacs-gc.md), so there only the incremental automatic collector runs.
;; At Emacs's stock threshold (800 kB, also what gcmh falls back to between commands) the
;; timers, file watches and server calls trigger one every few seconds, which shows as
;; hitches while typing (13 a minute measured, 2026-11-23).  So: a threshold timers do not
;; reach for a long while, and gcmh's own collection a fixed few seconds after the last
;; command.  Both flavours load this from neomoon.el; Doom sets gcmh up before its
;; config.el, so these values are the later ones.

;;; Code:

(require 'neomoon-sched)

(defconst claude-gc-idle-threshold (* 32 1024 1024)
  "Bytes allocated between two collections outside a command.")

(defcustom claude-gc-idle-delay 2
  "Seconds idle before gcmh (or the fallback timer) collects.
Short, so a burst of work does not reach the threshold and collect mid-command."
  :type 'number :group 'claude)

(defcustom claude-gc-reload-fraction 0.25
  "Share of the threshold allocated since the last collection that makes
the idle collection after a live reload worth its pause."
  :type 'number :group 'claude)

(defvar gcmh-low-cons-threshold)
(defvar gcmh-high-cons-threshold)
(defvar gcmh-idle-delay)
(declare-function gcmh-mode "gcmh")

(defconst claude-gc-percentage 0.5
  "Share of the heap allocated between two collections, when above the threshold.")

(defvar claude-gc--timer nil "The idle timer collecting when gcmh is absent.")

(defvar claude-gc--mark 0 "`claude-gc--consed' at the last collection.")

(defun claude-gc--consed ()
  "Bytes of cons cells allocated so far (a cheap stand-in for all allocation)."
  (* 16 (car (memory-use-counts))))

(defun claude-gc--worth-p ()
  "Non-nil when enough was allocated since the last collection to collect now."
  (> (- (claude-gc--consed) claude-gc--mark)
     (* claude-gc-reload-fraction claude-gc-idle-threshold)))

(defun claude-gc--neomacs-p ()
  "Non-nil under Neomacs, where explicit GC is a full stop."
  (fboundp 'neomacs-surface-create))

(defun claude-gc--collect ()
  "Collect now, except under Neomacs, where the automatic collector does it."
  (unless (claude-gc--neomacs-p) (garbage-collect)))

(defun claude-gc--idle-collect ()
  "Collect from an idle timer, only when `claude-gc--worth-p'."
  (when (claude-gc--worth-p) (claude-gc--collect)))

(defun claude-gc-apply ()
  "Set the collection thresholds, through gcmh when the configuration has it.
Without gcmh, collect from an idle timer; under Neomacs only the threshold."
  (setq gc-cons-percentage claude-gc-percentage)
  (when (and (claude-gc--neomacs-p) (bound-and-true-p gcmh-mode)) (gcmh-mode -1))
  (if (claude-gc--neomacs-p)
      (setq gc-cons-threshold (* 2 claude-gc-idle-threshold))
   (if (not (require 'gcmh nil t))
      (progn (setq gc-cons-threshold claude-gc-idle-threshold)
             ;; Bare timers in this file: each runs once per idle stretch, which the scheduler's retry would break
             (when (timerp claude-gc--timer) (cancel-timer claude-gc--timer))
             (setq claude-gc--timer
                   (run-with-idle-timer claude-gc-idle-delay t #'claude-gc--idle-collect)))
    (setq gcmh-low-cons-threshold claude-gc-idle-threshold
          gcmh-high-cons-threshold (* 2 claude-gc-idle-threshold)
          gcmh-idle-delay claude-gc-idle-delay)
    ;; gcmh's idle collection is unconditional: a full cycle after every pause
    (advice-add 'gcmh-idle-garbage-collect :around
                (lambda (fn &rest args) (when (claude-gc--worth-p) (apply fn args)))
                '((name . claude-gc-worth)))
    (gcmh-mode 1))))

;;; A slow collection is reported

(defcustom claude-gc-slow-seconds 1.0
  "A collection taking longer than this many seconds goes to the error watch."
  :type 'number :group 'claude)

(defvar claude-gc--elapsed gc-elapsed "`gc-elapsed' at the previous collection.")
(declare-function claude-errwatch-record "claude-errwatch")

(defun claude-gc--after ()
  "Note the end of a collection; report one that was slow."
  (setq claude-gc--mark (claude-gc--consed))
  (let ((took (- gc-elapsed claude-gc--elapsed)))
    (setq claude-gc--elapsed gc-elapsed)
    ;; Neomacs banks a whole cycle into gc-elapsed at once: not a pause
    (when (and (> took claude-gc-slow-seconds) (not (claude-gc--neomacs-p)))
      (claude-errwatch-record "slow-gc" "claude-gc"
                              (list 'slow-gc (format "took %.1f s" took))))))
(add-hook 'post-gc-hook #'claude-gc--after)

(defun claude-gc-after-reload ()
  "Collect once idle, if enough was allocated since the last collection.
Runs from an idle timer, so never in the middle of a command."
  (neomoon-sched-after-idle
   claude-gc-idle-delay
   (lambda ()
     (when (> (- (claude-gc--consed) claude-gc--mark)
              (* claude-gc-reload-fraction gc-cons-threshold))
       (claude-gc--collect)))
   'gc-after-reload))

;;; While the user is away

;; gcmh collects once per idle stretch, so overnight the timers' allocation reaches the
;; threshold and the collection lands inside a timer, a pause of seconds under Neomacs
;; that the user meets on return.  Once Emacs has been idle a long while, collect every
;; few minutes instead: with little garbage each one is short, and none waits for them.

(defcustom claude-gc-away-after 600
  "Seconds idle after which Neomoon collects every `claude-gc-away-interval'
seconds; nil never does."
  :type '(choice (const :tag "Never" nil) number) :group 'claude)

(defcustom claude-gc-away-interval 180
  "Seconds between two collections while the user is away."
  :type 'number :group 'claude)

(defvar claude-gc--away-idle-timer nil "The idle timer noticing the user went away.")

(defun claude-gc--away-p ()
  "Non-nil while Emacs has been idle `claude-gc-away-after' seconds."
  (when-let* ((after claude-gc-away-after) (idle (current-idle-time)))
    (>= (float-time idle) after)))

(defun claude-gc--away-stop ()
  (neomoon-sched-cancel 'gc-away))

(defun claude-gc--away-tick ()
  "Collect while the user is still away; stop once they are back.
Timers run between commands only, so never inside one."
  (if (claude-gc--away-p)
      (claude-gc--collect)
    (claude-gc--away-stop)))

(defun claude-gc--away-start ()
  "Collect now and every `claude-gc-away-interval' seconds while away."
  (when (and claude-gc-away-after (not (neomoon-sched-next-time 'gc-away)))
    (claude-gc--collect)
    (neomoon-sched-every claude-gc-away-interval #'claude-gc--away-tick 'gc-away)))

(defun claude-gc-away-setup ()
  "Watch for the user going away (again after a reload: no second timer)."
  (when (timerp claude-gc--away-idle-timer) (cancel-timer claude-gc--away-idle-timer))
  (claude-gc--away-stop)
  (setq claude-gc--away-idle-timer
        (and claude-gc-away-after
             (run-with-idle-timer claude-gc-away-after t #'claude-gc--away-start))))

(claude-gc-apply)
(unless noninteractive (claude-gc-away-setup))

(provide 'claude-gc)
;;; claude-gc.el ends here
