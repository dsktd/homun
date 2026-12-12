;;; neomoon-wisp-recipe.el --- A small programmable behaviour language for wisps -*- lexical-binding: t -*-
;; SPDX-License-Identifier: Unlicense

;; A recipe is data, never code: a plist (or the same thing as a JSON object) with a name, optional
;; :when triggers and a :do step.  A step is a move with bounded parameters or a combinator
;; (seq, loop, choose).  `neomoon-wisp-recipe-check' is the strict validator: an unknown key, a
;; wrong type or a value out of range signals `neomoon-wisp-recipe-invalid'.  Nothing is evaluated.
;; A small interpreter steps a running recipe on `neomoon-sched' ticks and drives the wisp's
;; existing moves (`neomoon-wisp--move', `neomoon-wisp--push-b'), a few pushes a second at most.
;; The presets are in neomoon-wisp-presets.el; the user's own recipes are read from
;; `neomoon-wisp-recipe-user-file' through the same validator.  The language is described in the
;; skill's reference/wisps.md ("Wisp recipes").

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'seq)
(require 'subr-x)
(require 'neomoon-sched)
(require 'neomoon-events)
(require 'neomoon-api)
(require 'neomoon-wisp-presets)

(eval-when-compile (require 'neomoon-wisp))     ; the macro `neomoon-wisp--because'
(declare-function neomoon-wisp-cause "neomoon-wisp")
(declare-function neomoon-wisp--move "neomoon-wisp")
(declare-function neomoon-wisp--push-b "neomoon-wisp")
(declare-function neomoon-wisp--now "neomoon-wisp")
(declare-function neomoon-wisp--gap "neomoon-wisp")
(declare-function neomoon-wisp--pointer "neomoon-wisp")
(declare-function neomoon-wisp--clamp "neomoon-wisp")
(declare-function neomoon-wisp--at "neomoon-wisp")
(declare-function neomoon-wisp--windows "neomoon-wisp")
(declare-function neomoon-wisp--corner "neomoon-wisp")
(declare-function neomoon-wisp--find "neomoon-wisp")
(declare-function neomoon-wisp--frame-size "neomoon-wisp")
(declare-function neomoon-wisp--roam-start "neomoon-wisp")
(declare-function neomoon-usage-data "neomoon-usage")
(declare-function neomoon-usage--first-exhaustion "neomoon-usage")
(defvar neomoon-wisp--wisps)
(defvar neomoon-wisp--held)
(defvar neomoon-wisp--play)

(defgroup neomoon-wisp-recipe nil "Wisp behaviour recipes." :group 'neomoon-wisp)

(defcustom neomoon-wisp-recipe-reflexes '("celebrator" "worried")
  "Names of recipes with :when that start by themselves when a trigger holds."
  :type '(repeat string) :group 'neomoon-wisp-recipe)
(defcustom neomoon-wisp-recipe-user-file (expand-file-name "neomoon-wisp-recipes.eld" user-emacs-directory)
  "A file with a list of the user's own recipes, checked like the presets."
  :type 'file :group 'neomoon-wisp-recipe)

(define-error 'neomoon-wisp-recipe-invalid "Invalid wisp recipe")

;;;; The language

(defconst neomoon-wisp-recipe--targets
  '(("window" (:n :req int 0 7)) ("line" (:n :req int 1 100000)) ("point") ("pointer")
    ("agent" (:n 0 int 0 3)) ("board-row" (:n 0 int 0 40))
    ("corner" (:c :req enum "tl" "tr" "bl" "br"))
    ("frame" (:x :req num 0 1) (:y :req num 0 1)))
  "Where a move may go: each a name, then its parameters as (KEY DEFAULT TYPE...).")

(defconst neomoon-wisp-recipe--moves
  '(("fly-to" (:to :req target) (:style "mission" enum "mission" "glide"))
    ("hover" (:s 3 num 0.5 120) (:bob 6 num 0 40))
    ("orbit" (:r 60 num 10 300) (:s 6 num 0.5 120))
    ("wander" (:amp 120 num 10 400) (:s 10 num 1 300))
    ("dart" (:px 140 num 20 400))
    ("peer" (:at :req target) (:s 3 num 0.5 60))
    ("pulse" (:pattern "single" enum "single" "double" "triple" "heartbeat" "slow" "flicker"))
    ("flee-pointer" (:px 180 num 40 500) (:s 8 num 1 120))
    ("approach-pointer" (:px 60 num 0 400) (:s 8 num 1 120))
    ("follow-agent" (:n 0 int 0 3) (:s 15 num 1 300))
    ("sleep" (:s 30 num 1 600))
    ("tint" (:hue 0 num -90 90))
    ("spring" (:f 2 num 0.2 8) (:zeta 0.6 num 0.1 2))
    ("wait" (:s 1 num 0 300))
    ("seq" (:steps :req steps))
    ("loop" (:n :req int 1 100) (:do :req step))
    ("choose" (:options :req options)))
  "The moves and combinators: a name, then (KEY DEFAULT TYPE...) each.")

(defconst neomoon-wisp-recipe--triggers
  '(("idle" (:s 30 num 5 3600)) ("tool-call") ("error") ("agent-start") ("agent-end") ("mention")
    ("pointer-near" (:px 150 num 20 600)) ("pointer-far" (:px 400 num 100 2000))
    ("time-of-day" (:from :req int 0 23) (:to :req int 1 24))
    ("budget-pace" (:is :req enum "over" "under"))
    ("mood" (:is :req name)))
  "The triggers: each a name, then its parameters.")

(defconst neomoon-wisp-recipe--meta
  '((:name "adhoc" name) (:doc "" doc) (:when nil triggers) (:for "any" enum "any" "manager" "agent")
    (:prio 1 int 0 9) (:max 120 num 5 600) (:cooldown 30 num 0 3600) (:do :req step))
  "The keys of a recipe.")

(defconst neomoon-wisp-recipe--max-nodes 64 "Most steps in a recipe.")
(defconst neomoon-wisp-recipe--max-depth 6 "Deepest nesting of steps.")
(defvar neomoon-wisp-recipe--nodes 0)
(defvar neomoon-wisp-recipe--depth 0)

;;;; The validator

(defun neomoon-wisp-recipe--fail (fmt &rest args)
  (signal 'neomoon-wisp-recipe-invalid (list (apply #'format fmt args))))

(defun neomoon-wisp-recipe--fields (obj what spec)
  "OBJ as a plist checked against SPEC, defaults filled.
SPEC is a list of (KEY DEFAULT TYPE...)."
  (unless (and (proper-list-p obj) (cl-evenp (length obj))
               (cl-loop for (k) on obj by #'cddr always (keywordp k)))
    (neomoon-wisp-recipe--fail "%s is not an object" what))
  (let ((keys (cl-loop for (k) on obj by #'cddr collect k)))
    (unless (= (length keys) (length (delete-dups (copy-sequence keys))))
      (neomoon-wisp-recipe--fail "%s: a key twice" what))
    (dolist (k keys)
      (unless (assq k spec) (neomoon-wisp-recipe--fail "%s: unknown key %s" what k))))
  (cl-loop for (key default . type) in spec
           for found = (plist-member obj key)
           append (cond (found (list key (neomoon-wisp-recipe--value (cadr found) type (format "%s %s" what key))))
                        ((eq default :req) (neomoon-wisp-recipe--fail "%s: %s is required" what key))
                        (t (list key default)))))

(defun neomoon-wisp-recipe--list-of (v what lo hi check)
  "V, a list of LO to HI items each passed through CHECK."
  (unless (and (proper-list-p v) (<= lo (length v) hi))
    (neomoon-wisp-recipe--fail "%s: needs %d to %d items" what lo hi))
  (mapcar check v))

(defun neomoon-wisp-recipe--value (v type what)
  "V checked as TYPE, a list like (num LO HI); V itself or its normal form."
  (pcase type
    (`(num ,lo ,hi) (if (and (numberp v) (<= lo v hi)) v
                      (neomoon-wisp-recipe--fail "%s: not a number from %s to %s" what lo hi)))
    (`(int ,lo ,hi) (if (and (integerp v) (<= lo v hi)) v
                      (neomoon-wisp-recipe--fail "%s: not an integer from %s to %s" what lo hi)))
    (`(enum . ,choices) (if (and (stringp v) (member v choices)) v
                          (neomoon-wisp-recipe--fail "%s: not one of %s" what (string-join choices ", "))))
    (`(name) (if (and (stringp v) (string-match-p "\\`[a-z][a-z0-9-]\\{0,31\\}\\'" v)) v
               (neomoon-wisp-recipe--fail "%s: not a name (a-z, 0-9, -)" what)))
    (`(doc) (if (and (stringp v) (<= (length v) 160) (not (string-match-p "\n" v))) v
              (neomoon-wisp-recipe--fail "%s: not a line of 160 characters at most" what)))
    (`(target) (neomoon-wisp-recipe--target v what))
    (`(step) (neomoon-wisp-recipe--step v))
    (`(steps) (neomoon-wisp-recipe--list-of v what 1 16 #'neomoon-wisp-recipe--step))
    (`(options)
     (neomoon-wisp-recipe--list-of
      v what 1 8
      (lambda (o) (neomoon-wisp-recipe--fields o "option" '((:w 1 int 1 100) (:do :req step))))))
    (`(triggers)
     (neomoon-wisp-recipe--list-of v what 0 4 #'neomoon-wisp-recipe--trigger))))

(defun neomoon-wisp-recipe--tagged (obj key table what)
  "OBJ checked as one entry of TABLE named by its KEY."
  (let* ((name (and (proper-list-p obj) (plist-get obj key))) (spec (and (stringp name) (assoc name table))))
    (unless spec (neomoon-wisp-recipe--fail "%s: unknown %S" what name))
    (neomoon-wisp-recipe--fields obj name (cons (list key :req 'enum name) (cdr spec)))))

(defun neomoon-wisp-recipe--target (obj what)
  (neomoon-wisp-recipe--tagged obj :at neomoon-wisp-recipe--targets (format "%s target" what)))

(defun neomoon-wisp-recipe--trigger (obj)
  (neomoon-wisp-recipe--tagged obj :on neomoon-wisp-recipe--triggers "trigger"))

(defun neomoon-wisp-recipe--step (obj)
  (when (> (cl-incf neomoon-wisp-recipe--nodes) neomoon-wisp-recipe--max-nodes)
    (neomoon-wisp-recipe--fail "more than %d steps" neomoon-wisp-recipe--max-nodes))
  (when (> neomoon-wisp-recipe--depth neomoon-wisp-recipe--max-depth)
    (neomoon-wisp-recipe--fail "steps nested deeper than %d" neomoon-wisp-recipe--max-depth))
  (let ((neomoon-wisp-recipe--depth (1+ neomoon-wisp-recipe--depth)))
    (neomoon-wisp-recipe--tagged obj :move neomoon-wisp-recipe--moves "step")))

(defun neomoon-wisp-recipe-check (obj)
  "OBJ, a recipe plist, validated and with its defaults filled; else signal.
Signals `neomoon-wisp-recipe-invalid' with the reason."
  (let ((neomoon-wisp-recipe--nodes 0) (neomoon-wisp-recipe--depth 0))
    (neomoon-wisp-recipe--fields obj "recipe" neomoon-wisp-recipe--meta)))

(defun neomoon-wisp-recipe--strip (text)
  "TEXT without a surrounding Markdown code fence and blanks."
  (let ((s (string-trim text)))
    (if (string-match "\\````[a-z]*\n\\(\\(?:.\\|\n\\)*?\\)\n?```\\'" s) (match-string 1 s) s)))

(defun neomoon-wisp-recipe-from-json (text)
  "The recipe the JSON TEXT holds, validated; else signal."
  (cl-check-type text string)
  (let ((obj (condition-case nil
                 (json-parse-string (neomoon-wisp-recipe--strip text) :object-type 'plist :array-type 'list)
               (error (neomoon-wisp-recipe--fail "not JSON")))))
    (neomoon-wisp-recipe-check obj)))

;;;; The registry

(defvar neomoon-wisp-recipe--table nil "Alist of name and recipe: the presets, then the user's.")

(defun neomoon-wisp-recipe--read-user ()
  "The recipes of the user file as data; nil when there is none."
  (when (file-readable-p neomoon-wisp-recipe-user-file)
    (condition-case err
        (with-temp-buffer
          (insert-file-contents neomoon-wisp-recipe-user-file)
          (setq-local read-eval nil)
          (read (current-buffer)))
      (error (message "wisp recipes: %s: %s" neomoon-wisp-recipe-user-file (error-message-string err)) nil))))

(defun neomoon-wisp-recipe-load ()
  "Build the table from the presets and the user's file.
Invalid recipes are reported and skipped."
  (setq neomoon-wisp-recipe--table nil)
  (dolist (raw (append neomoon-wisp-presets (neomoon-wisp-recipe--read-user)))
    (condition-case err
        (let ((r (neomoon-wisp-recipe-check raw)))
          (setf (alist-get (plist-get r :name) neomoon-wisp-recipe--table nil nil #'equal) r))
      (neomoon-wisp-recipe-invalid (message "wisp recipe skipped: %s" (cadr err)))))
  (setq neomoon-wisp-recipe--table (nreverse neomoon-wisp-recipe--table)))

(defun neomoon-wisp-recipe-get (name)
  "The recipe called NAME, or nil."
  (unless neomoon-wisp-recipe--table (neomoon-wisp-recipe-load))
  (cdr (assoc name neomoon-wisp-recipe--table)))

(defun neomoon-wisp-recipe-resolve (text)
  "The recipe TEXT names (a preset) or holds (a JSON object); else signal."
  (let ((s (string-trim text)))
    (if (string-prefix-p "{" (neomoon-wisp-recipe--strip s))
        (neomoon-wisp-recipe-from-json s)
      (or (neomoon-wisp-recipe-get s)
          (neomoon-wisp-recipe--fail "no preset %S (known: %s)" s
                                     (string-join (mapcar #'car neomoon-wisp-recipe--table) ", "))))))

;;;; Where a move goes

(defun neomoon-wisp-recipe--spot (target)
  "The frame pixel (X . Y) of TARGET, a checked target plist, or nil."
  (pcase (plist-get target :at)
    ("window" (when-let* ((wins (neomoon-wisp--windows))
                          (win (nth (mod (plist-get target :n) (length wins)) wins)))
                (pcase-let ((`(,l ,top ,r ,bot) (window-inside-pixel-edges win)))
                  (cons (/ (+ l r) 2) (/ (+ top bot) 2)))))
    ("line" (let ((win (selected-window)) (n (plist-get target :n)))
              (neomoon-wisp--at win (with-current-buffer (window-buffer win)
                                      (save-excursion (goto-char (point-min)) (forward-line (1- n)) (point))))))
    ("point" (neomoon-wisp--at (selected-window) (window-point)))
    ("pointer" (neomoon-wisp--pointer))
    ("agent" (plist-get (nth (plist-get target :n) (neomoon-wisp-recipe--agents)) :to))
    ("board-row" (when-let* ((win (get-buffer-window "*claude-board*")))
                   (with-current-buffer (window-buffer win)
                     (let ((at (window-start win)) (end (window-end win t)) (n (plist-get target :n)) spot)
                       (while (and at (< at end) (not spot))
                         (when (get-text-property at 'claude-board-task)
                           (if (> n 0) (cl-decf n)
                             (setq spot (neomoon-wisp--at win (save-excursion (goto-char at) (line-end-position))))))
                         (setq at (next-single-property-change at 'claude-board-task nil end)))
                       spot))))
    ("corner" (let* ((c (plist-get target :c)) (size (neomoon-wisp--frame-size)))
                (cons (if (string-suffix-p "l" c) 70 (- (car size) 70))
                      (if (string-prefix-p "t" c) 70 (- (cdr size) 70)))))
    ("frame" (let ((size (neomoon-wisp--frame-size)))
               (cons (round (* (plist-get target :x) (car size))) (round (* (plist-get target :y) (cdr size))))))))

(defun neomoon-wisp-recipe--agents ()
  "The live wisps of agents, in slot order."
  (sort (seq-filter (lambda (w) (and (plist-get w :agent) (not (plist-get w :fade)))) neomoon-wisp--wisps)
        (lambda (a b) (< (plist-get a :slot) (plist-get b :slot)))))

(defun neomoon-wisp-recipe--go (w spot mv)
  "Fly wisp W to SPOT (clamped) in movement MV; nil when there is no SPOT."
  (when spot
    (let* ((q (neomoon-wisp--clamp spot)) (to (cons (round (car q)) (round (cdr q)))))
      ;; the same place again (a steady hover re-issued each tick) restarts nothing
      (unless (and (equal to (plist-get w :to)) (eql mv (plist-get w :mv)))
        (neomoon-wisp--because 'recipe (format "%s: a step" (plist-get (plist-get (plist-get w :persona) :recipe) :name))
          (neomoon-wisp--move w to mv)))
      t)))

(defun neomoon-wisp-recipe--toward (from to stop)
  "The point on the line from FROM to TO that is STOP pixels short of TO."
  (let* ((gap (max 1.0 (neomoon-wisp--gap from to))) (k (max 0.0 (/ (- gap stop) gap))))
    (cons (+ (car from) (* k (- (car to) (car from)))) (+ (cdr from) (* k (- (cdr to) (cdr from)))))))

(defun neomoon-wisp-recipe--away (w p dist)
  "A point that puts wisp W DIST pixels from the point P, on the line through both."
  (let* ((to (plist-get w :to)) (gap (max 1.0 (neomoon-wisp--gap p to))) (k (/ dist gap)))
    (cons (+ (car p) (* k (- (car to) (car p)))) (+ (cdr p) (* k (- (cdr to) (cdr p)))))))

;;;; Running a recipe

(defconst neomoon-wisp-recipe--flight 1.2 "Seconds a flight takes before the next step.")
(defconst neomoon-wisp-recipe--pulses
  '(("single" 0) ("double" 0 0.3) ("triple" 0 0.3 0.6) ("heartbeat" 0 0.25 1.2 1.45)
    ("slow" 0 1.2) ("flicker" 0 0.1 0.2 0.35 0.5))
  "Pulse patterns: the seconds after the step at which the wisp pulses.")
(defconst neomoon-wisp-recipe--tick 0.6 "Seconds between two ticks of the interpreter.")

(defun neomoon-wisp-recipe--rotate-hue (rgb degrees)
  "RGB (a vector of three floats) with its hue turned DEGREES."
  (let* ((a (* degrees (/ float-pi 180.0))) (c (cos a)) (s (sin a))
         (r (aref rgb 0)) (g (aref rgb 1)) (b (aref rgb 2)))
    (cl-flet ((clamp (x) (max 0.0 (min 1.0 x))))
      (vector (clamp (+ (* r (+ 0.213 (* c 0.787) (* s -0.213))) (* g (+ 0.715 (* c -0.715) (* s -0.715)))
                        (* b (+ 0.072 (* c -0.072) (* s 0.928)))))
              (clamp (+ (* r (+ 0.213 (* c -0.213) (* s 0.143))) (* g (+ 0.715 (* c 0.285) (* s 0.140)))
                        (* b (+ 0.072 (* c -0.072) (* s -0.283)))))
              (clamp (+ (* r (+ 0.213 (* c -0.213) (* s -0.787))) (* g (+ 0.715 (* c -0.715) (* s 0.715)))
                        (* b (+ 0.072 (* c 0.928) (* s 0.072)))))))))

(defun neomoon-wisp-recipe--pick (options)
  "One of OPTIONS (plists with :w) by weight."
  (let ((n (random (apply #'+ (mapcar (lambda (o) (plist-get o :w)) options)))))
    (seq-find (lambda (o) (< (cl-decf n (plist-get o :w)) 0)) options)))

(defun neomoon-wisp-recipe--act (w st step now)
  "Run the primitive STEP for wisp W in state ST at NOW.
Return the seconds it takes, or nil when instant."
  (let ((move (plist-get step :move)) (p (lambda (k) (plist-get step k))) (to (plist-get w :to)))
    (unless (member move '("pulse" "tint" "spring")) (plist-put st :cont nil))
    (pcase move
      ("fly-to" (when (neomoon-wisp-recipe--go w (neomoon-wisp-recipe--spot (funcall p :to))
                                               (if (equal (funcall p :style) "glide") 6 2))
                  neomoon-wisp-recipe--flight))
      ("peer" (let ((spot (neomoon-wisp-recipe--spot (funcall p :at))))
                (neomoon-wisp-recipe--go w (and spot (neomoon-wisp-recipe--toward to spot 45)) 2)
                (+ neomoon-wisp-recipe--flight (funcall p :s))))
      ("dart" (let* ((a (* 2 float-pi (/ (random 1000) 1000.0))) (d (funcall p :px)))
                (neomoon-wisp-recipe--go w (cons (+ (car to) (* d (cos a))) (+ (cdr to) (* d 0.7 (sin a)))) 2)
                0.6))
      ("hover" (plist-put st :cont (list :kind 'bob :c to :amp (funcall p :bob) :at now)) (funcall p :s))
      ("orbit" (plist-put st :cont (list :kind 'orbit :c to :r (funcall p :r) :at now)) (funcall p :s))
      ("wander" (plist-put st :cont (list :kind 'wander :c to :amp (funcall p :amp) :at now)) (funcall p :s))
      ("flee-pointer" (plist-put st :cont (list :kind 'flee :px (funcall p :px))) (funcall p :s))
      ("approach-pointer" (plist-put st :cont (list :kind 'approach :px (funcall p :px))) (funcall p :s))
      ("follow-agent" (plist-put st :cont (list :kind 'follow :n (funcall p :n))) (funcall p :s))
      ("pulse" (plist-put st :pulses
                          (append (plist-get st :pulses)
                                  (mapcar (lambda (d) (+ now d)) (cdr (assoc (funcall p :pattern) neomoon-wisp-recipe--pulses)))))
       nil)
      ("sleep" (plist-put st :cont nil) (plist-put w :resting t) (funcall p :s))
      ("tint" (unless (plist-get st :rgb0) (plist-put st :rgb0 (plist-get w :rgb)))
       (plist-put w :rgb (neomoon-wisp-recipe--rotate-hue (plist-get st :rgb0) (funcall p :hue)))
       (neomoon-wisp--push-b w) nil)
      ("spring" (plist-put w :spring (list (funcall p :f) (funcall p :zeta))) nil)
      ("wait" (plist-put st :cont nil) (funcall p :s)))))

(defun neomoon-wisp-recipe--next (w st now)
  "Run the next step of ST; nil when the recipe has no step left."
  (let ((stack (plist-get st :stack)))
    (when stack
      (let ((fr (car stack)))
        (pcase (car fr)
          ('steps
           (if (cdr fr)
               (let ((step (cadr fr)))
                 (setcdr fr (cddr fr))
                 (pcase (plist-get step :move)
                   ("seq" (plist-put st :stack (cons (cons 'steps (copy-sequence (plist-get step :steps))) (plist-get st :stack))))
                   ("loop" (plist-put st :stack (cons (list 'loop (plist-get step :n) (plist-get step :do)) (plist-get st :stack))))
                   ("choose" (plist-put st :stack (cons (list 'steps (plist-get (neomoon-wisp-recipe--pick (plist-get step :options)) :do))
                                                        (plist-get st :stack))))
                   (_ (when-let* ((secs (neomoon-wisp-recipe--act w st step now)))
                        (plist-put st :wake (+ now secs))))))
             (plist-put st :stack (cdr stack))))
          ('loop
           (if (> (nth 1 fr) 0)
               (progn (setcar (cdr fr) (1- (nth 1 fr)))
                      (plist-put st :stack (cons (list 'steps (nth 2 fr)) stack)))
             (plist-put st :stack (cdr stack)))))
        t))))

(defun neomoon-wisp-recipe--continuous (w st now)
  "Keep up the continuous behaviour of ST (a bob, an orbit, a flight...)."
  (when-let* ((c (plist-get st :cont)) (kind (plist-get c :kind)))
    (let ((to (plist-get w :to)) (ptr (neomoon-wisp--pointer)) (c0 (plist-get c :c)) (t0 (- now (or (plist-get c :at) now))))
      (pcase kind
        ('bob (when (> (plist-get c :amp) 0)
                (neomoon-wisp-recipe--go w (cons (car c0) (+ (cdr c0) (* (plist-get c :amp) (sin (* 1.7 t0))))) 0)))
        ('orbit (neomoon-wisp-recipe--go w (cons (+ (car c0) (* (plist-get c :r) (cos (/ (* 2 float-pi t0) 6.0))))
                                                 (+ (cdr c0) (* (plist-get c :r) 0.7 (sin (/ (* 2 float-pi t0) 6.0)))))
                                         0))
        ('wander (let ((a (plist-get c :amp)))
                   (neomoon-wisp-recipe--go w (cons (+ (car c0) (* a (sin (* 0.7 t0))) (* 0.1 a (- (random 21) 10) 0.1))
                                                    (+ (cdr c0) (* a 0.6 (cos (* 0.43 t0)))))
                                            6)))
        ('flee (when (and ptr (< (neomoon-wisp--gap ptr to) (plist-get c :px)))
                 (neomoon-wisp-recipe--go w (neomoon-wisp-recipe--away w ptr (+ 120 (plist-get c :px))) 2)))
        ('approach (when (and ptr (> (neomoon-wisp--gap ptr to) (+ 20 (plist-get c :px))))
                     (neomoon-wisp-recipe--go w (neomoon-wisp-recipe--toward to ptr (plist-get c :px)) 2)))
        ('follow (when-let* ((a (nth (plist-get c :n) (neomoon-wisp-recipe--agents)))
                             (spot (plist-get a :to))
                             ((> (neomoon-wisp--gap spot to) 40)))
                   (neomoon-wisp-recipe--go w (cons (+ (car spot) 30) (- (cdr spot) 30)) 2)))))))

(defun neomoon-wisp-recipe--end (w &optional replaced)
  "Stop the recipe of wisp W: its colour, spring and rest go back to normal.
It is noted as a cause unless another recipe REPLACED it."
  (when-let* ((st (plist-get w :persona)))
    (unless replaced
      (neomoon-wisp-cause w 'recipe (format "%s: ended" (plist-get (plist-get st :recipe) :name))))
    (when (plist-get st :rgb0) (plist-put w :rgb (plist-get st :rgb0)) (neomoon-wisp--push-b w))
    (plist-put w :spring nil)
    (plist-put w :resting nil)
    (plist-put w :last-recipe (plist-get (plist-get st :recipe) :name))
    (plist-put w :persona nil)
    (when (equal (plist-get w :id) "manager") (neomoon-wisp--roam-start))))

(defun neomoon-wisp-recipe--advance (w now)
  "Step the recipe of wisp W at NOW.
Due steps and pulses run, the continuous behaviour goes on, the end comes."
  (let ((st (plist-get w :persona)))
    (when (plist-get st :recipe)
      (let ((due (seq-filter (lambda (tm) (<= tm now)) (plist-get st :pulses))))
        (when due
          (plist-put st :pulses (seq-remove (lambda (tm) (<= tm now)) (plist-get st :pulses)))
          (plist-put w :pulse (neomoon-wisp--now))
          (neomoon-wisp--push-b w)))
      (cond ((> now (plist-get st :until)) (neomoon-wisp-recipe--end w))
            ((>= now (plist-get st :wake))
             (let ((n 0) more)
               (while (and (< n 200) (<= (plist-get st :wake) now) (setq more (neomoon-wisp-recipe--next w st now)))
                 (cl-incf n))
               (if more (when (> (plist-get st :wake) now) (neomoon-wisp-recipe--continuous w st now))
                 (if (> (plist-get st :wake) now) nil (neomoon-wisp-recipe--end w)))))
            (t (neomoon-wisp-recipe--continuous w st now))))))

(defun neomoon-wisp-recipe--tick ()
  "Step every wisp that runs a recipe; stop ticking when none does."
  (let ((now (float-time)))
    (dolist (w neomoon-wisp--wisps)
      (when (plist-get (plist-get w :persona) :recipe)
        (cond ((plist-get w :fade) (neomoon-wisp-recipe--end w))
              ((or neomoon-wisp--held neomoon-wisp--play))
              (t (neomoon-wisp-recipe--advance w now)))))
    (unless (seq-some (lambda (w) (plist-get (plist-get w :persona) :recipe)) neomoon-wisp--wisps)
      (neomoon-sched-cancel 'wisp-recipe-tick))))

(defun neomoon-wisp-recipe-run (w recipe &optional source reason)
  "Give wisp W the checked RECIPE now, ending any it ran; SOURCE names who asked.
REASON is a few words on why; it is noted as the cause, a `reflex', `haiku'
or `api' one by SOURCE."
  (neomoon-wisp-recipe--end w t)
  (neomoon-wisp-cause w (pcase source ('reflex 'reflex) ('persona 'haiku) (_ 'api))
                      (if (and reason (not (string-empty-p reason)))
                          (format "%s: %s" (plist-get recipe :name) reason)
                        (format "%s" (plist-get recipe :name))))
  (let ((now (float-time)))
    (plist-put w :persona (list :recipe recipe :source source :prio (plist-get recipe :prio)
                                :stack (list (list 'steps (plist-get recipe :do)))
                                :wake now :until (+ now (plist-get recipe :max))
                                :pulses nil :cont nil :rgb0 nil))
    (neomoon-sched-every neomoon-wisp-recipe--tick #'neomoon-wisp-recipe--tick 'wisp-recipe-tick :always t)
    (neomoon-wisp-recipe--advance w now)
    recipe))

(defun neomoon-wisp-recipe-stop (&optional w)
  "End the recipe of wisp W, or of every wisp."
  (dolist (x (if w (list w) neomoon-wisp--wisps)) (neomoon-wisp-recipe--end x))
  (unless w (neomoon-sched-cancel 'wisp-recipe-tick)))

;;;; Triggers

(defvar neomoon-wisp-recipe--fired (make-hash-table :test 'equal) "\"id/recipe\" to the time it last started.")

(defun neomoon-wisp-recipe--state-holds-p (trigger w now)
  "Whether the state TRIGGER holds for wisp W at NOW.
State triggers: idle, pointer-near/far, time-of-day, budget-pace, mood."
  (let ((ptr (neomoon-wisp--pointer)) (to (plist-get w :to)))
    (pcase (plist-get trigger :on)
      ("idle" (>= (- now (or (plist-get w :seen) now)) (plist-get trigger :s)))
      ("pointer-near" (and ptr to (< (neomoon-wisp--gap ptr to) (plist-get trigger :px))))
      ("pointer-far" (and ptr to (> (neomoon-wisp--gap ptr to) (plist-get trigger :px))))
      ("time-of-day" (let ((h (string-to-number (format-time-string "%H" now))) (a (plist-get trigger :from))
                           (b (plist-get trigger :to)))
                       (if (< a b) (and (>= h a) (< h b)) (or (>= h a) (< h b)))))
      ("budget-pace" (let ((over (and (fboundp 'neomoon-usage-data)
                                      (neomoon-usage--first-exhaustion (neomoon-usage-data) now))))
                       (eq (and over t) (equal (plist-get trigger :is) "over"))))
      ("mood" (equal (plist-get w :last-recipe) (plist-get trigger :is))))))

(defun neomoon-wisp-recipe--start-p (recipe w now)
  "Whether RECIPE may start on wisp W at NOW.
It needs the right kind of wisp, no cooldown and a higher priority than W's run."
  (let ((running (plist-get w :persona)) (key (format "%s/%s" (plist-get w :id) (plist-get recipe :name))))
    (and (not (plist-get w :fade))
         (pcase (plist-get recipe :for)
           ("manager" (equal (plist-get w :id) "manager")) ("agent" (plist-get w :agent)) (_ t))
         (>= (- now (gethash key neomoon-wisp-recipe--fired 0.0)) (plist-get recipe :cooldown))
         (or (not running) (> (plist-get recipe :prio) (or (plist-get running :prio) 0))))))

(defun neomoon-wisp-recipe--reflexes ()
  "The enabled recipes that have triggers."
  (delq nil (mapcar (lambda (n) (when-let* ((r (neomoon-wisp-recipe-get n))) (and (plist-get r :when) r)))
                    neomoon-wisp-recipe-reflexes)))

(defun neomoon-wisp-recipe--maybe (recipe w now &optional reason)
  "Start RECIPE on W when it may, for REASON (a few words on its trigger)."
  (when (neomoon-wisp-recipe--start-p recipe w now)
    (puthash (format "%s/%s" (plist-get w :id) (plist-get recipe :name)) now neomoon-wisp-recipe--fired)
    (neomoon-wisp-recipe-run w recipe 'reflex reason)))

(defconst neomoon-wisp-recipe--trigger-words
  '(("tool-call" . "agent called a tool") ("error" . "an error") ("agent-start" . "agent started")
    ("agent-end" . "agent ended ok") ("mention" . "a talk was opened")
    ("idle" . "idle") ("pointer-near" . "pointer came near") ("pointer-far" . "pointer went far")
    ("time-of-day" . "time of day") ("budget-pace" . "budget pace") ("mood" . "mood"))
  "A trigger's name -> the words of a reflex's cause.")

(defun neomoon-wisp-recipe-fire (kind &optional id)
  "An event of KIND happened to wisp ID.
KIND is tool-call, error, agent-start, agent-end or mention.
Every enabled recipe with that trigger starts on that wisp (the
manager's without ID)."
  (when-let* ((w (neomoon-wisp--find (or id "manager"))) (now (float-time)))
    (dolist (r (neomoon-wisp-recipe--reflexes))
      (when (seq-some (lambda (tr) (equal (plist-get tr :on) kind)) (plist-get r :when))
        (neomoon-wisp-recipe--maybe r w now (cdr (assoc kind neomoon-wisp-recipe--trigger-words)))))))

(defun neomoon-wisp-recipe--watch ()
  "Poll the state triggers of the enabled recipes."
  (let ((now (float-time)))
    (dolist (r (neomoon-wisp-recipe--reflexes))
      (dolist (w neomoon-wisp--wisps)
        (when (and (seq-some (lambda (tr) (neomoon-wisp-recipe--state-holds-p tr w now))
                             (seq-filter (lambda (tr) (member (plist-get tr :on) '("idle" "pointer-near" "pointer-far" "time-of-day" "budget-pace" "mood")))
                                         (plist-get r :when))))
          (neomoon-wisp-recipe--maybe
           r w now
           (cdr (assoc (plist-get (seq-find (lambda (tr) (neomoon-wisp-recipe--state-holds-p tr w now))
                                            (plist-get r :when))
                                  :on)
                       neomoon-wisp-recipe--trigger-words))))))))

(defun neomoon-wisp-recipe-event (event)
  "Fire the triggers EVENT (a plist of the event log) stands for."
  (let* ((kind (plist-get event :kind)) (data (plist-get event :data))
         (id (format "%s" (or (plist-get data :agent) (plist-get event :key))))
         (id (if (or (plist-get data :main) (not (neomoon-wisp--find id))) "manager" id))
         (failed (not (member (plist-get data :status) '(nil "" "done")))))
    (pcase kind
      ("tool.start" (neomoon-wisp-recipe-fire "tool-call" id))
      ("agent.start" (neomoon-wisp-recipe-fire "agent-start" id))
      ("agent.end" (neomoon-wisp-recipe-fire (if failed "error" "agent-end") id))
      ((or "patch.refused" "patch.rollback") (neomoon-wisp-recipe-fire "error")))))

(defvar neomoon-wisp-talk-functions)

(defun neomoon-wisp-recipe--mention (id)
  "The user opened a talk with wisp ID."
  (neomoon-wisp-recipe-fire "mention" id))

(defun neomoon-wisp-recipe-start ()
  "Load the recipes and listen for the triggers."
  (neomoon-wisp-recipe-load)
  (neomoon-events-subscribe 'neomoon-wisp-recipe #'neomoon-wisp-recipe-event)
  (add-hook 'neomoon-wisp-talk-functions #'neomoon-wisp-recipe--mention)
  (neomoon-sched-every 3.0 #'neomoon-wisp-recipe--watch 'wisp-recipe-watch))

;;;; The API

(neomoon-api-define "wisp behave" "Steer wisp ID now: RECIPE is a preset name, a JSON recipe object, or none to stop. Checked by the recipe validator, never evaluated; see the skill's reference/wisps.md (Wisp recipes) for the language."
    ((id string :required t) (recipe string :required t))
  (let ((w (or (neomoon-wisp--find id) (neomoon-api--fail 'invalid "no wisp %s" id))))
    (if (equal (string-trim recipe) "none")
        (progn (neomoon-wisp-recipe-stop w) "stopped")
      (condition-case err
          (plist-get (neomoon-wisp-recipe-run w (neomoon-wisp-recipe-resolve recipe) 'api) :name)
        (neomoon-wisp-recipe-invalid (neomoon-api--fail 'invalid "%s" (cadr err)))))))

(neomoon-api-define "wisp presets" "List the wisp behaviour presets, one \"name: description\" per line."
    ()
  (neomoon-wisp-recipe-get "shy")
  (mapconcat (lambda (cell) (format "%s: %s" (car cell) (plist-get (cdr cell) :doc)))
             neomoon-wisp-recipe--table "\n"))

(neomoon-wisp-recipe-start)

(provide 'neomoon-wisp-recipe)
;;; neomoon-wisp-recipe.el ends here
