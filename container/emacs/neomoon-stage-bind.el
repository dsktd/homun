;;; neomoon-stage-bind.el --- Live {bind} values: publish, redraw per frame, stale alarms -*- lexical-binding: t -*-

;; `neomoon-stage-publish' sets a topic's value; scenes bound to it redraw on the next
;; neomoon-clock frame (coalesced).  The bus feed tails ~/claude/.services/bus/stage/inbox.jsonl:
;; `homun-msg send stage <topic> <json>' publishes <json> under <topic>.  A scene with stale_ms
;; whose bound topic is silent that long is hatched and raises `alarm.stale' once.

;;; Code:

(require 'cl-lib)
(require 'neomoon-clock)
(require 'neomoon-sched)
(require 'neomoon-stage)
(require 'neomoon-stage-store)
(declare-function claude-bus-send "claude-bus")
(declare-function claude-bus-tail "claude-bus")
(declare-function claude-bus-unhandled "claude-bus")
(declare-function claude-bus-path "claude-bus")

(defvar neomoon-stage-bind--times (make-hash-table :test #'equal) "Topic to its last publish time.")
(defvar neomoon-stage-bind--born (make-hash-table :test #'equal) "Scene id to when its watch began.")
(defvar neomoon-stage-bind--dirty nil "Scene ids to redraw on the next frame.")
(defvar neomoon-stage-bind--alarmed nil "Topics already alarmed, until published again.")
(defvar neomoon-stage-bind--published nil "Topics published since a frame.")
(defvar neomoon-stage-bind--timer nil)
(defvar neomoon-stage-bind-alarm-function
  (lambda (msg) (require 'claude-bus) (claude-bus-send "user" "alarm.stale" msg))
  "Called with the alarm text.")
(defvar neomoon-stage-bind-time-function #'float-time)

(defun neomoon-stage-bind--now () (funcall neomoon-stage-bind-time-function))

(defun neomoon-stage-bind--under-p (topic root)
  "Non-nil when TOPIC is ROOT or a dotted path into it."
  (or (equal topic root) (string-prefix-p (concat root ".") topic)))

(defun neomoon-stage-bind--scenes-of (topic)
  "The scenes bound to TOPIC (or a list of them) or to a path into one."
  (cl-loop for s being the hash-values of neomoon-stage-scenes
           when (cl-some (lambda (b) (cl-some (lambda (tp) (neomoon-stage-bind--under-p b tp)) (ensure-list topic)))
                         (neomoon-stage--topics (neomoon-stage-scene-root s)))
           collect s))

(defun neomoon-stage-bind--stamp (topic)
  "When TOPIC, or the object it is a path into, was last published (0: never)."
  (let ((parts (split-string topic "\\.")) (at (gethash topic neomoon-stage-bind--times 0)))
    (cl-loop for i from 1 below (length parts)
             do (setq at (max at (gethash (string-join (seq-take parts i) ".") neomoon-stage-bind--times 0))))
    at))

(defvar neomoon-stage-publish-functions nil
  "Functions called with TOPIC and VALUE on every publish (the transcript's scene
blocks follow topics so).")

(defun neomoon-stage-publish (topic value)
  "Set TOPIC to VALUE and redraw the scenes bound to it on the next frame.
Run `neomoon-stage-publish-functions' with them too."
  (run-hook-with-args 'neomoon-stage-publish-functions topic value)
  (puthash topic value neomoon-stage-bindings)
  (puthash topic (neomoon-stage-bind--now) neomoon-stage-bind--times)
  (let ((gone (lambda (x) (neomoon-stage-bind--under-p x topic))))
    (setq neomoon-stage-bind--alarmed (cl-delete-if gone neomoon-stage-bind--alarmed)
          neomoon-stage-stale (cl-delete-if gone neomoon-stage-stale)))
  (push topic neomoon-stage-bind--published)
  (neomoon-clock-register 'stage-bind #'neomoon-stage-bind--frame 0.1))

(defun neomoon-stage-bind--render (id)
  (when-let* ((s (gethash id neomoon-stage-scenes))) (neomoon-stage-render s)))

(defun neomoon-stage-bind--frame (_snap)
  "The clock client: redraw the dirty scenes; always nil (idle until the next
publish)."
  (when-let* ((topics (prog1 neomoon-stage-bind--published (setq neomoon-stage-bind--published nil))))
    (dolist (s (neomoon-stage-bind--scenes-of topics)) (cl-pushnew (neomoon-stage-scene-id s) neomoon-stage-bind--dirty :test #'equal))
    (neomoon-stage-bind--arm))
  (mapc #'neomoon-stage-bind--render (prog1 neomoon-stage-bind--dirty (setq neomoon-stage-bind--dirty nil)))
  nil)

(defun neomoon-stage-bind--silent (s now)
  "The bound topics of scene S that have been silent for its stale_ms."
  (when-let* ((ms (neomoon-stage-scene-stale-ms s)))
    (let ((born (gethash (neomoon-stage-scene-id s) neomoon-stage-bind--born now)))
      (cl-remove-if-not
       (lambda (topic) (> (* 1000 (- now (max born (neomoon-stage-bind--stamp topic)))) ms))
       (neomoon-stage--topics (neomoon-stage-scene-root s))))))

(defun neomoon-stage-bind-check ()
  "Hatch the silent bindings and alarm once per silent topic; rearm for the next
deadline."
  (setq neomoon-stage-bind--timer nil)
  (let ((now (neomoon-stage-bind--now)))
    (cl-loop for s being the hash-values of neomoon-stage-scenes
             do (dolist (topic (neomoon-stage-bind--silent s now))
                  (unless (member topic neomoon-stage-stale)
                    (push topic neomoon-stage-stale)
                    (cl-pushnew (neomoon-stage-scene-id s) neomoon-stage-bind--dirty :test #'equal))
                  (unless (member topic neomoon-stage-bind--alarmed)
                    (push topic neomoon-stage-bind--alarmed)
                    (funcall neomoon-stage-bind-alarm-function
                             (format "stale: scene %s, topic %s silent over %d ms"
                                     (neomoon-stage-scene-id s) topic (neomoon-stage-scene-stale-ms s))))))
    (when neomoon-stage-bind--dirty
      (neomoon-clock-register 'stage-bind #'neomoon-stage-bind--frame 0.1))
    (neomoon-stage-bind--arm)))

(defun neomoon-stage-bind--arm ()
  "One timer, at the earliest deadline of a live (not yet silent) binding."
  (when neomoon-stage-bind--timer (cancel-timer neomoon-stage-bind--timer) (setq neomoon-stage-bind--timer nil))
  (let ((now (neomoon-stage-bind--now)) next)
    (cl-loop for s being the hash-values of neomoon-stage-scenes
             for ms = (neomoon-stage-scene-stale-ms s)
             when ms
             do (dolist (topic (neomoon-stage--topics (neomoon-stage-scene-root s)))
                  (unless (member topic neomoon-stage-stale)
                    (let ((at (+ (max (gethash (neomoon-stage-scene-id s) neomoon-stage-bind--born now)
                                      (neomoon-stage-bind--stamp topic))
                                 (/ ms 1000.0))))
                      (when (or (null next) (< at next)) (setq next at))))))
    (when (and next (not (bound-and-true-p neomoon-stage-bind--no-timer)))
      (setq neomoon-stage-bind--timer
            (run-at-time (max 0.05 (+ 0.01 (- next now))) nil #'neomoon-stage-bind-check)))))

(defun neomoon-stage-bind-watch (s)
  "Begin the stale watch of the scene S (called when it is shown)."
  (puthash (neomoon-stage-scene-id s) (neomoon-stage-bind--now) neomoon-stage-bind--born)
  (neomoon-stage-bind--arm))

(add-hook 'neomoon-stage-shown-hook #'neomoon-stage-bind-watch)
(add-hook 'neomoon-stage-shown-hook (lambda (_s) (unless noninteractive (neomoon-stage-bind-start))))

;;; The bus feed

(defvar neomoon-stage-bind--tail nil)

(defun neomoon-stage-bind--message (m)
  "Publish the bus message M: its alarm is the topic, its msg the JSON value (a
scalar or a string too; text that is not JSON is the string itself)."
  (let ((topic (plist-get m :alarm)) (msg (plist-get m :msg)))
    (if (not (and (stringp topic) (string-match-p "\\`\\(stage\\|state\\)\\." topic) msg))
        (claude-bus-unhandled (claude-bus-path "stage" "inbox.jsonl") m
                              "not a stage. or state. topic with a value")
      (neomoon-stage-publish
       topic (if (stringp msg)
                 (condition-case nil (json-parse-string msg :object-type 'alist :null-object nil :false-object :false)
                   (error msg))
               msg)))))

(defun neomoon-stage-bind-start ()
  "Follow the stage topic inbox of the bus."
  (require 'claude-bus)
  (unless neomoon-stage-bind--tail
    (setq neomoon-stage-bind--tail
          (claude-bus-tail (claude-bus-path "stage" "inbox.jsonl") #'neomoon-stage-bind--message
                           :cursor "stage"))))

;;; The relayed stage
;;
;; The gateway serves the stage read only to a remote client (document `stage', see
;; neomoon-gateway/stage.go) from a file this keeps equal to the open scenes and the published
;; topics: {scenes: {ID: scene, rank: 0 for the most recently used}, topics: {TOPIC: value}}.
;; The new tree writes the same file (nm-stage.el); only one tree runs at a time.

(defvar neomoon-stage-bind--mirror-no-wait nil "Non-nil: write the mirror at once (tests).")

(defun neomoon-stage-bind-mirror-doc ()
  "The open scenes and the published topics as the relayed document."
  (let ((scenes (reverse (neomoon-stage--lru))) (i -1) topics)
    (maphash (lambda (k v) (push (cons (intern k) v) topics)) neomoon-stage-bindings)
    `((scenes . ,(mapcar (lambda (s)
                           (let ((a (neomoon-stage--alist s)))
                             (cons (intern (neomoon-stage-scene-id s))
                                   `((rank . ,(cl-incf i))
                                     (owner . ,(alist-get 'owner_role a))
                                     ,@(seq-remove (lambda (c) (memq (car c) '(owner_role patches used))) a)))))
                         scenes))
      (topics . ,(nreverse topics)))))

(defun neomoon-stage-bind-mirror-write ()
  "Write the relayed document whole, through a temporary file and a rename."
  (neomoon-data-write-atomic (neomoon-root-file ".services/emacs/next/stage.json")
                             (neomoon-stage-encode (neomoon-stage-bind-mirror-doc)) t))

(defun neomoon-stage-bind--mirror (&rest _)
  "Write the relayed document soon; a burst of changes is one write."
  (if neomoon-stage-bind--mirror-no-wait
      (neomoon-stage-bind-mirror-write)
    (neomoon-sched-after-idle 0.3 #'neomoon-stage-bind-mirror-write 'stage-mirror :always t :wait 0.3)))

(add-hook 'neomoon-stage-shown-hook #'neomoon-stage-bind--mirror)
(add-hook 'neomoon-stage-closed-hook #'neomoon-stage-bind--mirror)
(advice-add 'neomoon-stage-publish :after #'neomoon-stage-bind--mirror)
(advice-add 'neomoon-stage-patch :after #'neomoon-stage-bind--mirror)

(provide 'neomoon-stage-bind)
;;; neomoon-stage-bind.el ends here
