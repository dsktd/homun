;;; neomoon-cmdlog.el --- A log of the commands used, evidence for the cut list -*- lexical-binding: t -*-

;; One JSON line per interactive command in emacs/commands.jsonl under the
;; services directory: {"t": epoch seconds, "command": name, "view": major
;; mode, "slot": a or b}.  The hook only queues the line; the file is written
;; once from an idle job (`neomoon-sched-after-idle'), so a command costs a
;; push.  The log lets the decision on which apps the new tree ports
;; (design/neomoon-next, decision 4) rest on use instead of on guesses.  Mouse
;; movement, typing and the like are left out.  The file rotates to
;; commands.jsonl.1 above `neomoon-cmdlog-max-bytes'.

;;; Code:

(require 'neomoon-paths)
(require 'neomoon-sched)

(defvar neomoon-cmdlog-file (neomoon-service-file "emacs/commands.jsonl")
  "The log, one JSON line per command.")

(defvar neomoon-cmdlog-skip
  '(self-insert-command ignore handle-switch-frame mouse-set-point
    mouse-movement-event digit-argument universal-argument
    neomoon-wisp--mouse-moved pixel-scroll-precision)
  "Commands that say nothing about which feature is used.")

(defvar neomoon-cmdlog-max-bytes 5000000 "Size at which the log rotates.")
(defvar neomoon-cmdlog--queue nil "Lines waiting for the next idle write, newest first.")
(defvar neomoon-cmdlog--dropped 0 "Commands not queued because the queue was full.")

(defun neomoon-cmdlog--note ()
  "Queue the command that just ran, with the mode of its buffer."
  (when (and (symbolp this-command) (commandp this-command)
             (not (memq this-command neomoon-cmdlog-skip)))
    (if (>= (length neomoon-cmdlog--queue) 1000)
        (setq neomoon-cmdlog--dropped (1+ neomoon-cmdlog--dropped))
      (push (json-serialize `((t . ,(float-time)) (command . ,(symbol-name this-command))
                              (view . ,(symbol-name major-mode))
                              (slot . ,(or (getenv "NEOMOON_SLOT") "a"))))
            neomoon-cmdlog--queue))
    (neomoon-sched-after-idle 1 #'neomoon-cmdlog--flush 'cmdlog)))

(defun neomoon-cmdlog--flush ()
  "Append the queued lines to the log, rotating it when it is large."
  (let ((lines (nreverse neomoon-cmdlog--queue)) (dropped neomoon-cmdlog--dropped))
    (setq neomoon-cmdlog--queue nil neomoon-cmdlog--dropped 0)
    (when (> dropped 0)
      (push (json-serialize `((t . ,(float-time)) (dropped . ,dropped))) lines))
    (when lines
      (make-directory (file-name-directory neomoon-cmdlog-file) t)
      (when (> (or (file-attribute-size (file-attributes neomoon-cmdlog-file)) 0)
               neomoon-cmdlog-max-bytes)
        (rename-file neomoon-cmdlog-file (concat neomoon-cmdlog-file ".1") t))
      (write-region (concat (mapconcat #'identity lines "\n") "\n") nil
                    neomoon-cmdlog-file t 'silent))))

(add-hook 'post-command-hook #'neomoon-cmdlog--note)

(provide 'neomoon-cmdlog)
;;; neomoon-cmdlog.el ends here
