;;; neomoon-wisp-swarm.el --- Fifty wisps from one shader layer, to show what the knobs do -*- lexical-binding: t -*-
;; SPDX-License-Identifier: Unlicense

;; Serves MISSION principles 8 (GPU first), 9 (light at rest), 12 (calm).
;;
;; The wisps of `neomoon-wisp' each own uniform slots, so a handful is the limit.  The swarm is one
;; extra layer of `neomoon-gpu-fx' that draws N wisps (default 50, at most 64) procedurally: every
;; wisp derives its traits (home, colour, size, motion style, phase, speed) from a hash of
;; (seed, index) and moves on the shader's clock, so Elisp writes uniforms only when a knob changes.
;; With reduced motion (`neomoon-neomacs-fx' nil), or a Neomacs that refuses the uniforms, it stays off.
;;
;; Knobs (a plist, see `neomoon-wisp-swarm-defaults'): :count :seed :hue :spread :size-min
;; :size-max :glow :speed :cohesion :pointer :flicker and :mix, six weights for the motion styles
;; (drift firefly dart loop orbit jitter).  Uniforms: swarm0 = count seed speed glow; swarm1 = hue
;; spread size-min size-max; swarm2 = weights drift firefly dart loop; swarm3 = weights orbit
;; jitter, cohesion, pointer; swarm4 = flicker, time base, time of the write, 0.  The swarm's own
;; time is base + (iTime - written) * speed, so a speed change never makes the wisps jump.
;;
;; `neomoon-wisp-swarm' starts a showcase that moves to the next preset every 8 s (one scheduler
;; job, one set of uniform writes per change); `neomoon-wisp-swarm-stop' ends it.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'neomoon-gpu-fx)
(require 'neomoon-api)
(require 'neomoon-sched)

(declare-function neomacs-frame-shader-set-uniform "neomacs-surface")
(defvar neomoon-neomacs-fx)

(defconst neomoon-wisp-swarm-max 64 "Most wisps the shader loops over.")

(defconst neomoon-wisp-swarm-defaults
  '(:count 50 :seed 7 :hue 0.55 :spread 0.5 :size-min 5.0 :size-max 14.0 :glow 1.0
    :speed 1.0 :cohesion 0.0 :pointer 0.0 :flicker 0.3
    :mix (1.0 1.0 1.0 1.0 1.0 1.0))
  "Knob defaults.  Hue is 0..1 round the colour wheel, sizes are logical px.
Cohesion 0 scatters, 1 gathers on a point; pointer is -1 (attract) to 1 (repel).")

(defconst neomoon-wisp-swarm-presets
  '((calm-drift :seed 7 :hue 0.58 :spread 0.15 :glow 0.9 :speed 0.6 :flicker 0.1
                :mix (1.0 0 0 0 0 0))
    (fireflies :seed 21 :hue 0.16 :spread 0.08 :size-min 3.0 :size-max 7.0 :glow 1.3 :speed 0.8
               :flicker 0.9 :mix (0.3 1.0 0 0 0 0))
    (rainbow-loop :seed 3 :hue 0.0 :spread 1.0 :glow 1.1 :speed 1.0 :flicker 0.2
                  :mix (0 0 0 1.0 0.3 0))
    (darting-gather :seed 40 :hue 0.9 :spread 0.3 :size-max 10.0 :speed 1.4 :cohesion 0.7
                    :flicker 0.2 :mix (0 0 1.0 0.3 0 0))
    (orbit :seed 11 :hue 0.45 :spread 0.25 :speed 0.9 :cohesion 1.0 :glow 1.2 :flicker 0.15
           :mix (0 0 0 0 1.0 0))
    (soot-jitter :seed 5 :hue 0.75 :spread 0.05 :size-min 3.0 :size-max 6.0 :glow 0.7 :speed 1.0
                 :flicker 0.0 :mix (0.2 0 0 0 0 1.0))
    (shy-crowd :seed 99 :hue 0.3 :spread 0.6 :size-min 8.0 :size-max 20.0 :glow 0.8 :speed 0.7
               :pointer 1.0 :flicker 0.3 :mix (1.0 0.4 0.2 0.2 0 0))
    (curious-crowd :seed 63 :hue 0.08 :spread 0.5 :glow 1.0 :speed 0.9 :pointer -1.0
                   :flicker 0.3 :mix (1.0 0.2 0.5 0.5 0 0)))
  "Showcase presets: each overrides `neomoon-wisp-swarm-defaults'.")

(defconst neomoon-wisp-swarm-interval 8.0 "Seconds each showcase preset stays.")

;;;; Packing

(defun neomoon-wisp-swarm--clamp (v lo hi)
  "V as a float within LO..HI; a non-number is LO."
  (if (numberp v) (float (max lo (min hi v))) (float lo)))

(defun neomoon-wisp-swarm--knobs (plist)
  "The defaults overridden by PLIST, every knob clamped to its range."
  (let* ((k (append plist neomoon-wisp-swarm-defaults))
         (mix (let ((m (plist-get k :mix)))
                (cl-loop for i below 6
                         collect (neomoon-wisp-swarm--clamp (if (listp m) (nth i m) 0) 0 1)))))
    (list :count (round (neomoon-wisp-swarm--clamp (plist-get k :count) 0 neomoon-wisp-swarm-max))
          :seed (neomoon-wisp-swarm--clamp (plist-get k :seed) 0 1000)
          :hue (neomoon-wisp-swarm--clamp (plist-get k :hue) 0 1)
          :spread (neomoon-wisp-swarm--clamp (plist-get k :spread) 0 1)
          :size-min (neomoon-wisp-swarm--clamp (plist-get k :size-min) 2 40)
          :size-max (neomoon-wisp-swarm--clamp (plist-get k :size-max) 2 40)
          :glow (neomoon-wisp-swarm--clamp (plist-get k :glow) 0 2)
          :speed (neomoon-wisp-swarm--clamp (plist-get k :speed) 0 4)
          :cohesion (neomoon-wisp-swarm--clamp (plist-get k :cohesion) 0 1)
          :pointer (neomoon-wisp-swarm--clamp (plist-get k :pointer) -1 1)
          :flicker (neomoon-wisp-swarm--clamp (plist-get k :flicker) 0 1)
          :mix (if (zerop (apply #'+ mix)) (list 1.0 0.0 0.0 0.0 0.0 0.0) mix))))

(defun neomoon-wisp-swarm--pack (knobs base now)
  "The uniforms (alist NAME . vector) for KNOBS (clamped).
BASE is the swarm's own time at NOW, both in seconds on the shader's clock."
  (let ((m (plist-get knobs :mix)))
    (list (cons 'swarm0 (vector (float (plist-get knobs :count)) (plist-get knobs :seed)
                                (plist-get knobs :speed) (plist-get knobs :glow)))
          (cons 'swarm1 (vector (plist-get knobs :hue) (plist-get knobs :spread)
                                (min (plist-get knobs :size-min) (plist-get knobs :size-max))
                                (max (plist-get knobs :size-min) (plist-get knobs :size-max))))
          (cons 'swarm2 (vector (nth 0 m) (nth 1 m) (nth 2 m) (nth 3 m)))
          (cons 'swarm3 (vector (nth 4 m) (nth 5 m) (plist-get knobs :cohesion)
                                (plist-get knobs :pointer)))
          (cons 'swarm4 (vector (plist-get knobs :flicker) (float base) (float now) 0.0)))))

;;;; The shader

(defconst neomoon-wisp-swarm--shader "
fn sw_hash(a: f32, b: f32) -> f32 {
  return fract(sin(a * 12.9898 + b * 78.233 + 0.1) * 43758.5453);
}

fn sw_hue(h: f32) -> vec3<f32> {
  let k = fract(vec3<f32>(h) + vec3<f32>(1.0, 0.6666667, 0.3333333));
  return clamp(abs(k * 6.0 - 3.0) - 1.0, vec3<f32>(0.0), vec3<f32>(1.0));
}

// where wisp i is, in physical pixels, by motion style 0..5
fn sw_pos(i: f32, seed: f32, t: f32, style: f32, res: vec2<f32>, coh: f32, cen: vec2<f32>) -> vec2<f32> {
  let a = sw_hash(i, seed + 2.0);
  let b = sw_hash(i, seed + 3.0);
  let c = sw_hash(i, seed + 4.0);
  var home = vec2<f32>(0.04 + 0.92 * a, 0.06 + 0.88 * b) * res;
  home = mix(home, cen + (vec2<f32>(a, b) - 0.5) * res * 0.25, coh * 0.9);
  let m = min(res.x, res.y);
  if (style < 0.5) {
    // drift: a slow lissajous
    return home + m * 0.07 * vec2<f32>(sin(t * (0.2 + 0.2 * c) + a * 30.0), cos(t * (0.17 + 0.2 * a) + b * 30.0));
  }
  if (style < 1.5) {
    // firefly: a tiny wander (the blinking is in the layer)
    return home + m * 0.02 * vec2<f32>(sin(t * 0.5 + a * 30.0), cos(t * 0.43 + b * 30.0));
  }
  if (style < 2.5) {
    // dart: rest, then a quick eased hop to a new place near home
    let per = 1.2 + 2.5 * c;
    let k = floor(t / per + a * 7.0);
    let f = smoothstep(0.0, 0.22, fract(t / per + a * 7.0));
    let p0 = (vec2<f32>(sw_hash(i, k + seed), sw_hash(i + 9.0, k + seed)) - 0.5) * m * 0.5;
    let p1 = (vec2<f32>(sw_hash(i, k + 1.0 + seed), sw_hash(i + 9.0, k + 1.0 + seed)) - 0.5) * m * 0.5;
    return home + mix(p0, p1, f);
  }
  if (style < 3.5) {
    // loop: a figure of eight
    let w = t * (0.5 + 0.5 * c) + a * 30.0;
    return home + (30.0 + 80.0 * b) * vec2<f32>(sin(w), sin(2.0 * w) * 0.5);
  }
  if (style < 4.5) {
    // orbit: round the gathering point
    let r = m * (0.08 + 0.38 * b);
    let w = t * 0.6 / sqrt(0.2 + r / m) + a * 6.2831853;
    return cen + r * vec2<f32>(cos(w), sin(w) * 0.75);
  }
  // jitter: little hops, 12 a second
  let st = floor(t * 12.0);
  return home + 10.0 * (vec2<f32>(sw_hash(i, st), sw_hash(i + 5.0, st)) - 0.5);
}

fn layer_swarm(p: vec2<f32>, base: vec4<f32>) -> vec4<f32> {
  let s0 = u_swarm0();
  let s1 = u_swarm1();
  let s2 = u_swarm2();
  let s3 = u_swarm3();
  let s4 = u_swarm4();
  let n = s0.x;
  if (n < 0.5) { return base; }
  let res = u.iResolution.xy;
  let sc = max(u.iResolution.z, 1.0);
  let t = s4.y + (u.iTime - s4.z) * s0.z;
  let seed = s0.y;
  let cen = res * 0.5;
  let tot = max(s2.x + s2.y + s2.z + s2.w + s3.x + s3.y, 0.0001);
  let c1 = s2.x / tot;
  let c2 = c1 + s2.y / tot;
  let c3 = c2 + s2.z / tot;
  let c4 = c3 + s2.w / tot;
  let c5 = c4 + s3.x / tot;
  var rgb = base.rgb;
  let mouse = vec2<f32>(u.iMouse.x, u.iResolution.y - u.iMouse.y);
  let has_mouse = (u.iMouse.x + u.iMouse.y) > 0.5;
  for (var k = 0; k < 64; k = k + 1) {
    let i = f32(k);
    if (i >= n) { break; }
    let r = sw_hash(i, seed + 1.0);
    var style = 5.0;
    if (r < c1) { style = 0.0; }
    else if (r < c2) { style = 1.0; }
    else if (r < c3) { style = 2.0; }
    else if (r < c4) { style = 3.0; }
    else if (r < c5) { style = 4.0; }
    let spd = 0.6 + 0.8 * sw_hash(i, seed + 5.0);
    var pos = sw_pos(i, seed, t * spd, style, res, s3.z, cen);
    if (has_mouse && abs(s3.w) > 0.01) {
      let d = pos - mouse;
      let dl = length(d) + 0.001;
      let f = max(1.0 - dl / (240.0 * sc), 0.0);
      pos = pos + d / dl * f * f * 140.0 * sc * s3.w;
    }
    let rad = mix(s1.z, s1.w, sw_hash(i, seed + 6.0)) * sc;
    let dist = length(p - pos);
    if (dist > rad * 7.0) { continue; }
    let col = sw_hue(s1.x + (sw_hash(i, seed + 7.0) - 0.5) * s1.y);
    var inten = s0.w;
    let ph = sw_hash(i, seed + 8.0) * 40.0;
    // flicker: a fast shimmer; fireflies also blink slowly and deeply
    inten = inten * (1.0 - s4.x * 0.7 * (0.5 + 0.5 * sin(t * (5.0 + 7.0 * r) + ph)));
    if (style > 0.5 && style < 1.5) {
      inten = inten * pow(0.5 + 0.5 * sin(t * (0.9 + 1.2 * r) + ph), 3.0) * 1.6;
    }
    let core = exp(-dist * dist / (rad * rad * 0.35));
    let halo = exp(-dist / (rad * 2.2)) * 0.35;
    let a = clamp((core + halo) * inten, 0.0, 1.0);
    rgb = mix(rgb, mix(col, vec3<f32>(1.0), core * 0.6), a * 0.9);
  }
  return vec4<f32>(rgb, base.a);
}
" "The swarm layer's WGSL: a loop over at most 64 wisps hashed from the seed.")

;;;; Running

(defvar neomoon-wisp-swarm--on nil "Non-nil while the layer is requested.")
(defvar neomoon-wisp-swarm--knobs nil "The clamped knobs in the shader.")
(defvar neomoon-wisp-swarm--time nil "(BASE . AT): the swarm's time at AT on the shader's clock.")
(defvar neomoon-wisp-swarm--step nil "Index of the showcase preset showing, or nil.")

(defun neomoon-wisp-swarm--write (knobs)
  "Write KNOBS to the shader; the swarm's time stays continuous."
  (let* ((now (neomoon-gpu-fx-now))
         (old (plist-get neomoon-wisp-swarm--knobs :speed))
         (tm (if (and neomoon-wisp-swarm--time old)
                 (+ (car neomoon-wisp-swarm--time) (* (- now (cdr neomoon-wisp-swarm--time)) old))
               0.0)))
    (setq neomoon-wisp-swarm--time (cons tm now) neomoon-wisp-swarm--knobs knobs)
    (neomoon-gpu-fx-set-uniforms (neomoon-wisp-swarm--pack knobs tm now))))

(defun neomoon-wisp-swarm-available-p ()
  "Non-nil where the swarm may draw: effects on, and a frame shader possible."
  (and (bound-and-true-p neomoon-neomacs-fx) (neomoon-gpu-fx-available-p)))

(defun neomoon-wisp-swarm-running-p ()
  "Non-nil while the swarm is up."
  neomoon-wisp-swarm--on)

(defun neomoon-wisp-swarm--start (knobs)
  "Request the layer with KNOBS; non-nil when drawn, nil (and off) when it cannot."
  (unless neomoon-wisp-swarm--on
    (when (neomoon-wisp-swarm-available-p)
      (let ((k (neomoon-wisp-swarm--knobs knobs)))
        ;; Neomacs refuses a shader with more uniform vec4s than it allows: then it stays off.
        (condition-case nil
            (progn
              (neomoon-gpu-fx-start 'swarm neomoon-wisp-swarm--shader
                                    (neomoon-wisp-swarm--pack k 0.0 0.0))
              (setq neomoon-wisp-swarm--on t neomoon-wisp-swarm--knobs k
                    neomoon-wisp-swarm--time (cons 0.0 (neomoon-gpu-fx-now))))
          (error nil)))))
  neomoon-wisp-swarm--on)

(defun neomoon-wisp-swarm-set (plist)
  "Apply knobs PLIST over the running swarm's; non-nil if running."
  (when neomoon-wisp-swarm--on
    (neomoon-wisp-swarm--write
     (neomoon-wisp-swarm--knobs (append plist neomoon-wisp-swarm--knobs)))
    t))

(defun neomoon-wisp-swarm--next ()
  "Move the showcase to its next preset: one set of uniform writes."
  (if (not neomoon-wisp-swarm--on)
      (neomoon-sched-cancel 'wisp-swarm-show)
    (setq neomoon-wisp-swarm--step (mod (1+ (or neomoon-wisp-swarm--step -1))
                                        (length neomoon-wisp-swarm-presets)))
    (condition-case err
        (neomoon-wisp-swarm--write
         (neomoon-wisp-swarm--knobs (cdr (nth neomoon-wisp-swarm--step neomoon-wisp-swarm-presets))))
      (error (message "wisp swarm: %s" (error-message-string err))
             (neomoon-wisp-swarm-stop)))))

;;;###autoload
(defun neomoon-wisp-swarm-stop ()
  "End the swarm and its showcase; the shader goes with the last layer."
  (interactive)
  (neomoon-sched-cancel 'wisp-swarm-show)
  (when neomoon-wisp-swarm--on (neomoon-gpu-fx-stop 'swarm))
  (setq neomoon-wisp-swarm--on nil neomoon-wisp-swarm--knobs nil
        neomoon-wisp-swarm--time nil neomoon-wisp-swarm--step nil))

;;;###autoload
(defun neomoon-wisp-swarm ()
  "Show the wisp swarm, cycling through knob presets every 8 s until stopped."
  (interactive)
  (neomoon-wisp-swarm-stop)
  (cond ((neomoon-wisp-swarm--start (cdr (car neomoon-wisp-swarm-presets)))
         (setq neomoon-wisp-swarm--step 0)
         (neomoon-sched-every neomoon-wisp-swarm-interval #'neomoon-wisp-swarm--next
                              'wisp-swarm-show :always t)
         t)
        (t (message "Wisp swarm: needs the GPU effects (off with reduced motion or no shader)")
           nil)))

(defun neomoon-wisp-swarm--plist (alist)
  "A JSON ALIST (symbol keys, snake_case) as a knob plist with keyword keys."
  (cl-loop for (k . v) in alist
           append (list (intern (concat ":" (string-replace "_" "-" (format "%s" k)))) v)))

(neomoon-api-define "wisp swarm" "Drive the wisp swarm (one shader layer drawing N wisps). ACTION is start, stop or knobs (default start). KNOBS is a JSON object: count (0-64), seed, hue (0-1), spread (0-1), size_min, size_max (logical px), glow (0-2), speed (0-4), cohesion (0-1), pointer (-1 attract to 1 repel), flicker (0-1), mix (six weights: drift firefly dart loop orbit jitter). Start without KNOBS runs the showcase."
    ((action string) (knobs json))
  (let ((plist (neomoon-wisp-swarm--plist knobs)))
    (pcase (or action "start")
      ("stop" (neomoon-wisp-swarm-stop) "stopped")
      ("knobs" (if (neomoon-wisp-swarm-set plist) "set" (neomoon-api--fail 'invalid "swarm is not running")))
      (_ (cond ((null plist) (if (neomoon-wisp-swarm) "showcase" "off (needs GPU effects)"))
               (t (neomoon-wisp-swarm-stop)
                  (if (neomoon-wisp-swarm--start plist) "started" "off (needs GPU effects)")))))))

(provide 'neomoon-wisp-swarm)
;;; neomoon-wisp-swarm.el ends here
