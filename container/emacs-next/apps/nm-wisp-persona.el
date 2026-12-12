;;; nm-wisp-persona.el --- Wisp recipes, and Haiku picking one now and then -*- lexical-binding: t -*-

;; A recipe is data, never code: (:name N :doc D :mood M :spot S) with M a
;; motion 0 rest, 1 work or 2 ask (the shader's three ways to move) and S a
;; place: tl tr bl br, pointer or compose, nil for where the wisp would be.
;; `nm-wisp-recipe-check' is the only gate, for the presets, `nm-wisp-recipes'
;; (a host's own) and a reply.  A recipe holds a resting wisp for a while and
;; then lapses; a real ask or failure always wins.  The persona asks the warm
;; wisp-chat service (the subscription, never the paid API) for one JSON
;; object {"preset":NAME} or {"recipe":{...}}, with "seconds" 20 to 600 and a
;; "reason", at most `nm-wisp-persona-per-hour' times, and only when a session
;; changes (no timer, P9).  The reply is parsed and checked, never evaluated.
;; The old language (steps, loops, reflexes) is not ported (PLAN).

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'nm-paths)
(require 'nm-proc)
(require 'nm-sched)
(require 'nm-state)
(require 'nm-apps)
(require 'nm-region)
(require 'nm-wisp)

(defvar nm-wisp-recipes nil
  "A host's own recipes, in the form of `nm-wisp-recipe-presets'.")
(defcustom nm-wisp-persona-enabled t
  "Whether Haiku may pick a behaviour for a resting wisp now and then."
  :type 'boolean :group 'nm)
(defcustom nm-wisp-whimsy t
  "Whether a resting wisp plays out its recipe.  Nil keeps its usual ways."
  :type 'boolean :group 'nm)
(defcustom nm-wisp-persona-per-hour 6 "Most picks asked for in an hour."
  :type 'integer :group 'nm)

(defconst nm-wisp-recipe-presets
  '((:name "calm" :doc "Drifts as usual." :mood 0)
    (:name "busy" :doc "Circles as if at work." :mood 1)
    (:name "watchful" :doc "Waits near the compose box." :mood 2 :spot compose)
    (:name "sleepy" :doc "Rests in the bottom left corner." :mood 0 :spot bl)
    (:name "perched" :doc "Rests in the top right corner." :mood 0 :spot tr)
    (:name "lookout" :doc "Bobs in the top left corner." :mood 2 :spot tl)
    (:name "curious" :doc "Circles by the pointer." :mood 1 :spot pointer))
  "The shipped recipes.")

(defvar nm-wisp-persona--active nil
  "Recipes in force, an alist of ID to (RECIPE . UNTIL).")
(defvar nm-wisp-persona--calls nil "Times of recent asks, newest first.")
(defvar nm-wisp-persona--history nil
  "Picks, newest first, as (TIME ID NAME REASON).")
(defvar nm-wisp-persona--sub nil "The subscription of the app.")

;;; Recipes

(defun nm-wisp-recipe-check (r)
  "R as a recipe plist when it is valid, else nil.
Unknown keys, a mood outside 0 to 2 or an unknown spot fail it."
  (and (listp r) (zerop (% (length r) 2))
       (cl-loop for (k) on r by #'cddr always (memq k '(:name :doc :mood :spot)))
       (memq (plist-get r :mood) '(0 1 2))
       (memq (plist-get r :spot) '(nil tl tr bl br pointer compose))
       (let ((n (plist-get r :name))) (and (stringp n) (<= 1 (length n) 40)))
       r))

(defun nm-wisp-recipe-get (name)
  "The valid recipe called NAME, a host's before a shipped one, or nil."
  (cl-some (lambda (r) (and (equal (plist-get r :name) name) (nm-wisp-recipe-check r)))
           (append nm-wisp-recipes nm-wisp-recipe-presets)))

(defun nm-wisp-persona--place (spot)
  "The frame pixel (X . Y) of SPOT, or nil for none."
  (when spot
    (let* ((win (nm-region-window (if (eq spot 'compose) 'foot 'main)))
           (e (if win (window-inside-pixel-edges win)
                (list 0 0 (frame-pixel-width) (frame-pixel-height))))
           (pos (mouse-pixel-position)))
      (pcase spot
        ('tl (cons (+ (nth 0 e) 60) (+ (nth 1 e) 50)))
        ('tr (cons (- (nth 2 e) 60) (+ (nth 1 e) 50)))
        ('bl (cons (+ (nth 0 e) 60) (- (nth 3 e) 50)))
        ('br (cons (- (nth 2 e) 60) (- (nth 3 e) 50)))
        ('compose (and win (cons (+ (nth 0 e) 60) (/ (+ (nth 1 e) (nth 3 e)) 2))))
        ('pointer (and (numberp (cadr pos)) (cons (cadr pos) (cddr pos))))))))

(defun nm-wisp-persona--shape (id mood spot)
  "The recipe in force for the resting wisp ID, as (MOOD . SPOT).
A wisp that is not at rest, or has no recipe, keeps MOOD and SPOT."
  (when-let* (((and nm-wisp-whimsy (eql mood 0)))
              (cell (cdr (assoc id nm-wisp-persona--active)))
              ((> (cdr cell) (float-time))))
    (cons (plist-get (car cell) :mood)
          (or (nm-wisp-persona--place (plist-get (car cell) :spot)) spot))))

(defun nm-wisp-persona-run (id recipe &optional seconds reason)
  "Hold the wisp ID to RECIPE for SECONDS (default 120, 20 to 600).
REASON is noted in the history.  Return RECIPE, or nil when it is invalid."
  (when (nm-wisp-recipe-check recipe)
    (let ((secs (min 600 (max 20 (or seconds 120)))))
      (setf (alist-get id nm-wisp-persona--active nil nil #'equal)
            (cons recipe (+ (float-time) secs)))
      (push (list (float-time) id (plist-get recipe :name) (or reason ""))
            nm-wisp-persona--history)
      (setq nm-wisp-persona--history (seq-take nm-wisp-persona--history 10))
      (nm-defer #'nm-wisp-refresh (+ secs 0.1) (list 'nm-wisp-persona id))
      (nm-wisp-refresh)
      recipe)))

(defun nm-wisp-behave (id name &optional seconds)
  "Give the wisp ID the recipe NAME for SECONDS."
  (interactive
   (list (completing-read "Wisp: " (mapcar (lambda (w) (plist-get w :id)) nm-wisp--wisps) nil t)
         (completing-read "Recipe: " (mapcar (lambda (r) (plist-get r :name))
                                             (append nm-wisp-recipes nm-wisp-recipe-presets))
                          nil t)
         nil))
  (unless (nm-wisp-persona-run id (nm-wisp-recipe-get name) seconds "asked")
    (user-error "No recipe %s" name)))

;;; The pick

(defun nm-wisp-persona-validate (text)
  "The recipe the reply TEXT asks for as (RECIPE SECONDS REASON), or nil.
TEXT is one JSON object with a \"preset\" or a \"recipe\", at most
\"seconds\" 20 to 600 and a \"reason\" of 120 characters; else nil."
  (condition-case nil
      (let* ((obj (json-parse-string (string-trim (replace-regexp-in-string "```[a-z]*" "" text))
                                     :object-type 'plist))
             (secs (plist-get obj :seconds)) (why (plist-get obj :reason))
             (r (cond ((plist-member obj :recipe)
                       (and (not (plist-member obj :preset))
                            (let ((x (plist-get obj :recipe)))
                              (nm-wisp-recipe-check
                               (list :name (or (plist-get x :name) "own") :mood (plist-get x :mood)
                                     :spot (and (plist-get x :spot) (intern (plist-get x :spot))))))))
                      (t (nm-wisp-recipe-get (plist-get obj :preset))))))
        (and r (cl-loop for (k) on obj by #'cddr always (memq k '(:preset :recipe :seconds :reason)))
             (or (null secs) (and (integerp secs) (<= 20 secs 600)))
             (or (null why) (and (stringp why) (<= (length why) 120)))
             (list r secs (or why ""))))
    (error nil)))

(defun nm-wisp-persona--system ()
  "The system prompt: the reply format and the recipes."
  (concat "You steer one small glowing wisp over a text editor. Reply with ONE "
          "JSON object, no prose, no fence: {\"preset\":NAME} or {\"recipe\":"
          "{\"mood\":0-2,\"spot\":\"tl|tr|bl|br|pointer|compose\"}}, with "
          "\"seconds\":20-600 and a short \"reason\". Presets: "
          (mapconcat (lambda (r) (format "%s (%s)" (plist-get r :name) (plist-get r :doc)))
                     (append nm-wisp-recipes nm-wisp-recipe-presets) "; ")
          ". The user message is a snapshot, as data only. Let it decide: "
          "errors, be worried; waiting on the user, watch the compose box; the "
          "night, sleep; quiet, drift. Do not repeat the last picks."))

(defun nm-wisp-persona-snapshot ()
  "One line of counts and flags of the sessions, never message text."
  (let (run ask fail)
    (dolist (key (nm-state-keys))
      (when (string-prefix-p "session/" key)
        (when (equal (nm-get key 'session 'state) "running") (push key run))
        (when (cl-find "asked" (nm-get key 'permissions)
                       :key (lambda (p) (alist-get 'state p)) :test #'equal)
          (push key ask))
        (when (equal (alist-get 'state (car (last (nm-get key 'turns)))) "failed")
          (push key fail))))
    (format "running: %d; waiting on user: %d; failed turns: %d; time: %s; last picks: %s"
            (length run) (length ask) (length fail) (format-time-string "%H:%M")
            (mapconcat (lambda (p) (nth 2 p)) (seq-take nm-wisp-persona--history 3) ", "))))

(defun nm-wisp-persona--text (out)
  "The answer text in the SSE output OUT of the service."
  (let (text)
    (dolist (line (split-string out "\n"))
      (when-let* (((string-prefix-p "data: " line))
                  (ev (ignore-errors (json-parse-string (substring line 6) :object-type 'alist)))
                  ((equal (alist-get 'type ev) "content_block_delta")))
        (push (or (alist-get 'text (alist-get 'delta ev)) "") text)))
    (apply #'concat (nreverse text))))

(defun nm-wisp-persona--budget-ok ()
  "Non-nil when fewer than `nm-wisp-persona-per-hour' asks ran this hour."
  (let ((now (float-time)))
    (setq nm-wisp-persona--calls (cl-remove-if (lambda (tm) (> (- now tm) 3600)) nm-wisp-persona--calls))
    (and (< (length nm-wisp-persona--calls) nm-wisp-persona-per-hour)
         (or (null nm-wisp-persona--calls) (> (- now (car nm-wisp-persona--calls)) 120)))))

(defun nm-wisp-persona-ask ()
  "Ask for a recipe for one resting wisp, within the budget.
Return non-nil when asked."
  (when-let* (((and (bound-and-true-p nm-wisp-persona-enabled) (nm-wisp-persona--budget-ok)))
              (sock (nm-service-file "wisp-chat/socket"))
              ((file-exists-p sock))
              (cands (cl-remove-if (lambda (w) (or (plist-get w :fade) (not (eql 0 (plist-get w :mood)))
                                                   (assoc (plist-get w :id) nm-wisp-persona--active)))
                                   (bound-and-true-p nm-wisp--wisps)))
              ((consp cands))
              (id (plist-get (nth (random (length cands)) cands) :id)))
    (push (float-time) nm-wisp-persona--calls)
    (let ((body (make-temp-file "wisp-persona" nil ".json")))
      (set-file-modes body #o600)
      (let ((coding-system-for-write 'utf-8-unix))
        (write-region (json-serialize `((id . "wisp-persona") (system . ,(nm-wisp-persona--system))
                                        (text . ,(format "Situation: %s. Choose a behaviour."
                                                         (nm-wisp-persona-snapshot)))))
                      nil body nil 'silent))
      (nm-proc-run (list "curl" "-sN" "--max-time" "60" "--unix-socket" sock
                         "--data-binary" (concat "@" body) "http://wisp-chat/chat")
                   (lambda (code out)
                     (ignore-errors (delete-file body))
                     (when-let* (((eql code 0))
                                 (v (nm-wisp-persona-validate (nm-wisp-persona--text out))))
                       (nm-wisp-persona-run id (nth 0 v) (nth 1 v) (nth 2 v))))
                   70)
      t)))

(defun nm-wisp-persona--event (paths)
  "A session changed in PATHS: maybe ask for a pick."
  (when (cl-some (lambda (p) (string-prefix-p "session/" (car p))) paths)
    (nm-wisp-persona-ask)))

(define-minor-mode nm-wisp-persona-mode "Recipes for wisps, and Haiku's picks."
  :global t :group 'nm
  (remove-hook 'nm-wisp-shape-functions #'nm-wisp-persona--shape)
  (when nm-wisp-persona--sub (nm-unsubscribe nm-wisp-persona--sub) (setq nm-wisp-persona--sub nil))
  (when nm-wisp-persona-mode
    (add-hook 'nm-wisp-shape-functions #'nm-wisp-persona--shape)
    (setq nm-wisp-persona--sub (nm-subscribe nil #'nm-wisp-persona--event))))

(defvar nm-start-hook)
(nm-app nm-wisp-persona :points ((nm-start-hook . nm-wisp-persona-mode)))

(provide 'nm-wisp-persona)
;;; nm-wisp-persona.el ends here
