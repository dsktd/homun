;;; nm-wisp.el --- Agents as wisps: small lights the frame shader moves -*- lexical-binding: t -*-

;; Every followed session and every running subagent is a wisp (MISSION 7):
;; it goes to where the agent works (the row of the tool it runs, the tool
;; that asks, else the corner of the main region), breathes when it asks,
;; circles while it works, rings once when a turn ends well and goes dim red
;; when one failed.  The app is one `nm-fx' layer.  Positions and moods are
;; uniforms written on state events (the `session/*' documents and the
;; region pins); the hop, the wander, the breath, the tail and the fade are
;; computed in WGSL from a start time, so a wisp costs no Lisp wakeup while
;; it moves (P8, P9).  The only job is one `nm-defer' while a wisp fades
;; out, so idle with wisps out arms nothing.  Right-click a wisp to talk to
;; it (`nm-wisp-talk-functions', else its transcript is selected), no menu
;; and no drag (P7, P12: calm).  Slots are four, the renderer's eight
;; vec4 uniforms.  The old persona, recipe, preset, swarm, inspect, help,
;; chat and label apps are not ported (PLAN: dropped unless asked for).

;;; Code:

(require 'cl-lib)
(require 'nm-state)
(require 'nm-sched)
(require 'nm-fx)
(require 'nm-apps)
(require 'nm-region)
(require 'nm-transcript)

(defconst nm-wisp-slots 4 "Wisps at a time: the renderer allows eight vec4 uniforms.")
(defconst nm-wisp--fade 1.3 "Seconds a wisp takes to fade out, as the shader has it.")
(defconst nm-wisp--reach 56.0 "Pixels from a wisp's place within which a right-click is its.")
(defconst nm-wisp--moods '(calm accent warn "#9ece6a" bad)
  "The colour of each mood: 0 rest, 1 work, 2 ask, 3 done, 4 failed.")

(defvar nm-wisp--wisps nil
  "The wisps on screen, each a plist:
:id :role :slot :from :to :hop :born :fade :mood.
Places are frame pixels (X . Y); times are `float-time'.")
(defvar nm-wisp--sub nil "The subscription of the app.")
(defvar nm-wisp-talk-functions nil
  "Functions called with a role when its wisp is right-clicked.
They run until one returns non-nil.")

(defconst nm-wisp--wgsl "
fn at(a: vec4<f32>, b: vec4<f32>, t: f32, seed: f32, mood: f32) -> vec2<f32> {
  // a damped spring from a.xy to a.zw, starting at rest at b.x (zeta 0.5)
  let s = max(t - b.x, 0.0);
  let w = 6.28318 * (1.5 + 0.25 * seed);
  let al = 0.5 * w;
  let wd = 0.866025 * w;
  let y = 1.0 - exp(-al * s) * (cos(wd * s) + (al / wd) * sin(wd * s));
  let ph = seed * 3.7;
  // rest: Lissajous terms at irrational ratios; work: a small circle; ask: a bob
  var o = vec2<f32>(sin(t * 0.37 + ph) * 30.0 + sin(t * 0.52 + ph * 1.7) * 16.0,
                    cos(t * 0.29 + ph * 2.3) * 20.0 + sin(t * 0.47 + ph) * 10.0);
  if (mood > 0.5 && mood < 1.5) { o = vec2<f32>(cos(t * 1.6 + ph), sin(t * 1.6 + ph) * 0.7) * 20.0; }
  if (mood > 1.5 && mood < 2.5) { o = vec2<f32>(0.0, sin(t * 2.6 + ph) * 3.0); }
  return mix(a.xy, a.zw, y) + o;
}

fn wisp(p: vec2<f32>, a: vec4<f32>, b: vec4<f32>, s: f32, seed: f32) -> vec3<f32> {
  let m = floor(b.w / 262144.0);
  if (m < 0.5) { return vec3<f32>(0.0); }
  let mood = m - 1.0;
  let code = b.w - m * 262144.0;
  let rgb = pow(vec3<f32>(code % 64.0, floor(code / 64.0) % 64.0, floor(code / 4096.0)) / 63.0, vec3<f32>(2.2));
  let t = u.iTime;
  let h = at(a, b, t, seed, mood);
  let d = distance(p, h * s) / s;
  var tail = vec3<f32>(0.0);
  for (var j = 1; j <= 6; j = j + 1) {
    let g = at(a, b, t - 0.05 * f32(j), seed, mood);
    let gd = distance(p, g * s) / s;
    tail = tail + rgb * exp(-gd * gd / 8.0) * 0.22 * (1.0 - f32(j) / 7.0) * smoothstep(1.0, 6.0, distance(g, h));
  }
  var fade = clamp((t - b.y) / 0.8, 0.0, 1.0);
  if (b.z >= 0.0) { fade = fade * (1.0 - clamp((t - b.z) / 1.2, 0.0, 1.0)); }
  let core = exp(-(d / 7.5) * (d / 7.5) * 4.0);
  let halo = 1.0 / pow(1.0 + (d / 12.0) * (d / 12.0), 1.5);
  var glow = 1.0 - exp(-(core * 1.5 + halo * 0.3));
  if (mood > 1.5 && mood < 2.5) { glow = glow * (0.65 + 0.35 * sin(t * 2.6 + seed)); }
  var col = rgb * glow + tail;
  if (abs(mood - 3.0) < 0.5 && t - b.x >= 0.0 && t - b.x < 0.9) {
    let r = 5.0 + 45.0 * (t - b.x);
    col = col + rgb * exp(-(d - r) * (d - r) / 8.0) * (1.0 - (t - b.x) / 0.9) * 0.6;
  }
  return col * fade;
}

fn layer_wisp(p: vec2<f32>, base: vec4<f32>) -> vec4<f32> {
  let s = max(u.iResolution.z, 1.0);
  var rgb = base.rgb;\n")

;;; Places

(defun nm-wisp--corner ()
  "The place a wisp rests: the bottom right of the main region, else the frame."
  (let ((win (nm-region-window 'main)))
    (if win (let ((e (window-inside-pixel-edges win))) (cons (- (nth 2 e) 60) (- (nth 3 e) 50)))
      (cons (- (frame-pixel-width) 60) (- (frame-pixel-height) 50)))))

(defun nm-wisp--row (role block)
  "The place beside the row of BLOCK in ROLE's transcript, or nil off screen."
  (when-let* ((buf (get-buffer (format "*nm:transcript %s*" role)))
              (r (nm-fx-node-rect buf block 'line)))
    (cons (+ (nth 0 r) (nth 2 r) 14) (+ (nth 1 r) (/ (nth 3 r) 2)))))

(defun nm-wisp--open-tool (key)
  "The id of the last tool_use block of the document KEY with no result yet."
  (let* ((blocks (nm-get key 'blocks)) (pairs (nm-transcript--pairs blocks (nm-get key 'agents))))
    (cl-loop for b in (reverse blocks)
             when (and (equal (alist-get 'type b) "tool_use") (not (alist-get 'agent b))
                       (not (gethash (alist-get 'id b) pairs)))
             return (alist-get 'id b))))

(defun nm-wisp--spot (role mood)
  "Where the wisp of ROLE goes in MOOD.
Its asking or running tool's row, else the corner."
  (let* ((key (concat "session/" role))
         (block (cond ((eql mood 2) (alist-get 'block (cl-find "asked" (nm-get key 'permissions)
                                                               :key (lambda (p) (alist-get 'state p)) :test #'equal)))
                      ((eql mood 1) (nm-wisp--open-tool key)))))
    (or (and block (nm-wisp--row role block)) (nm-wisp--corner))))

;;; From state to wisps

(defun nm-wisp--mood (key)
  "The mood of the session document KEY, or nil when it has ended."
  (let ((state (nm-get key 'session 'state)))
    (cond ((equal state "ended") nil)
          ((or (equal state "waiting")
               (cl-find "asked" (nm-get key 'permissions) :key (lambda (p) (alist-get 'state p)) :test #'equal)) 2)
          ((equal state "running") 1)
          ((equal (alist-get 'state (car (last (nm-get key 'turns)))) "failed") 4)
          (t 0))))

(defun nm-wisp--wanted ()
  "Who should be out, as (ID ROLE MOOD SPOT).
Each session first, then each running subagent."
  (let (roles agents)
    (dolist (key (nm-state-keys))
      (when (string-prefix-p "session/" key)
        (let ((role (substring key 8)) (mood (nm-wisp--mood key)))
          (when mood
            (push (list role role mood (nm-wisp--spot role mood)) roles)
            (dolist (a (nm-get key 'agents))
              (when (equal (alist-get 'state a) "running")
                (push (list (concat role "/" (alist-get 'id a)) role 1
                            (or (nm-wisp--row role (alist-get 'parent_block a)) (nm-wisp--corner)))
                      agents)))))))
    (append (nreverse roles) (nreverse agents))))

(defun nm-wisp--find (id) (cl-find id nm-wisp--wisps :key (lambda (w) (plist-get w :id)) :test #'equal))

(defun nm-wisp--slot ()
  "A free slot, or nil."
  (cl-find-if-not (lambda (i) (cl-find i nm-wisp--wisps :key (lambda (w) (plist-get w :slot)))) (number-sequence 0 (1- nm-wisp-slots))))

(defun nm-wisp--sync (&optional _frame)
  "Make the wisps out be the ones wanted.
Place, retarget and fade them, and tell the shader."
  (let ((now (float-time)) (wanted (nm-wisp--wanted)))
    (pcase-dolist (`(,id ,role ,mood ,spot) wanted)
      (let ((w (nm-wisp--find id)))
        (cond ((and w (plist-get w :fade)) (setq nm-wisp--wisps (delq w nm-wisp--wisps)) (setq w nil))
              ((and w (equal spot (plist-get w :to)) (eql mood (if (eql (plist-get w :mood) 3) 0 (plist-get w :mood)))))
              (w (let ((old (plist-get w :mood)))
                   (setq nm-wisp--wisps
                         (cons (list :id id :role role :slot (plist-get w :slot) :from (plist-get w :to) :to spot
                                     :hop now :born (plist-get w :born)
                                     :mood (if (and (eql mood 0) (memq old '(1 2))) 3 mood))
                               (delq w nm-wisp--wisps))))))
        (when-let* (((not (nm-wisp--find id))) (slot (nm-wisp--slot)))
          (push (list :id id :role role :slot slot :from spot :to spot :hop now :born now :mood mood) nm-wisp--wisps))))
    (dolist (w nm-wisp--wisps)
      (unless (or (plist-get w :fade) (assoc (plist-get w :id) wanted))
        (plist-put w :fade now)
        (nm-defer #'nm-wisp--free (+ nm-wisp--fade 0.2) 'nm-wisp-free)))
    (if nm-wisp--wisps (nm-fx-on 'wisp) (nm-fx-off 'wisp))
    (nm-fx-update 'wisp)))

(defun nm-wisp--free ()
  "Free the slots of the wisps that finished fading.
Re-arm while one is still fading."
  (let ((now (float-time)))
    (setq nm-wisp--wisps (cl-remove-if (lambda (w) (and (plist-get w :fade) (> now (+ (plist-get w :fade) nm-wisp--fade))))
                                       nm-wisp--wisps))
    (when (cl-find-if (lambda (w) (plist-get w :fade)) nm-wisp--wisps) (nm-defer #'nm-wisp--free 0.5 'nm-wisp-free))
    (unless nm-wisp--wisps (nm-fx-off 'wisp))
    (nm-fx-update 'wisp)))

;;; The effect

(defun nm-wisp--pack (w)
  "Wisp W's colour and mood as one integer float.
Three 6-bit channels, then the mood plus one."
  (float (+ (cl-loop for ch below 3 for scale = 1 then (* scale 64)
                     sum (* scale (round (* 63 (aref (nm-fx-rgb (nth (plist-get w :mood) nm-wisp--moods)) ch)))))
            (* 262144 (1+ (plist-get w :mood))))))

(defun nm-wisp--uniforms ()
  "The uniforms of every slot, or `:idle' with no wisp out."
  (if (null nm-wisp--wisps) :idle
    (cl-loop for i below nm-wisp-slots
             for w = (cl-find i nm-wisp--wisps :key (lambda (w) (plist-get w :slot)))
             append (list (cons (intern (format "wa%d" i))
                                (if w (vector (car (plist-get w :from)) (cdr (plist-get w :from))
                                              (car (plist-get w :to)) (cdr (plist-get w :to)))
                                  [0 0 0 0]))
                          (cons (intern (format "wb%d" i))
                                (if w (vector (nm-fx-time (plist-get w :hop)) (nm-fx-time (plist-get w :born))
                                              (if (plist-get w :fade) (nm-fx-time (plist-get w :fade)) -1)
                                              (nm-wisp--pack w))
                                  [0 0 0 0]))))))

(nm-deffx wisp
  :layer (concat nm-wisp--wgsl
                 (mapconcat (lambda (i) (format "  rgb = rgb + wisp(p, u_wa%d(), u_wb%d(), s, %d.0);\n" i i i))
                            (number-sequence 0 (1- nm-wisp-slots)) "")
                 "  return vec4<f32>(rgb, base.a);\n}\n")
  :uniforms #'nm-wisp--uniforms)

;;; Talking

(defun nm-wisp-label (w)
  "The one label of wisp W: who it is and what it is doing."
  (format "%s: %s" (plist-get w :id) (nth (plist-get w :mood) '("resting" "working" "asking" "done" "failed"))))

(defun nm-wisp--at (x y)
  "The wisp whose place is within reach of the frame pixel X, Y, or nil."
  (cl-find-if (lambda (w) (and (not (plist-get w :fade))
                               (< (nm-wisp--dist2 x y (car (plist-get w :to)) (cdr (plist-get w :to))) (* nm-wisp--reach nm-wisp--reach))))
              nm-wisp--wisps))

(defun nm-wisp--dist2 (x1 y1 x2 y2) (+ (expt (- x1 x2) 2) (expt (- y1 y2) 2)))

(defun nm-wisp--under-pointer ()
  "The wisp under the mouse pointer, or nil."
  (let ((pos (mouse-pixel-position)))
    (and (cadr pos) (nm-wisp--at (cadr pos) (cddr pos)))))

(defun nm-wisp-talk ()
  "Talk to the wisp under the pointer: say its label.
Then `nm-wisp-talk-functions' run, else its transcript is selected."
  (interactive)
  (when-let* ((w (nm-wisp--under-pointer)) (role (plist-get w :role)))
    (message "%s" (nm-wisp-label w))
    (unless (run-hook-with-args-until-success 'nm-wisp-talk-functions role)
      (when-let* ((win (get-buffer-window (format "*nm:transcript %s*" role) t))) (select-window win)))))

(defvar nm-wisp-mode-map
  (define-keymap "<mouse-3>" '(menu-item "" nm-wisp-talk :filter (lambda (cmd) (and (nm-wisp--under-pointer) cmd))))
  "Right-click on a wisp talks to it; elsewhere the click is not ours.")

(define-minor-mode nm-wisp-mode "Wisps: agents as lights on the frame."
  :global t :group 'nm :keymap nm-wisp-mode-map
  (if nm-wisp-mode (nm-wisp-start) (nm-wisp-stop)))

(defun nm-wisp--event (paths)
  "A session document or a pin changed in PATHS: sync."
  (when (cl-some (lambda (p) (or (string-prefix-p "session/" (car p)) (equal (car p) "ui/regions"))) paths)
    (nm-wisp--sync)))

(defun nm-wisp-start ()
  "Follow the sessions: one subscription, one resize hook, no timer."
  (unless nm-wisp--sub (setq nm-wisp--sub (nm-subscribe nil #'nm-wisp--event)))
  (add-hook 'window-size-change-functions #'nm-wisp--sync)
  (nm-wisp--sync))

(defun nm-wisp-stop ()
  "Put every wisp away."
  (when nm-wisp--sub (nm-unsubscribe nm-wisp--sub) (setq nm-wisp--sub nil))
  (remove-hook 'window-size-change-functions #'nm-wisp--sync)
  (nm-sched-cancel 'nm-wisp-free)
  (setq nm-wisp--wisps nil)
  (nm-fx-off 'wisp))

(defvar nm-start-hook)
(nm-app nm-wisp :fx (wisp) :points ((nm-start-hook . nm-wisp-mode)))

(provide 'nm-wisp)
;;; nm-wisp.el ends here
