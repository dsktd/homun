;;; neomoon-wisp.el --- Wisps: the live fixer's repairs, drawn as small lights on the frame -*- lexical-binding: t; -*-

;; This is free and unencumbered software released into the public domain.

;;; Commentary:

;; Each repair the live fixer (container/services/livefix/fixer.py) works on is one wisp: a small
;; glowing light that drifts, drawn by a Neomacs full-frame post shader over the composited frame.
;; It follows the fixer's phase events on the event log:
;;
;;   livefix.start   appears at the error's row of the Work page, or the selected window's corner;
;;   livefix.prompt  hops to the function's source when a window shows its file, coloured by model
;;                   (Haiku: `neomoon-wisp-fast', Sonnet: `neomoon-wisp-strong');
;;   livefix.test    hops beside it, where the patch is being tested;
;;   patch.apply     pulses where it is, then fades;
;;   patch.refused, patch.rollback, livefix.done (not a workaround)  a dim fizzle.
;;
;; The hotfix agent's repairs are wisps too (source "hotfix", emitted by the API entries `errors
;; triage', `patch apply' and `patch undo'): hotfix.start / hotfix.done (triage), hotfix.test then
;; patch.apply or patch.refused (a patch), patch.rollback (undo), in `neomoon-wisp-hotfix'.
;;
;; The manager session has a wisp too (face `neomoon-wisp-manager', `neomoon-wisp-manager-shape'
;; `bead' or `glow', off with `neomoon-wisp-manager'), in a fourth slot that takes no repair slot.
;; It is always out (while wisps can be drawn), idling where it was last.  The hooks' tool.start /
;; tool.end events of the main agent hop it to the window showing the file (the line, when in
;; view); it lingers and keeps working (a bead slides left and right) until turn.stop sends it
;; to rest.  A subagent spawn (agent.start) sparks it toward the board when that is in
;; view.  `C-u M-x neomoon-wisp-demo' plays a manager turn.
;; view.  `C-u M-x neomoon-wisp-demo' plays a manager turn.
;;
;; Nothing is drawn in a buffer: no window is made, focus and point stay.  The hop is eased in the
;; shader, so Elisp only writes a few uniforms per phase.  The shader is installed while a wisp
;; lives and removed after the last one fades.  At most two wisps at a time; a third repair waits
;; for a slot.  While the fixer waits on a model call or a test, the wisp breathes and circles its
;; spot slowly; while it travels it leaves a short, faint trail.  Now and then, when Emacs is
;; idle and its frame focused, a patrol wisp drifts to a couple of spots (an error row of the Work
;; page, some text, a mode line), lingers as if looking, and fades
;; (`neomoon-wisp-patrol-interval').
;; A wisp that ends fades where it is.  On GNU Emacs, on a frame without a GPU, with
;; `neomoon-wisps' or
;; `neomoon-neomacs-fx' (Neomoon's renderer effects, its reduced-motion switch) off, nothing is
;; drawn.  `M-x neomoon-wisp-demo' plays a fake repair.

;;; Code:

(require 'homun-obsolete)
(require 'cl-lib)
(require 'seq)
(require 'color)
(require 'subr-x)
(require 'json)
(require 'neomoon-events)
(require 'neomoon-sched)
(require 'neomoon-gpu-fx)
(require 'neomoon-region-fx)

(declare-function neomacs-frame-shader"neomacs-surface")
(declare-function neomacs-frame-shader-set-uniform "neomacs-surface")
(declare-function neomoon-has "neomoon-host")
(declare-function claude-main-session-id "claude")
(defvar neomoon-neomacs-fx)
(defvar neomoon-work-buffer)

(defgroup neomoon-wisp nil "Wisps of the live fixer's repairs." :group 'applications)

(defcustom neomoon-wisps t
  "Whether repairs of the live fixer show as wisps on Neomacs."
  :type 'boolean :group 'neomoon-wisp
  :set (lambda (symbol value)
         (set-default symbol value)
         (unless value (when (fboundp 'neomoon-wisp-clear) (neomoon-wisp-clear)))))

(defface neomoon-wisp-fast '((t :inherit font-lock-type-face))
  "Colour of a wisp while Haiku works on the repair.")
(defface neomoon-wisp-strong '((t :inherit font-lock-keyword-face))
  "Colour of a wisp while Sonnet works on the repair.")
(defcustom neomoon-wisp-patrol-interval 240
  "Mean seconds between idle patrols of a wisp, randomized by half; nil for none."
  :type '(choice (const :tag "No patrols" nil) number) :group 'neomoon-wisp)

(defface neomoon-wisp-hotfix '((t :inherit font-lock-string-face))
  "Colour of a wisp while the hotfix agent works on a repair.")
(defface neomoon-wisp-patrol'((t :inherit shadow))
  "Colour of a patrolling wisp.")
(defface neomoon-wisp-manager '((t :inherit font-lock-function-name-face))
  "Colour of the manager session's wisp.")
(defcustom neomoon-wisp-manager t
  "Whether the manager session has a wisp (it follows its turns and tool calls)."
  :type 'boolean :group 'neomoon-wisp)
(defcustom neomoon-wisp-manager-shape 'glow
  "Shape of the manager's wisp: `glow' (as the agents') or `bead' (a lozenge)."
  :type '(choice (const bead) (const glow)) :group 'neomoon-wisp)
(defcustom neomoon-wisp-pointer-reaction t
  "Whether a wisp reacts to the pointer.
Within 90 px it gets an impulse its mood shapes (shy flees, curious comes,
playful swerves, sleepy drifts slowly, others swerve a little away), and its
glow brightens on the GPU; the brightening applies at the next shader
install.  Off with reduced motion (`neomoon-neomacs-fx' nil)."
  :type 'boolean :group 'neomoon-wisp
  :set (lambda (sym val)
         (set-default sym val)
         (when (fboundp 'neomoon-wisp--track) (neomoon-wisp--track))))
;; Cal's niri compositor animates window resizes with
;;   animations { window-resize { spring damping-ratio=0.8 stiffness=600 epsilon=0.0001 } }
;; so a wisp's reaction to a frame resize (the wall push, bounce and wobble) is a hop on the same
;; spring, and the window and the wisps settle together.  Keep these equal to that setting.
(defcustom neomoon-wisp-resize-damping 0.8
  "Damping ratio of the wisps' resize hop (niri's `spring damping-ratio').
A change applies at the next shader install."
  :type 'number :group 'neomoon-wisp)
(defcustom neomoon-wisp-resize-stiffness 600
  "Stiffness of the wisps' resize hop (niri's `spring stiffness', mass 1).
A change applies at the next shader install."
  :type 'number :group 'neomoon-wisp)
(defface neomoon-wisp-done'((t :inherit success))
  "Colour of the pulse of an applied patch.")

(defface neomoon-wisp-exit-error '((t :foreground "#ff6a3d"))
  "Colour of the fizzle of a session that exited with an error.")

(defconst neomoon-wisp--hop 0.9 "Seconds of a hop.")
(defconst neomoon-wisp--fade 1.3 "Seconds from a fade's start until the slot is free.")
(defconst neomoon-wisp--slots 4 "Shader slots: two repairs, the patrol, the manager.")
(defconst neomoon-wisp--repairs 2 "Repairs at a time.")
(defconst neomoon-wisp--patrol-slot 2)
(defconst neomoon-wisp--manager-slot 3)
(defconst neomoon-wisp--manager-id "manager")
(defconst neomoon-wisp--patrol-id "patrol")
(defconst neomoon-wisp--idle 600 "Seconds without an event after which a wisp fades.")
(defconst neomoon-wisp--agent-slots '(2 1 0) "Slots an agent's wisp may take, in order.")
(defconst neomoon-wisp--agent-linger 4.0 "Seconds after a call before an agent's wisp wanders again.")
(defconst neomoon-wisp--agent-evict 5.0 "Seconds an agent must be quieter than a newcomer to give way.")
(defconst neomoon-wisp--agent-memory 600 "Seconds an agent without a wisp is remembered.")
(defconst neomoon-wisp--role-idle 120 "Seconds without a call after which a role session's wisp dives back.")

(defconst neomoon-wisp--shader "
// The fixer's hop: a damped second-order response y = 1 + e^(-a s)(-cos(wd s) + ((v0 - a)/wd)
// sin(wd s)), a = zeta w, wd = w sqrt(1 - zeta^2), w = 2 pi f.  f (1.5 to 2.25 Hz) and zeta
// (0.45 to 0.6) vary with the slot; v0 < 0 is the anticipation, a small step back first.
// The flight also bows sideways by sin(pi u) h, to a side drawn from the hop's start.  Elisp
// mirrors the response (`neomoon-wisp--hop-fraction') to start a retarget where the wisp is.
// mv 7 is the resize hop: the compositor's spring (SPRING_W, SPRING_Z, baked
// at install), starting at rest, the same for every slot.
fn hop_at(a: vec4<f32>, b: vec4<f32>, t: f32, seed: f32, mv: f32) -> vec3<f32> {
  let s = max(t - b.x, 0.0);
  let niri = mv > 6.5;
  // a kicked hop (movement 0 or 7, b.z in (-1, 0)) has a start velocity: b.z = (class + f) / 5 - 1,
  // v0 = (f - 0.5) * 256 distances a second along the hop.  Classes 0 to 2 are the pointer's
  // impulse (a normal, a heavy drag and a springy spring); class 3 is a retarget on the slot's own
  // spring and 4 on the compositor's: they carry the speed the wisp had, and b.y <= -2 then holds
  // its sideways part, -20 - vp distances a second.  A kicked hop does not bow.
  let kicked = (mv < 0.5 || niri) && b.z > -0.999 && b.z < 0.0;
  let kk = (b.z + 1.0) * 5.0;
  let kc = floor(kk);
  let kf = select(select(2.0, 1.0, kc < 1.5), 2.5, kc > 1.5);
  let kz = select(select(0.55, 0.9, kc < 1.5), 0.35, kc > 1.5);
  let own = select(niri, kc > 3.5, kicked && kc > 2.5);
  let pk = kicked && kc < 2.5;
  let zeta = select(select(0.45 + 0.05 * seed, SPRING_Z, own), kz, pk);
  let w = select(select(6.28318 * (1.5 + 0.25 * seed), SPRING_W, own), 6.28318 * kf, pk);
  let al = zeta * w;
  let wd = w * sqrt(1.0 - zeta * zeta);
  let v0 = select(select(-3.0, 0.0, niri), (kk - kc - 0.5) * 256.0, kicked);
  let vp = select(0.0, -20.0 - b.y, kicked && b.y < -1.5);
  let ex = exp(-al * s);
  let y = 1.0 + ex * (-cos(wd * s) + ((v0 - al) / wd) * sin(wd * s));
  let u = clamp(s / 0.9, 0.0, 1.0);
  let dv = a.zw - a.xy;
  let dist = length(dv);
  let side = select(-1.0, 1.0, hash1(b.x * 7.31 + seed) > 0.5);
  let perp = vec2<f32>(-dv.y, dv.x) / max(dist, 1.0);
  let bow = perp * sin(3.14159 * u) * min(40.0, 0.18 * dist) * side * select(1.0, 0.0, kicked);
  // the sideways part of a carried speed: it starts at vp * dist and dies away
  let slide = perp * (vp * dist * ex * sin(wd * s) / wd);
  return vec3<f32>(a.xy + dv * y + bow + slide, u);
}

// A hash with no sin: exact in f32 for the integers and small fractions it is fed, so that
// Elisp (`neomoon-wisp--hash1') draws the same numbers and can start a flight where the
// shader has the wisp.  The argument is first taken modulo 1024 to keep the products small.
fn hash1(x: f32) -> f32 {
  let y = fract(x / 1024.0) * 1024.0;
  return fract(y * 0.7548776662 + y * y * 0.0137);
}

fn vnoise(x: f32) -> f32 {
  let i = floor(x);
  return mix(hash1(i), hash1(i + 1.0), smoothstep(0.0, 1.0, fract(x)));
}

// Where a wisp is at time t, and how far along its flight (0 to 1).  mv 0 is the fixer's
// 0.9 s hop.  The others are computed from the slot's parameters alone, so Elisp writes
// them once: 1 wander (anchor a.zw, a noise-driven meander, now and then a detour to the
// point a.xy that caught its eye), 2 mission (a direct flight a.xy to a.zw, a slight
// overshoot, then a settle), 3 working along lines at a.zw, 4 working in circles at a.zw.
fn path_at(a: vec4<f32>, b: vec4<f32>, t: f32, seed: f32, mv: f32) -> vec3<f32> {
  if (mv < 0.5 || mv > 6.5) { return hop_at(a, b, t, seed, mv); }
  let ph = seed * 3.7 + fract(b.x * 0.137) * 20.0;
  let dist = distance(a.xy, a.zw);
  let k = clamp((t - b.x) / (0.4 + dist / 1400.0), 0.0, 1.0);
  let c = k - 1.0;
  let fly = mix(a.xy, a.zw, 1.0 + 2.0 * c * c * c + c * c);
  let since = t - b.x;
  if (mv > 4.5 && mv < 5.5) {
    // 5 play (Vibe): a slow flight a.xy to a.zw, then a lazy meander round a.zw with a
    // curiosity detour, on a longer cycle, to a place derived from the cycle's hash
    let k2 = clamp(since / (3.0 + dist / 150.0), 0.0, 1.0);
    let c2 = k2 - 1.0;
    let fly2 = mix(a.xy, a.zw, 1.0 + 2.0 * c2 * c2 * c2 + c2 * c2);
    let calm2 = 0.4 + 0.6 * smoothstep(3.0, 9.0, since);
    let o2 = calm2 * vec2<f32>(sin(t * 0.19 + ph) * 50.0 + sin(t * 0.19 * 1.41421 + ph * 1.7) * 26.0
                                 + (vnoise(t * 0.13 + ph) - 0.5) * 40.0,
                               cos(t * 0.15 + ph * 2.3) * 34.0 + sin(t * 0.15 * 1.61803 + ph) * 16.0
                                 + (vnoise(t * 0.11 + ph * 3.0) - 0.5) * 28.0);
    let cyc2 = 16.0 + seed;
    let n2 = floor((t + ph * 3.0) / cyc2);
    let f2 = fract((t + ph * 3.0) / cyc2);
    let dv = vec2<f32>(hash1(n2 + seed * 3.1) - 0.5, hash1(n2 * 1.7 + seed * 5.3) - 0.5) * 240.0;
    let bump2 = select(0.0, sin(3.14159 * clamp((f2 - 0.2) / 0.5, 0.0, 1.0)), hash1(n2 + seed * 7.0) > 0.35);
    return vec3<f32>(fly2 + (o2 + dv * bump2) * smoothstep(0.6, 1.0, k2), 1.0);
  }
  if (mv > 5.5) {
    // 6 glide (a recipe's wander): a flight a.xy to a.zw that ends in the idle meander, so a
    // new target is always reached from where the wisp is; the detour goes to a hashed place
    let calm = 0.4 + 0.6 * smoothstep(1.0, 5.0, since);
    let o = calm * vec2<f32>(sin(t * 0.37 + ph) * 30.0 + sin(t * 0.37 * 1.41421 + ph * 1.7) * 16.0
                               + (vnoise(t * 0.23 + ph) - 0.5) * 24.0,
                             cos(t * 0.29 + ph * 2.3) * 20.0 + sin(t * 0.29 * 1.61803 + ph) * 10.0
                               + (vnoise(t * 0.21 + ph * 3.0) - 0.5) * 18.0);
    let cyc = 9.0 + seed;
    let n = floor((t + ph * 3.0) / cyc);
    let f = fract((t + ph * 3.0) / cyc);
    let dv = vec2<f32>(hash1(n + seed * 3.1) - 0.5, hash1(n * 1.7 + seed * 5.3) - 0.5) * 120.0;
    let bump = select(0.0, sin(3.14159 * clamp((f - 0.25) / 0.35, 0.0, 1.0)), hash1(n + seed * 7.0) > 0.5);
    return vec3<f32>(fly + (o + dv * bump) * smoothstep(0.7, 1.0, k), k);
  }
  if (mv < 1.5) {
    // layered idle wander: Lissajous terms at irrational ratios (1, sqrt 2, golden) plus smooth
    // value noise, calmer (0.4 of its size) just after landing, full from about 5 s on
    let calm = 0.4 + 0.6 * smoothstep(1.0, 5.0, since);
    let o = calm * vec2<f32>(sin(t * 0.37 + ph) * 30.0 + sin(t * 0.37 * 1.41421 + ph * 1.7) * 16.0
                               + (vnoise(t * 0.23 + ph) - 0.5) * 24.0,
                             cos(t * 0.29 + ph * 2.3) * 20.0 + sin(t * 0.29 * 1.61803 + ph) * 10.0
                               + (vnoise(t * 0.21 + ph * 3.0) - 0.5) * 18.0);
    let cyc = 9.0 + seed;
    let n = floor((t + ph * 3.0) / cyc);
    let f = fract((t + ph * 3.0) / cyc);
    let bump = select(0.0, sin(3.14159 * clamp((f - 0.25) / 0.35, 0.0, 1.0)), hash1(n + seed * 7.0) > 0.5);
    let wander = mix(a.zw + o, a.xy, bump * 0.9);
    return vec3<f32>(mix(a.zw, wander, smoothstep(0.0, 2.0, since)), 1.0);
  }
  var off = vec2<f32>(0.0);
  if (mv > 3.5) {
    off = vec2<f32>(cos(t * 1.6 + ph), sin(t * 1.6 + ph) * 0.7) * 22.0;
  } else if (mv > 2.5) {
    let row = floor(fract(t * 0.35 + ph) * 3.0) - 1.0;
    off = vec2<f32>(sin(t * 2.0 + ph) * 16.0 + sin(t * 7.0 + ph) * 3.0, row * 6.0);
  } else {
    off = vec2<f32>(sin(t * 3.0 + ph), cos(t * 2.3 + ph)) * 1.5 * (1.0 - k);
  }
  return vec3<f32>(fly + off * smoothstep(0.7, 1.0, k), k);
}

// A slot's place (xy) and whether it is lit (z), for the separation between wisps.
fn slot_pos(a: vec4<f32>, b: vec4<f32>, seed: f32) -> vec3<f32> {
  let mode = floor(b.w / 262144.0) % 4.0;
  let mv = floor(b.w / 2097152.0) % 8.0;
  return vec3<f32>(path_at(a, b, u.iTime, seed, mv).xy, select(0.0, 1.0, mode > 0.5));
}

// How far the other lit wisps push slot i (px): up to 22 within 90 px, away from each.
fn push_one(me: vec3<f32>, other: vec3<f32>, tie: f32) -> vec2<f32> {
  if (me.z < 0.5 || other.z < 0.5) { return vec2<f32>(0.0); }
  let dv = me.xy - other.xy + vec2<f32>(0.01 * tie, 0.0);
  return normalize(dv) * 22.0 * (1.0 - smoothstep(0.0, 90.0, length(dv)));
}

fn push_from(me: vec3<f32>, o1: vec3<f32>, o2: vec3<f32>, o3: vec3<f32>, tie: f32) -> vec2<f32> {
  return push_one(me, o1, tie + 1.0) + push_one(me, o2, tie + 2.0) + push_one(me, o3, tie + 3.0);
}

fn wisp(p: vec2<f32>, a: vec4<f32>, b: vec4<f32>, s: f32, seed: f32, sep: vec2<f32>) -> vec3<f32> {
  let mode = floor(b.w / 262144.0) % 4.0;
  if (mode < 0.5) { return vec3<f32>(0.0); }
  let col6 = vec3<f32>(b.w % 64.0, floor(b.w / 64.0) % 64.0, floor(b.w / 4096.0) % 64.0) / 63.0;
  let t = u.iTime;
  let mv = floor(b.w / 2097152.0) % 8.0;
  let h = path_at(a, b, t, seed, mv);
  let working = select(0.0, smoothstep(0.6, 1.0, h.z), abs(mode - 3.0) < 0.5);
  let bead = seed > 2.5 && floor(b.w / 1048576.0) % 2.0 > 0.5;
  var drift = vec2<f32>(sin(t * 1.3 + seed * 2.1) * 3.0 + sin(t * 0.7 + seed) * 2.0,
                        cos(t * 1.1 + seed * 1.7) * 2.5);
  var orbit = vec2<f32>(cos(t * 1.05 + seed * 3.0), sin(t * 1.05 + seed * 3.0) * 0.6) * 9.0;
  if (bead) {
    drift = vec2<f32>(0.0);
    orbit = vec2<f32>(sin(t * 1.7) * 6.0, 0.0);
  }
  if (mv > 0.5 && mv < 6.5) {
    drift = vec2<f32>(0.0);
    orbit = vec2<f32>(0.0);
  }
  // wanderers (1, 5) keep apart: a soft push from the others' analytic places
  let wanders = select(0.0, 1.0, mv > 0.5 && (mv < 1.5 || (mv > 4.5 && mv < 6.5)));
  var pos = (h.xy + mix(drift, orbit, working) + sep * wanders) * s;
  // pointer reaction (REACT_K 0 turns it off): the glow brightens as the pointer nears, gated by
  // a slow noise (interest), and its stretch axis tilts toward the pointer.  The wisp itself does
  // not move for it: Elisp gives it an impulse (a kicked hop, see hop_at).  iMouse is physical
  // px, y up.
  var near = 0.0;
  var hover = 0.0;
  var axis = vec2<f32>(1.0, 0.0);
  var stretch = 1.0;
  if (REACT_K > 0.5 && (u.iMouse.x + u.iMouse.y) > 0.5) {
    let pq = vec2<f32>(u.iMouse.x, u.iResolution.y - u.iMouse.y);
    let dq = distance(pos, pq) / s;
    let ni = 0.5 + 0.25 * sin(t * 0.21 + seed * 2.3) + 0.25 * sin(t * 0.37 + seed * 5.1);
    let interest = smoothstep(0.2, 0.8, ni);
    let toward = normalize(pq - pos + vec2<f32>(0.001));
    near = (1.0 - smoothstep(20.0, 140.0, dq)) * interest;
    hover = 1.0 - smoothstep(14.0, 22.0, dq);
    axis = toward;
    stretch = 1.0 + 0.1 * near;
  }
  // squash and stretch: along the analytic velocity (a finite difference of the closed-form
  // path), 1 + 0.0006 |v| (v in px/s) up to 1.6, thinner across so the area holds
  let hv = path_at(a, b, t - 0.04, seed, mv);
  let vel = (h.xy - hv.xy) / 0.04;
  let spd = length(vel);
  let sk = min(0.6, 0.0006 * spd);
  axis = normalize(mix(axis, vel / max(spd, 1.0), clamp(sk * 3.0, 0.0, 1.0)) + vec2<f32>(0.001, 0.0));
  stretch = stretch + sk;
  var d = distance(p, pos) / s;
  let dc = d;   // the true distance: rings measure from it, so a bead's pulse stays round
  if (bead) {
    let q = (p - pos) / s;
    d = length(vec2<f32>(max(abs(q.x) - 3.5, 0.0), q.y * 1.6));
  } else {
    let q = (p - pos) / s;
    d = length(vec2<f32>(dot(q, axis) / stretch, dot(q, vec2<f32>(-axis.y, axis.x)) * sqrt(stretch)));
  }
  let rgb = pow(col6,vec3<f32>(2.2));
  var trail = 0.0;
  var ember = vec3<f32>(0.0);
  if (bead) {
    for (var j = 1; j <= 4; j = j + 1) {
      let g = path_at(a, b, t - 0.16 * f32(j), seed, mv);
      let gd = distance(p, g.xy * s) / s;
      trail = trail + exp(-gd * gd / 1.2) * 0.4 * (1.0 - f32(j) / 5.0)
                      * smoothstep(1.0, 6.0, distance(g.xy, h.xy));
    }
  } else {
    // a stateless tail and wake, only for pixels inside a circle that covers the last 1.3 s of
    // the path (every sample below is the closed-form path at an earlier time, none is stored)
    let gt = path_at(a, b, max(t - 1.3, b.x), seed, mv);
    let bc = (h.xy + gt.xy) * 0.5;
    let br = 0.5 * distance(h.xy, gt.xy) + 70.0;
    if (distance(p / s, bc) < br) {
      // tail: 8 tapering dots from the head back 0.56 s, never before the last hop event;
      // the head's own hue, then white-hot, then ember orange, then nothing
      for (var j = 1; j <= 8; j = j + 1) {
        let f = f32(j) / 8.0;
        let g = path_at(a, b, t - min(0.07 * f32(j), max(t - b.x, 0.0)), seed, mv);
        let gd = distance(p, (g.xy + drift) * s) / s;
        let hue = mix(mix(rgb, vec3<f32>(1.0), 0.45), vec3<f32>(1.0, 0.4, 0.08), smoothstep(0.1, 0.9, f));
        ember = ember + hue * exp(-gd * gd / (10.0 * (1.0 - 0.6 * f))) * 0.2 * (1.0 - f)
                        * smoothstep(1.0, 6.0, distance(g.xy, h.xy));
      }
      // wake: 6 sparks, each born where the wisp was moving at hashed times (birth = floor
      // ((t - phase) / life) life + phase), drifting up as they fade over about 1.2 s
      for (var i = 0; i < 6; i = i + 1) {
        let fi = f32(i);
        let life = 1.0 + 0.4 * hash1(fi * 3.1 + seed * 11.0);
        let ph2 = hash1(fi * 7.7 + seed * 5.0) * life;
        let n = floor((t - ph2) / life);
        let birth = n * life + ph2;
        if (birth < b.x + 0.1) { continue; }
        let age = (t - birth) / life;
        let g0 = path_at(a, b, birth, seed, mv);
        let g1 = path_at(a, b, birth - 0.12, seed, mv);
        let moving = smoothstep(2.0, 10.0, distance(g0.xy, g1.xy));
        let sp = g0.xy + vec2<f32>((hash1(n * 1.37 + fi * 9.1 + seed) - 0.5) * 16.0,
                                   -age * 14.0 + (hash1(n * 2.11 + fi * 4.3 + seed) - 0.5) * 8.0);
        let sd = distance(p, sp * s) / s;
        ember = ember + vec3<f32>(1.0, 0.55, 0.2) * exp(-sd * sd / 1.6) * (1.0 - age) * (1.0 - age) * moving * 0.7;
      }
    }
  }
  var fade = 1.0;
  // b.z: -1 none, 0 or more the start of a fade out, -2 or less (-2 - start) a fade in
  if (b.z >= 0.0 && seed < 2.5) { fade = 1.0 - clamp((t - b.z) / 1.2, 0.0, 1.0); }
  if (b.z <= -2.0) { fade = clamp((t + b.z + 2.0) / 0.8, 0.0, 1.0); }
  // a hot core and a soft halo, tone-mapped so overlaps never clip
  let core = exp(-(d / 7.5) * (d / 7.5) * 4.0);
  let halo = 1.0 / pow(1.0 + (d / 12.0) * (d / 12.0), 1.5);
  var glow = 1.0 - exp(-(core * 1.5 + halo * 0.3));
  if (bead) { glow = (1.0 - smoothstep(1.4, 2.6, d)) * 0.85 + exp(-d * d / 20.0) * 0.2; }
  // play: a very soft pool of light around the wisp
  if (mv > 4.5 && mv < 5.5) { glow = glow * 0.85 + exp(-d * d / 1400.0) * 0.1; }
  // no free-running flicker: a very faint shimmer, and a brightening on each pulse the agent's
  // board row shows (b.y), so the wisp beats exactly when the row does
  let beat = select(0.0, 1.0 - clamp((t - b.y) / 0.5, 0.0, 1.0), b.y >= 0.0 && t >= b.y);
  // a faint flicker at two incommensurate rates (0.3 and 0.47 Hz); idle wisps (wander, play)
  // also breathe like fireflies, pow(0.5 + 0.5 sin, 3) with a phase of their own
  let flick = 0.03 * sin(t * 1.885 + seed * 2.0) + 0.03 * sin(t * 2.953 + seed * 3.3);
  let idle = select(0.0, 1.0, mv > 0.5 && (mv < 1.5 || (mv > 4.5 && mv < 6.5)));
  let fly = pow(0.5 + 0.5 * sin(t * 2.2 + seed * 1.9), 3.0);
  glow = glow * (0.85 + flick + 0.12 * idle * fly + 0.5 * beat * beat + 0.3 * near);
  var col = rgb * (glow + trail) + ember;
  // hover: the pointer resting on the wisp outlines it with a soft ring and brightens it, no text
  col = col + mix(rgb, vec3<f32>(1.0), 0.4) * hover * (exp(-(dc - 14.0) * (dc - 14.0) / 3.0) * 0.7 + 0.25 * glow);
  if (b.y >= 0.0) {
    let pt = t - b.y;
    if (pt >= 0.0 && pt < 0.9) {
      let r = 5.0 + 45.0 * pt;
      col = col + rgb * exp(-(dc - r) * (dc - r) / 8.0) * (1.0 - pt / 0.9) * 0.6;
    }
  }
  if (abs(mode - 2.0) < 0.5) { col = col * 0.45 * (0.6 + 0.4 * sin(t * 23.0 + d)); }
  return col * fade;
}

fn layer_wisp(p: vec2<f32>, base: vec4<f32>) -> vec4<f32> {
  let s = max(u.iResolution.z, 1.0);
  let q0 = slot_pos(u_a0(), u_b0(), 0.0);
  let q1 = slot_pos(u_a1(), u_b1(), 1.0);
  let q2 = slot_pos(u_a2(), u_b2(), 2.0);
  let q3 = slot_pos(u_a3(), u_b3(), 3.0);
  let m = wisp(p, u_a3(), u_b3(), s, 3.0, push_from(q3, q0, q1, q2, 0.0));
  var rgb = base.rgb * (1.0 - clamp(1.6 * (m.x + m.y + m.z), 0.0, 0.6));
  let add = wisp(p, u_a0(), u_b0(), s, 0.0, push_from(q0, q1, q2, q3, 0.0))
            + wisp(p, u_a1(), u_b1(), s, 1.0, push_from(q1, q0, q2, q3, 0.0))
            + wisp(p, u_a2(), u_b2(), s, 2.0, push_from(q2, q0, q1, q3, 0.0)) + m;
  return vec4<f32>(rgb + add, base.a);
}
" "The wisp layer of the frame shader (`neomoon-gpu-fx'): a wisp per slot.
Per slot I: aI = from x y, to x y (frame pixels, top left);
bI = hop start, pulse start (-1 none), fade start (-1 none), and one packed
integer (exact in a float): the colour as three 6-bit channels
\(r + 64 g + 4096 b), then 262144 * mode (0 off, 1 lit, 2 fizzle,
3 working: breathes and circles once arrived), then 1048576 when the
manager's wisp is a bead, then 2097152 * movement (0 the fixer's 0.9 s
hop, 1 wander, 2 mission, 3 working along lines, 4 working in circles, 7 the
same hop on the resize spring,
5 play: a slow flight, a lazy meander with detours and a soft pool of light;
see `path_at': an agent's path is computed in the shader from a, b.x and
the slot, never pushed per frame).  The renderer allows 8 vec4 uniforms,
so this is all of them.  A moving wisp trails four faint ghosts,
0.3 s.
Slot 3 is the manager's: with the bead flag (`neomoon-wisp-manager-shape'
bead) a soft lozenge that slides left and right while working and trails
counted tick dots.")

(defvar neomoon-wisp--origin nil "`float-time' when the shader was installed, or nil.")
(defvar neomoon-wisp--play nil "Nil, `gather' or `scatter' (the last phase) while wisps play.")
(defvar neomoon-wisp--frame nil "The frame the wisps' positions are measured in.")
(defvar neomoon-wisp--wisps nil
  "Live wisps: plists :id :slot :to (X . Y) :rgb :mode :pulse :fade :seen.")
(defvar neomoon-wisp--waiting nil "Events of repairs waiting for a slot, oldest first.")
(defvar neomoon-wisp--failed nil "Non-nil once the shader failed: wisps stay off.")
(defvar neomoon-wisp--agents nil
  "Agents with a wisp or waiting for a slot: alist ID -> plist :type :seen :role.")
(defvar neomoon-wisp--held)

;;; Why a wisp does what it does
;;
;; Every behaviour change stamps a cause, (SYMBOL . TEXT): a caller of `neomoon-wisp--move' wraps it
;; in `neomoon-wisp--because', other changes (a recipe starting, a fade) call `neomoon-wisp-cause'.
;; A wisp keeps the last `neomoon-wisp-cause-ring-size' in :causes (newest first, a repeat of the
;; newest only counts up :n) and each new one is appended to `neomoon-wisp-cause-log-file'.
;; `neomoon-wisp-inspect' (hover popup, SPC t v) shows them.

(defvar neomoon-wisp--why nil "The cause (SYMBOL . TEXT) of the move being made, bound by callers.")
(defconst neomoon-wisp-cause-ring-size 10 "Causes kept for each wisp.")
(defcustom neomoon-wisp-cause-log-file "~/claude/.services/wisp-chat/behavior.jsonl"
  "Where every change of behaviour and its cause is logged, a JSON object a line.
Nil logs nothing."
  :type '(choice (const nil) file) :group 'neomoon-wisp)

(defmacro neomoon-wisp--because (sym text &rest body)
  "Run BODY with its moves caused by SYM (a symbol) and TEXT (a short string)."
  (declare (indent 2))
  `(let ((neomoon-wisp--why (cons ,sym ,text))) ,@body))

(defun neomoon-wisp--cause-log (w entry)
  "Append ENTRY, a cause of wisp W, to the behaviour log."
  (when neomoon-wisp-cause-log-file
    (ignore-errors
      (let ((file (expand-file-name neomoon-wisp-cause-log-file)))
        (make-directory (file-name-directory file) t)
        (write-region (concat (json-serialize
                               (list :time (format-time-string "%FT%T%z" (plist-get entry :time))
                                     :wisp (format "%s" (plist-get w :id))
                                     :cause (symbol-name (plist-get entry :sym))
                                     :text (plist-get entry :text)
                                     :mv (or (plist-get entry :mv) 0)))
                              "\n")
                      nil file t 'silent)))))

(defun neomoon-wisp-cause (w sym text)
  "Note that wisp W now does what it does because of SYM and TEXT.
The same cause again as the newest only counts up its :n."
  (let ((head (car (plist-get w :causes))))
    (plist-put w :cause (cons sym text))
    (if (and head (eq (plist-get head :sym) sym) (equal (plist-get head :text) text))
        (plist-put head :n (1+ (or (plist-get head :n) 1)))
      (let ((entry (list :time (float-time) :sym sym :text text :n 1
                         :mv (plist-get w :mv) :to (plist-get w :to))))
        (plist-put w :causes (seq-take (cons entry (plist-get w :causes)) neomoon-wisp-cause-ring-size))
        (neomoon-wisp--cause-log w entry)))))

(defun neomoon-wisp--where (file line)
  "FILE and LINE as \"foo.el:120\" for a cause."
  (if file (format "%s%s" (file-name-nondirectory file) (if line (format ":%s" line) "")) "no file"))

(defvar neomoon-wisp--asker nil "Id of the wisp waiting at the cursor, or nil.")
(defvar claude-transcript-stream-change-hook)
(defvar claude-transcript-stream-drawn-hook)
(defvar claude-transcript-view-entered-hook)
(defvar neomoon-wisp--wrote-at 0.0 "When a streaming reply last made the manager's wisp write.")
(defvar claude-transcript-stream--state)
(defvar claude-transcript-stream--tool)
(declare-function claude-transcript--main-buffer-p "claude-transcript")

(defvar neomoon-slot-idle-render)
(declare-function neomoon-slot-quiet-p "neomoon-slot")

(defun neomoon-wisp--slot-ok-p ()
  "Non-nil unless this is the idle slot (it animates only on request)."
  (or (not (fboundp 'neomoon-slot-quiet-p)) (not (neomoon-slot-quiet-p))
      (bound-and-true-p neomoon-slot-idle-render)))

(defun neomoon-wisp--gpu-p ()
  "Non-nil when wisps can be drawn."
  (and neomoon-wisps (neomoon-wisp--slot-ok-p)(bound-and-true-p neomoon-neomacs-fx) (not neomoon-wisp--failed)
       (fboundp 'neomacs-frame-shader)
       (seq-some #'display-graphic-p (frame-list))
       (require 'neomoon-host nil t) (neomoon-has 'gpu-fx)))

(defun neomoon-wisp--now ()
  "Seconds on the shader's clock (Neomacs' iTime, see `neomoon-gpu-fx-now')."
  (if neomoon-wisp--origin
      (+ (- (float-time) neomoon-wisp--origin) neomoon-gpu-fx--lead)
    0.0))

;;; Where a wisp goes

(defun neomoon-wisp--graphic-frame ()
  "The frame to draw on: the selected one if graphic, else any graphic one."
  (if (display-graphic-p (selected-frame)) (selected-frame)
    (seq-find #'display-graphic-p (frame-list))))

(defun neomoon-wisp--at (window pos)
  "Frame pixel (X . Y) of POS in WINDOW, or nil when it is not in view."
  (when-let* ((xy (pos-visible-in-window-p pos window t)))
    (let ((edges (window-inside-pixel-edges window)))
      (cons (+ (nth 0 edges) (nth 0 xy) 4)
            (+ (nth 1 edges) (nth 1 xy) (/ (frame-char-height (window-frame window)) 2))))))

(defun neomoon-wisp--corner (window)
  "A spot inside the top right corner of WINDOW."
  (let ((edges (window-inside-pixel-edges window)))
    (cons (- (nth 2 edges) 28) (+ (nth 1 edges) 20))))

(defun neomoon-wisp--host ()
  "The wisps' live frame, re-homed to a live graphic frame when theirs was deleted."
  (unless (frame-live-p neomoon-wisp--frame)
    (setq neomoon-wisp--frame (or (neomoon-wisp--graphic-frame) (selected-frame))))
  neomoon-wisp--frame)

(defun neomoon-wisp--rehome (frame)
  "On the deletion of FRAME, move the wisps to a surviving frame."
  (when (eq frame neomoon-wisp--frame)
    (setq neomoon-wisp--frame
          (seq-find (lambda (f) (and (not (eq f frame)) (frame-live-p f))) (frame-list)))))

(defun neomoon-wisp--windows ()
  "The live windows of the wisps' frame."
  (when (frame-live-p neomoon-wisp--frame) (window-list neomoon-wisp--frame 'nomini)))

(defun neomoon-wisp--source-spot (file function)
  "Where FUNCTION of FILE is, in a window already showing FILE; else nil."
  (when (and (stringp file) (not (string-empty-p file)))
    (seq-some
     (lambda (w)
       (let ((name (buffer-file-name (window-buffer w))))
         (when (and name (string-suffix-p (file-name-nondirectory file) name)
                    (string-suffix-p file name))
           (or (and (stringp function) (not (string-empty-p function))
                    (with-current-buffer (window-buffer w)
                      (save-excursion
                        (goto-char (point-min))
                        (when (re-search-forward (concat "^(\\(?:cl-\\)?defun[ \t]+\\("
                                                         (regexp-quote function) "\\)[ \t\n(]")
                                                 nil t)
                          (neomoon-wisp--at w (match-end 1))))))
               (neomoon-wisp--corner w)))))
     (neomoon-wisp--windows))))

(defun neomoon-wisp--work-spot (id)
  "Where the error ID's row is on a Work page in view; else nil."
  (seq-some
   (lambda (w)
     (when (equal (buffer-name (window-buffer w)) (bound-and-true-p neomoon-work-buffer))
       (with-current-buffer (window-buffer w)
         (when-let* ((at (text-property-any (point-min) (point-max) 'neomoon-repair-id id)))
           (neomoon-wisp--at w (save-excursion (goto-char at) (line-end-position)))))))
   (neomoon-wisp--windows)))

(defun neomoon-wisp--fallback ()
  "The corner of the selected window of the wisps' frame."
  (neomoon-wisp--corner (frame-selected-window (neomoon-wisp--host))))

(defun neomoon-wisp--colour (face)
  "FACE's foreground as a vector of three floats."
  (let ((c (ignore-errors (face-foreground face nil t))))
    (apply #'vector (or (and c (ignore-errors (color-name-to-rgb c))) '(0.7 0.85 1.0)))))

;;; The shader

(defun neomoon-wisp--shape-flag ()
  "1 for the bead shape of the manager's wisp, 0 for the glow."
  (if (eq neomoon-wisp-manager-shape 'bead) 1 0))

(defun neomoon-wisp--pack (w)
  "Wisp W's colour, mode and the bead flag as one integer float (see the shader)."
  (let ((rgb (plist-get w :rgb)))
    (float (+ (cl-loop for ch below 3 for scale = 1 then (* scale 64)
                       sum (* scale (round (* 63 (max 0.0 (min 1.0 (aref rgb ch)))))))
              (* 262144 (plist-get w :mode))
              (* 1048576 (neomoon-wisp--shape-flag))
              (* 2097152 (or (plist-get w :mv) 0))))))

(defun neomoon-wisp--resize-spring ()
  "The resize hop's spring as (OMEGA . ZETA): omega = sqrt(stiffness), mass 1."
  (cons (sqrt (float neomoon-wisp-resize-stiffness)) (float neomoon-wisp-resize-damping)))

(defun neomoon-wisp--install ()
  "Install the frame shader with every slot off; non-nil on success."
  (or neomoon-wisp--origin
      (condition-case err
          (progn
            (require 'neomoon-wisp-label nil t)   ; defines the label layer the wisp brings along
            (neomoon-gpu-fx-start
             'wisp
             (thread-last neomoon-wisp--shader
                          (string-replace "REACT_K" (if neomoon-wisp-pointer-reaction "1.0" "0.0"))
                          (string-replace "SPRING_W" (format "%.4f" (car (neomoon-wisp--resize-spring))))
                          (string-replace "SPRING_Z" (format "%.4f" (cdr (neomoon-wisp--resize-spring)))))
             (cl-loop for i below neomoon-wisp--slots
                      append (list (cons (intern (format "a%d" i)) [0 0 0 0])
                                   (cons (intern (format "b%d" i))
                                         (vector 0 -1 -1 (neomoon-wisp--pack '(:rgb [0 0 0] :mode 0)))))))
            (setq neomoon-wisp--origin (neomoon-gpu-fx-origin))
            ;; The sweep frees faded slots and removes the shader.
            (neomoon-sched-every 2 #'neomoon-wisp--sweep 'wisp-sweep)
            t)
        (error (setq neomoon-wisp--failed t)
               (display-warning 'neomoon-wisp (format "The wisp shader failed, wisps are off: %S" err)
                                :error)
               nil))))

(defun neomoon-wisp--uninstall ()
  "Remove the frame shader and the sweep."
  (neomoon-sched-cancel 'wisp-sweep)
  (neomoon-sched-cancel 'wisp-manager-roam)
  (neomoon-sched-cancel 'wisp-play)
  (neomoon-sched-cancel 'wisp-resize)
  (neomoon-sched-cancel 'wisp-ask)
  (setq neomoon-wisp--asker nil)
  (setq neomoon-wisp--held nil neomoon-wisp--play nil)
  (dolist (e neomoon-wisp--agents) (neomoon-sched-cancel (format "wisp-agent-%s" (car e))))
  (setq neomoon-wisp--agents nil)
  (when neomoon-wisp--origin (neomoon-gpu-fx-stop 'wisp))
  (setq neomoon-wisp--origin nil neomoon-wisp--wisps nil))

(defun neomoon-wisp--set (name value)
  "Write uniform NAME, or end the wisps if the shader is gone."
  (neomoon-wisp--set-all (list (cons name value))))

(defun neomoon-wisp--set-all (alist)
  "Write the (NAME . VALUE) uniforms of ALIST in one update.
End the wisps if the shader is gone."
  (condition-case nil (neomoon-gpu-fx-set-uniforms alist)
    (error (neomoon-wisp--uninstall))))

(defun neomoon-wisp--push (w &optional from)
  "Write wisp W's uniforms; a hop from FROM when given."
  (let* ((i (plist-get w :slot))
         (to (plist-get w :to))
         (from (or from to)))
    (neomoon-wisp--set-all
     (list (cons (intern (format "a%d" i)) (vector (car from) (cdr from) (car to) (cdr to)))
           (neomoon-wisp--b w)))))

(defun neomoon-wisp--push-b (w)
  "Write the timing and colour uniforms of wisp W, not its place."
  (neomoon-wisp--set-all (list (neomoon-wisp--b w))))

(defun neomoon-wisp--b (w)
  "The (NAME . VALUE) timing and colour uniform of wisp W."
  (let ((i (plist-get w :slot)))
    (cons (intern (format "b%d" i))
                       (vector (or (plist-get w :hop) 0) (or (plist-get w :pulse)
                                   ;; a carried retarget's sideways speed (see `hop_at')
                                   (and (plist-get w :kick) (plist-get w :vperp)
                                        (- -20.0 (plist-get w :vperp)))
                                   -1)
                               ;; fade out from :fade, else fade in from :born (as -2 - start)
                               (or (plist-get w :fade)
                                   (plist-get w :kick)
                                   (and (plist-get w :born) (- -2.0 (plist-get w :born)))
                                   -1)
                               (neomoon-wisp--pack w)))))

(defun neomoon-wisp--rebase (delta)
  "The shader was installed again and its clock went back DELTA seconds.
Follow the new origin, move every stored time with it and write the wisps
again, so Lisp's `neomoon-wisp--path-at' still agrees with the shader."
  (when neomoon-wisp--origin
    (setq neomoon-wisp--origin (neomoon-gpu-fx-origin))
    (dolist (w neomoon-wisp--wisps)
      (dolist (k '(:hop :pulse :fade :born))
        (let ((v (plist-get w k)))
          (when (and (numberp v) (not (eql v 0))) (plist-put w k (- v delta)))))
      (neomoon-wisp--push w (plist-get w :from)))))
(add-hook 'neomoon-gpu-fx-install-hook #'neomoon-wisp--rebase)

(defun neomoon-wisp--frame-size ()
  "The wisps' frame as (WIDTH . HEIGHT) in pixels."
  (let ((f (if (frame-live-p neomoon-wisp--frame) neomoon-wisp--frame (selected-frame))))
    (cons (frame-pixel-width f) (frame-pixel-height f))))

;;; The frame's walls
;;
;; A resize moves the walls: once the burst settles, every wisp gets one hop from where the shader has
;; it.  Near a moved edge it is pushed along and bounces off it; all get an air wobble that grows with
;; how far the frame changed.

(defconst neomoon-wisp--wall-reach 90.0 "Pixels from an edge within which the moving wall pushes a wisp.")
(defconst neomoon-wisp--wall-bounce 36.0 "Pixels a wisp is kicked off the wall it was pushed by.")
(defconst neomoon-wisp--air-max 60.0 "Pixels the air wobble is at most.")
(defvar neomoon-wisp--margin)
(defvar neomoon-wisp--held)
(defvar neomoon-wisp--last-size nil "The frame size (W . H) at the last size change.")
(defvar neomoon-wisp--size-before nil "The frame size (W . H) before the pending resize burst, or nil.")

(defun neomoon-wisp--wall-axis (v old new)
  "V's coordinate along one axis after the far wall moved from OLD to NEW."
  (cond ((= old new) v)
        ((<= v (- old neomoon-wisp--wall-reach)) v)
        ((> new old) (min v (- new neomoon-wisp--margin)))
        (t (- new neomoon-wisp--margin neomoon-wisp--wall-bounce))))

(defun neomoon-wisp--react-resize (w old new)
  "Hop wisp W once for the frame going from OLD to NEW (both (W . H))."
  (let* ((p (neomoon-wisp--retarget-from w))
         (dw (- (car new) (car old))) (dh (- (cdr new) (cdr old)))
         (air (min neomoon-wisp--air-max (* 0.15 (sqrt (+ (* dw dw) (* dh dh))))))
         (x (neomoon-wisp--wall-axis (float (car p)) (car old) (car new)))
         (y (neomoon-wisp--wall-axis (float (cdr p)) (cdr old) (cdr new)))
         (to (neomoon-wisp--clamp
              (cons (+ x (* air (- (random 2001) 1000) 0.001))
                    (+ y (* air (- (random 2001) 1000) 0.001))))))
    ;; only the fixer's hop (0) becomes the spring; flights and meanders keep their own motion
    (neomoon-wisp--because 'resize (format "window resized %dx%d to %dx%d" (car old) (cdr old) (car new) (cdr new))
      (neomoon-wisp--move w (cons (round (car to)) (round (cdr to)))
                          (and (memql (or (plist-get w :mv) 0) '(0 7)) 7)))))

(defun neomoon-wisp--resized ()
  "The resize burst is over: move the wisps."
  (let ((old neomoon-wisp--size-before) (new (neomoon-wisp--frame-size)))
    (setq neomoon-wisp--size-before nil)
    (when (and old (not (equal old new)))
      (dolist (w neomoon-wisp--wisps)
        (unless (or (plist-get w :fade)
                    (and neomoon-wisp--held (equal (plist-get w :id) neomoon-wisp--manager-id)))
          (neomoon-wisp--react-resize w old new))))))

(defun neomoon-wisp--size-changed (frame)
  "Note FRAME's size before a resize burst, and settle once it ends (debounced)."
  (when (and neomoon-wisps neomoon-wisp--wisps (eq frame neomoon-wisp--frame))
    (unless neomoon-wisp--size-before
      (setq neomoon-wisp--size-before neomoon-wisp--last-size))
    (neomoon-sched-cancel 'wisp-resize)
    (neomoon-sched-after-idle 0 #'neomoon-wisp--resized 'wisp-resize :wait 0.25 :always t))
  (when (eq frame neomoon-wisp--frame)
    (setq neomoon-wisp--last-size (neomoon-wisp--frame-size))))

;;; The mouse
;;
;; The mouse can grab the manager's wisp: a drag moves it, the release flings it with the pointer's
;; velocity, friction and the frame's edges stop it, and it stays where it stopped.

(defconst neomoon-wisp--margin 16.0 "Pixels the wisp keeps from the frame's edges.")
(defconst neomoon-wisp--hit 36.0 "Pixels from the wisp's drawn place within which a press grabs it.")
(defconst neomoon-wisp--catch 44.0 "Pixels from a wisp within which the pointer no longer pushes it.")
(defconst neomoon-wisp--friction 3.0 "Per second decay rate of a fling's speed.")
(defconst neomoon-wisp--fling-stop 20.0 "Pixels a second below which a fling ends.")
(defvar neomoon-wisp--held nil "Non-nil while the mouse holds the manager's wisp.")

(defun neomoon-wisp--clamp (pos)
  "POS (X . Y) kept inside the frame, with a margin."
  (pcase-let* ((`(,w . ,h) (neomoon-wisp--frame-size))
               (m neomoon-wisp--margin))
    (cons (max m (min (- w m) (float (car pos)))) (max m (min (- h m) (float (cdr pos)))))))

(defun neomoon-wisp--pointer ()
  "The mouse pointer (X . Y) in the wisps' frame, or nil when it is elsewhere."
  (pcase (mouse-pixel-position)
    (`(,f ,x . ,y) (and x y (eq f neomoon-wisp--frame) (cons x y)))))

;;; The pointer's push
;;
;; The shader cannot integrate, so a pointer that comes within `neomoon-wisp--react-radius' of a
;; wisp gets it a kicked hop (movement 7 with a start velocity, `hop_at'): from where the wisp is,
;; accelerating along a direction its mood picks, then settling on the closed-form spring.  Only
;; mouse movement drives it (`track-mouse'; no event, no work), at most every 0.1 s.

(defconst neomoon-wisp--react-radius 64.0 "Pixels from a wisp within which the pointer pushes it.")
(defconst neomoon-wisp--react-settle 2.5 "Seconds after a push before the wisp's own movement resumes.")
(defconst neomoon-wisp--react-cooldown 8.0 "Seconds before the same wisp can be pushed again.")
(defconst neomoon-wisp--react-moods
  '(("shy" . shy) ("sein" . curious) ("curious-reader" . curious) ("playful-loop" . playful)
    ("soot-jitter" . playful) ("sleepy" . calm))
  "A recipe's name -> the mood that shapes the pointer's push; others are neutral.")
(defvar neomoon-wisp--react-last 0.0 "`float-time' of the last pointer check.")
(defvar neomoon-wisp--react-prev nil "The last pointer sample (TIME X . Y), for its speed.")
(defconst neomoon-wisp--react-speed 450.0 "Pixels a second the pointer must move at to push a wisp.")

(defun neomoon-wisp--mood (w)
  "The mood of wisp W: from its last recipe, else `neutral'."
  (or (cdr (assoc (plist-get w :last-recipe) neomoon-wisp--react-moods)) 'neutral))

(defun neomoon-wisp--impulse-plan (mood pos ptr side)
  "The push of MOOD on a wisp at POS from a pointer at PTR (both (X . Y)).
SIDE is 1 or -1, which way a swerve turns.  Returns (TO CLASS V0): the place
the hop settles at, its kick class and start velocity (distances a second)."
  (let* ((dx (- (car pos) (car ptr))) (dy (- (cdr pos) (cdr ptr)))
         (len (max (sqrt (+ (* dx dx) (* dy dy))) 0.001))
         (ux (if (< len 0.01) 1.0 (/ dx len))) (uy (if (< len 0.01) 0.0 (/ dy len)))
         (swerve (lambda (a) (cons (- (* ux (cos a)) (* side uy (sin a)))
                                   (+ (* uy (cos a)) (* side ux (sin a))))))
         (spec (pcase mood
                 ('shy (list (cons ux uy) 120.0 600.0 0))
                 ('curious (list (cons (- ux) (- uy)) (min 70.0 (* 0.6 len)) 380.0 0))
                 ('playful (list (funcall swerve (/ float-pi 2)) 100.0 480.0 2))
                 ('calm (list (cons ux uy) 50.0 180.0 1))
                 (_ (list (funcall swerve (/ float-pi 3)) 70.0 300.0 0))))
         (dir (nth 0 spec)) (dist (nth 1 spec))
         (to (neomoon-wisp--clamp (cons (+ (car pos) (* dist (car dir))) (+ (cdr pos) (* dist (cdr dir))))))
         (real (sqrt (+ (expt (- (car to) (car pos)) 2) (expt (- (cdr to) (cdr pos)) 2)))))
    (list (cons (round (car to)) (round (cdr to))) (nth 3 spec) (/ (nth 2 spec) (max real 1.0)))))

(defun neomoon-wisp--push-away (w ptr now &optional speed)
  "Give wisp W the pointer PTR's impulse at NOW.
Only when the pointer is fast (SPEED over `neomoon-wisp--react-speed'; nil:
any); not while it is cooling down or still fading in."
  (let ((pos (neomoon-wisp--retarget-from w)))
    (when (and (not (plist-get w :fade)) (plist-get w :hop)
               (or (null speed) (> speed neomoon-wisp--react-speed))
               (> (neomoon-wisp--gap pos ptr) neomoon-wisp--catch)
               (> now (+ (or (plist-get w :kicked) -1e9) neomoon-wisp--react-cooldown))
               (or (not (plist-get w :born)) (> now (+ (plist-get w :born) 1.0)))
               (< (sqrt (+ (expt (- (car pos) (car ptr)) 2) (expt (- (cdr pos) (cdr ptr)) 2)))
                  neomoon-wisp--react-radius))
      (pcase-let ((`(,to ,class ,v0)
                   (neomoon-wisp--impulse-plan (neomoon-wisp--mood w) pos ptr (if (zerop (random 2)) 1 -1))))
        (plist-put w :kicked now)
        ;; remember the movement to resume (an earlier kick's, when still settling from one)
        (let ((mv (plist-get w :mv)))
          (plist-put w :kick-prev (if (and (eql mv 7) (plist-get w :kick) (plist-get w :kick-prev)) (plist-get w :kick-prev) mv)))
        (neomoon-wisp--because 'pointer (format "push away (%s mood)" (neomoon-wisp--mood w))
          (neomoon-wisp--move w to 7 (neomoon-wisp--kick-code class v0)))
        (let ((hop (plist-get w :hop)))
          (run-at-time neomoon-wisp--react-settle nil #'neomoon-wisp--resume w hop))))))

(defun neomoon-wisp--resume (w hop)
  "After a push of wisp W (its hop started at HOP) settles, resume its movement.
A wanderer, player or worker goes on from where it settled; a wisp moved
since, faded or ended is left alone."
  (let ((prev (plist-get w :kick-prev)))
    (when (and (memq w neomoon-wisp--wisps) (not (plist-get w :fade))
               (eql (plist-get w :hop) hop) (plist-get w :kick))
      (plist-put w :kick-prev nil)
      (when (memql prev '(1 2 3 4 5 6))
        (neomoon-wisp--because 'pointer "push settled, own movement resumes"
          (neomoon-wisp--move w (plist-get w :to) prev))))))

(defvar neomoon-wisp-pointer-hook nil
  "Run on mouse movement over the wisps' frame, at most every 0.1 s.
The argument is the pointer (X . Y), nil when it has left the frame.
Nothing runs while the mouse is still.")

(defun neomoon-wisp--pointer-speed (ptr)
  "Pixels a second PTR moved since the last sample, 0.0 when there is none."
  (let ((prev neomoon-wisp--react-prev) (now (float-time)))
    (setq neomoon-wisp--react-prev (and ptr (cons now ptr)))
    (if (and prev ptr (> (- now (car prev)) 0.0))
        (/ (neomoon-wisp--gap ptr (cdr prev)) (- now (car prev)))
      0.0)))

(defun neomoon-wisp--button-down-p ()
  "Non-nil while the event being handled is a mouse button held or dragged."
  (and (consp last-input-event)
       (seq-intersection '(down drag) (event-modifiers last-input-event))))

(defun neomoon-wisp--mouse-moved ()
  "On mouse movement over the wisps' frame, push the wisps it nears."
  (interactive)
  (let ((now (neomoon-wisp--now)))
    (when (and neomoon-wisp-pointer-reaction neomoon-wisps neomoon-neomacs-fx neomoon-wisp--wisps
               (not neomoon-wisp--held)
               (not (neomoon-wisp--button-down-p))
               (> (- (float-time) neomoon-wisp--react-last) 0.1))
      (setq neomoon-wisp--react-last (float-time))
      (let* ((ptr (neomoon-wisp--pointer)) (speed (neomoon-wisp--pointer-speed ptr)))
        (run-hook-with-args 'neomoon-wisp-pointer-hook ptr)
        (when ptr
          (dolist (w neomoon-wisp--wisps)
            (neomoon-wisp--push-away w ptr now speed)))))))

(defun neomoon-wisp--track ()
  "Have Emacs report mouse movement while the pointer reaction is on."
  (setq track-mouse (and neomoon-wisp-pointer-reaction t)))

(defun neomoon-wisp--place (w pos)
  "Put the manager's wisp W at POS (X . Y) at once, held or flung."
  (let ((pos (neomoon-wisp--clamp pos)))
    (plist-put w :pos pos)
    (plist-put w :to (cons (round (car pos)) (round (cdr pos))))
    (plist-put w :hop 0)
    (plist-put w :from nil)             ; the shader gets from = to, so Lisp must read it too
    (plist-put w :kick nil)             ; a held wisp carries no speed from an earlier fling
    (plist-put w :vperp nil)
    (plist-put w :resting nil)
    (neomoon-wisp--push w)))

(defun neomoon-wisp--fold (x lo hi)
  "X reflected back into LO..HI, as a ball bouncing between two walls."
  (let* ((span (- hi lo)) (y (mod (- x lo) (* 2 span))))
    (+ lo (if (> y span) (- (* 2 span) y) y))))

(defun neomoon-wisp--rest-point (pos vel)
  "Where a fling from POS (X . Y) at VEL (VX . VY) stops, bouncing off the edges.
Friction decays the speed exponentially, so the distance is closed form."
  (pcase-let* ((`(,fw . ,fh) (neomoon-wisp--frame-size))
               (m neomoon-wisp--margin)
               (sp (sqrt (+ (* (car vel) (car vel)) (* (cdr vel) (cdr vel)))))
               (d (/ (max 0.0 (- sp neomoon-wisp--fling-stop)) neomoon-wisp--friction)))
    (cons (neomoon-wisp--fold (+ (car pos) (* d (/ (car vel) sp))) m (- fw m))
          (neomoon-wisp--fold (+ (cdr pos) (* d (/ (cdr vel) sp))) m (- fh m)))))

(defun neomoon-wisp--release (w vel)
  "The pointer let go of W at VEL (VX . VY) pixels a second: fling or idle.
A fling is one hop on the shader's clock to where friction stops it, starting
at the release speed; no Lisp step advances it."
  (setq neomoon-wisp--held nil)
  (let ((pos (or (plist-get w :pos) (plist-get w :to))))
    (if (> (sqrt (+ (* (car vel) (car vel)) (* (cdr vel) (cdr vel)))) neomoon-wisp--fling-stop)
        (let ((to (neomoon-wisp--rest-point pos vel)))
          (neomoon-wisp--move w (cons (round (car to)) (round (cdr to))) 0 nil vel))
      (plist-put w :resting t)
      (plist-put w :pos nil)            ; drawn is the shader's path again, not the held point
      (plist-put w :hop (neomoon-wisp--now))
      (neomoon-wisp--push w))
    (plist-put w :seen (float-time))
    (neomoon-wisp--roam-start)))

(defun neomoon-wisp--velocity (samples)
  "Pointer velocity (VX . VY) from SAMPLES, newest first: (TIME X . Y).
Only the last 0.15 s count, so a pause before the release throws nothing."
  (let* ((new (car samples))
         (old (car (last (seq-take-while (lambda (s) (< (- (car new) (car s)) 0.15)) samples))))
         (dt (and new old (- (car new) (car old)))))
    (if (and dt (> dt 0.0))
        (cons (/ (- (cadr new) (cadr old)) dt) (/ (- (cddr new) (cddr old)) dt))
      '(0.0 . 0.0))))

(defun neomoon-wisp--drawn (w)
  "Where wisp W is drawn now (X . Y): its path on the shader's clock, else `:to'."
  (or (plist-get w :pos)
      (and (plist-get w :hop) (plist-get w :to) (neomoon-wisp--path-at w (neomoon-wisp--now)))
      (plist-get w :to)))

(defun neomoon-wisp--hits-p (w p)
  "Non-nil when the point P (X . Y) is on wisp W as drawn."
  (when-let* (((not (plist-get w :fade))) (at (neomoon-wisp--drawn w)))
    (< (neomoon-wisp--gap p at) neomoon-wisp--hit)))

(defun neomoon-wisp--over-p ()
  "Non-nil when the pointer is on the manager's wisp."
  (when-let* ((w (neomoon-wisp--find neomoon-wisp--manager-id))
              (p (neomoon-wisp--pointer)))
    (neomoon-wisp--hits-p w p)))

(defvar neomoon-wisp-talk-functions nil
  "Functions called with a wisp's id when it is right-clicked: talk to its agent.")

(defun neomoon-wisp--under-pointer ()
  "The id of the wisp under the pointer: the manager's first, else an agent's."
  (if (neomoon-wisp--over-p)
      neomoon-wisp--manager-id
    (when-let* ((p (neomoon-wisp--pointer))
                (w (seq-find (lambda (w)
                               (and (plist-get w :agent) (neomoon-wisp--hits-p w p)))
                             neomoon-wisp--wisps)))
      (plist-get w :id))))

(defvar neomoon-wisp-click-functions nil
  "Functions called with a wisp's id on a right-click, until one returns non-nil.
A non-nil value means the click was handled (the label showed); else talk opens.")

(defun neomoon-wisp-talk-at-pointer ()
  "Right-click the wisp under the pointer: its click hook, else talk.
The hook is `neomoon-wisp-click-functions', talk `neomoon-wisp-talk-functions'.
Return non-nil when there was a wisp."
  (when-let* ((id (neomoon-wisp--under-pointer)))
    (unless (run-hook-with-args-until-success 'neomoon-wisp-click-functions id)
      (run-hook-with-args 'neomoon-wisp-talk-functions id))
    t))

(defun neomoon-wisp-grab (_event)
  "Hold the wisp under the pointer with the mouse, fling it on release.
The left button only grabs, drags and flings; talking is the right button's."
  (interactive "e")
  (when-let* ((id (neomoon-wisp--under-pointer))
              (w (neomoon-wisp--find id))
              (p0 (neomoon-wisp--pointer)))
    (setq neomoon-wisp--held t)
    (let ((pos0 (or (plist-get w :pos) (plist-get w :to))) (samples nil))
      (unwind-protect
          (track-mouse
            (while (mouse-movement-p (read-event))
              (when-let* ((p (neomoon-wisp--pointer)))
                (neomoon-wisp--place w (cons (+ (car pos0) (- (car p) (car p0)))
                                             (+ (cdr pos0) (- (cdr p) (cdr p0)))))
                (push (cons (float-time) p) samples)
                (setq samples (seq-take samples 8)))))
        (neomoon-wisp--release w (neomoon-wisp--velocity samples))))))

(defun neomoon-wisp--grab-filter (_cmd)
  "The grab command on a press on a wisp, else nil (falls through)."
  (and (neomoon-wisp--under-pointer) #'neomoon-wisp-grab))

(defun neomoon-wisp--grab-first (drag event &rest args)
  "Around advice: grab a wisp under the pointer, else call DRAG with EVENT, ARGS.
Evil's maps outrank the minor mode's, so its drag would win without this."
  (if (neomoon-wisp--under-pointer)
      (neomoon-wisp-grab event)
    (apply drag event args)))

(dolist (fn '(mouse-drag-region evil-mouse-drag-region))
  (advice-add fn :around #'neomoon-wisp--grab-first))

(define-minor-mode neomoon-wisp-grab-mode
  "Let the mouse (mouse-1) grab and fling the manager's wisp."
  :global t :keymap (let ((m (make-sparse-keymap)))
                      (define-key m [down-mouse-1] '(menu-item "" ignore :filter neomoon-wisp--grab-filter))
                      (define-key m [mouse-movement] #'neomoon-wisp--mouse-moved)
                      m))

(defun neomoon-wisp--sweep ()
  "Free faded slots, fade idle wisps, let a waiting repair in.
With no wisp left, remove the shader."
  (let ((now (neomoon-wisp--now)))
    (dolist (w neomoon-wisp--wisps)
      (cond ((and (plist-get w :fade) (> now (+ (plist-get w :fade) neomoon-wisp--fade)))
             (setq neomoon-wisp--wisps (delq w neomoon-wisp--wisps))
             (plist-put w :mode 0)
             (neomoon-wisp--push w))
            ((and (not (plist-get w :fade)) (plist-get w :agent)
                  (plist-get (cdr (assoc (plist-get w :id) neomoon-wisp--agents)) :role)
                  (> (- (float-time) (plist-get w :seen)) neomoon-wisp--role-idle))
             ;; a role session that went quiet dives back
             (setq neomoon-wisp--agents (assoc-delete-all (plist-get w :id) neomoon-wisp--agents))
             (neomoon-wisp--end w 'quiet))
            ((and (not (plist-get w :fade))
                  (not (equal (plist-get w :id) neomoon-wisp--manager-id))
                  (>(- (float-time) (plist-get w :seen)) neomoon-wisp--idle))
             (neomoon-wisp--end w (if (plist-get w :agent) 'quiet t))))))
  (setq neomoon-wisp--agents
        (seq-remove (lambda (e) (and (not (neomoon-wisp--find (car e)))
                                     (> (- (float-time) (plist-get (cdr e) :seen)) neomoon-wisp--agent-memory)))
                    neomoon-wisp--agents))
  (while (and neomoon-wisp--waiting (neomoon-wisp--repair-slot-free-p))
    (neomoon-wisp-event (pop neomoon-wisp--waiting)))
  (neomoon-wisp--agent-admit)
  (unless (or neomoon-wisp--wisps neomoon-wisp--waiting)
    (neomoon-wisp--uninstall)))

;;; The phases

(defun neomoon-wisp--find (id)
  (seq-find (lambda (w) (equal (plist-get w :id) id)) neomoon-wisp--wisps))

;; The hop's response, as in the shader's `hop_at' (the slot is its seed).
(defun neomoon-wisp--hop-spring (slot niri kick)
  "The spring of SLOT's hop as (ALPHA WD V0), as `hop_at' picks it.
NIRI: the resize hop (movement 7).  KICK, a `neomoon-wisp--kick-code', gives
the pointer's class spring (0 to 2) or, carried (3 slot's, 4 the compositor's),
that spring, with the start velocity V0 in distances a second."
  (let* ((k (and kick (neomoon-wisp--kick-decode kick)))
         (c (and k (car k)))
         (own (if k (> c 3.5) niri))
         (pk (and k (< c 2.5)))
         (zeta (cond (pk (nth 2 k)) (own (cdr (neomoon-wisp--resize-spring))) (t (+ 0.45 (* 0.05 slot)))))
         (w (cond (pk (* 2 float-pi (nth 1 k))) (own (car (neomoon-wisp--resize-spring)))
                  (t (* 2 float-pi (+ 1.5 (* 0.25 slot))))))
         (v0 (cond (k (nth 3 k)) (niri 0.0) (t -3.0))))
    (list (* zeta w) (* w (sqrt (- 1 (* zeta zeta)))) v0)))

(defun neomoon-wisp--hop-fraction (slot s &optional niri kick)
  "Progress (about 0 to 1.2) of SLOT's hop S seconds after it began.
With NIRI, the resize hop (movement 7): the compositor's spring, from rest.
With KICK (a `neomoon-wisp--kick-code'), a start velocity and its spring."
  (pcase-let ((`(,al ,wd ,v0) (neomoon-wisp--hop-spring slot niri kick))
              (s (max s 0.0)))
    (+ 1.0 (* (exp (- (* al s)))
              (+ (- (cos (* wd s))) (* (/ (- v0 al) wd) (sin (* wd s))))))))

(defun neomoon-wisp--hop-slide (slot s &optional niri kick)
  "The decaying factor of a carried sideways speed, S seconds into SLOT's hop."
  (pcase-let ((`(,al ,wd ,_) (neomoon-wisp--hop-spring slot niri kick))
              (s (max s 0.0)))
    (/ (* (exp (- (* al s))) (sin (* wd s))) wd)))

;; The pointer's impulse or a carried speed is one float in the slot's fade field (b.z, which is
;; otherwise -1, 0 or more, or -2 or less): (class + f) / 5 - 1, v0 = (f - 0.5) * 256 distances a
;; second.  Class 0 is a normal spring, 1 a heavy drag, 2 a springy one (`hop_at' in the shader has
;; the same table); 3 and 4 carry a retarget's speed on the slot's and the compositor's spring.
(defconst neomoon-wisp--kick-classes '((0 2.0 0.55) (1 1.0 0.9) (2 2.5 0.35) (3 0.0 0.0) (4 0.0 0.0))
  "Kick classes: (CLASS HZ ZETA).")

(defconst neomoon-wisp--v-max 120.0 "Largest speed a retarget carries, in distances a second.")

(defun neomoon-wisp--kick-code (class v0)
  "The fade-field value for kick CLASS (0-4) and start velocity V0.
V0 is in distances a second."
  (- (/ (+ class (max 0.001 (min 0.999 (+ 0.5 (/ v0 256.0))))) 5.0) 1.0))

(defun neomoon-wisp--kick-decode (code)
  "CODE as (CLASS HZ ZETA V0)."
  (let* ((kk (* (+ code 1.0) 5.0)) (c (floor kk)))
    (append (assq c neomoon-wisp--kick-classes) (list (* 256.0 (- kk c 0.5))))))

;; Elisp twin of the shader's `path_at' (and the `drift' and `orbit' added in `wisp'), so a new
;; flight starts exactly where the shader has the wisp, whatever it was doing.  Separation from
;; other wisps and the pointer lean are not included (they are small and depend on others).

(defun neomoon-wisp--hash1 (x)
  "The shader's `hash1' of X."
  (let* ((y (* 1024.0 (- (/ x 1024.0) (ffloor (/ x 1024.0)))))
         (v (+ (* y 0.7548776662) (* y y 0.0137))))
    (- v (ffloor v))))

(defun neomoon-wisp--vnoise (x)
  "The shader's `vnoise' of X."
  (let* ((i (ffloor x)) (f (- x i)))
    (+ (neomoon-wisp--hash1 i)
       (* (- (neomoon-wisp--hash1 (1+ i)) (neomoon-wisp--hash1 i)) (neomoon-wisp--smooth 0.0 1.0 f)))))

(defun neomoon-wisp--smooth (e0 e1 x)
  "GLSL smoothstep."
  (let ((k (max 0.0 (min 1.0 (/ (- x e0) (- e1 e0))))))
    (* k k (- 3.0 (* 2.0 k)))))

(defun neomoon-wisp--meander (tm ph calm)
  "The idle wander's offset (X . Y) at TM, phase PH, scaled by CALM."
  (cons (* calm (+ (* (sin (+ (* tm 0.37) ph)) 30.0) (* (sin (+ (* tm 0.37 1.41421) (* ph 1.7))) 16.0)
                   (* (- (neomoon-wisp--vnoise (+ (* tm 0.23) ph)) 0.5) 24.0)))
        (* calm (+ (* (cos (+ (* tm 0.29) (* ph 2.3))) 20.0) (* (sin (+ (* tm 0.29 1.61803) ph)) 10.0)
                   (* (- (neomoon-wisp--vnoise (+ (* tm 0.21) (* ph 3.0))) 0.5) 18.0)))))

(defun neomoon-wisp--drift (w tm)
  "The idle drift of wisp W at TM (X . Y), which a hop's path adds to its line."
  (let ((seed (float (plist-get w :slot))))
    (if (and (> seed 2.5) (eq neomoon-wisp-manager-shape 'bead))
        '(0.0 . 0.0)
      (cons (+ (* (sin (+ (* tm 1.3) (* seed 2.1))) 3.0) (* (sin (+ (* tm 0.7) seed)) 2.0))
            (* (cos (+ (* tm 1.1) (* seed 1.7))) 2.5)))))

(defun neomoon-wisp--path-at (w tm)
  "Where the shader's path puts wisp W at time TM (shader seconds), as (X . Y)."
  (let* ((slot (plist-get w :slot)) (seed (float slot))
         (to (plist-get w :to)) (a (or (plist-get w :from) to)) (mv (or (plist-get w :mv) 0))
         (t0 (float (or (plist-get w :hop) 0)))
         (since (- tm t0))
         (ax (float (car a))) (ay (float (cdr a))) (zx (float (car to))) (zy (float (cdr to)))
         (dist (sqrt (+ (expt (- ax zx) 2) (expt (- ay zy) 2))))
         (ph (+ (* seed 3.7) (* 20.0 (let ((v (* t0 0.137))) (- v (ffloor v))))))
         (k (max 0.0 (min 1.0 (/ since (+ 0.4 (/ dist 1400.0))))))
         (c (- k 1.0))
         (e (+ 1.0 (* 2.0 c c c) (* c c)))
         (fx (+ ax (* e (- zx ax)))) (fy (+ ay (* e (- zy ay)))))
    (pcase mv
      ((or 0 7) (let* ((s (max since 0.0))
                (kick (plist-get w :kick))
                (y (neomoon-wisp--hop-fraction slot s (eql mv 7) kick))
                (vp (or (and kick (plist-get w :vperp)) 0.0))
                (slide (* vp dist (neomoon-wisp--hop-slide slot s (eql mv 7) kick)))
                (u (max 0.0 (min 1.0 (/ s 0.9))))
                (dx (- zx ax)) (dy (- zy ay))
                (side (if (> (neomoon-wisp--hash1 (+ (* t0 7.31) seed)) 0.5) 1.0 -1.0))
                (bow (if kick 0.0 (* (sin (* float-pi u)) (min 40.0 (* 0.18 dist)) side)))
                (pl (max dist 1.0))
                (bead (and (> seed 2.5) (eq neomoon-wisp-manager-shape 'bead)))
                (working (if (eql (plist-get w :mode) 3) (neomoon-wisp--smooth 0.6 1.0 u) 0.0))
                (drift (neomoon-wisp--drift w tm))
                (orbit (if bead (cons (* (sin (* tm 1.7)) 6.0) 0.0)
                         (cons (* (cos (+ (* tm 1.05) (* seed 3.0))) 9.0)
                               (* (sin (+ (* tm 1.05) (* seed 3.0))) 0.6 9.0)))))
           (cons (+ ax (* dx y) (* (/ (- dy) pl) (+ bow slide)) (* (car drift) (- 1 working)) (* (car orbit) working))
                 (+ ay (* dy y) (* (/ dx pl) (+ bow slide)) (* (cdr drift) (- 1 working)) (* (cdr orbit) working)))))
      (1 (let* ((calm (+ 0.4 (* 0.6 (neomoon-wisp--smooth 1.0 5.0 since))))
                (o (neomoon-wisp--meander tm ph calm))
                (cyc (+ 9.0 seed))
                (n (ffloor (/ (+ tm (* ph 3.0)) cyc)))
                (f (- (/ (+ tm (* ph 3.0)) cyc) n))
                (bump (if (> (neomoon-wisp--hash1 (+ n (* seed 7.0))) 0.5)
                          (sin (* float-pi (max 0.0 (min 1.0 (/ (- f 0.25) 0.35))))) 0.0))
                (m (neomoon-wisp--smooth 0.0 2.0 since))
                (wx (+ (* (- 1 (* bump 0.9)) (+ zx (car o))) (* bump 0.9 ax)))
                (wy (+ (* (- 1 (* bump 0.9)) (+ zy (cdr o))) (* bump 0.9 ay))))
           (cons (+ zx (* m (- wx zx))) (+ zy (* m (- wy zy))))))
      (6 (let* ((calm (+ 0.4 (* 0.6 (neomoon-wisp--smooth 1.0 5.0 since))))
                (o (neomoon-wisp--meander tm ph calm))
                (cyc (+ 9.0 seed))
                (n (ffloor (/ (+ tm (* ph 3.0)) cyc)))
                (f (- (/ (+ tm (* ph 3.0)) cyc) n))
                (bump (if (> (neomoon-wisp--hash1 (+ n (* seed 7.0))) 0.5)
                          (sin (* float-pi (max 0.0 (min 1.0 (/ (- f 0.25) 0.35))))) 0.0))
                (dvx (* (- (neomoon-wisp--hash1 (+ n (* seed 3.1))) 0.5) 120.0))
                (dvy (* (- (neomoon-wisp--hash1 (+ (* n 1.7) (* seed 5.3))) 0.5) 120.0))
                (m (neomoon-wisp--smooth 0.7 1.0 k)))
           (cons (+ fx (* m (+ (car o) (* dvx bump)))) (+ fy (* m (+ (cdr o) (* dvy bump)))))))
      (5 (let* ((k2 (max 0.0 (min 1.0 (/ since (+ 3.0 (/ dist 150.0))))))
                (c2 (- k2 1.0)) (e2 (+ 1.0 (* 2.0 c2 c2 c2) (* c2 c2)))
                (calm (+ 0.4 (* 0.6 (neomoon-wisp--smooth 3.0 9.0 since))))
                (ox (* calm (+ (* (sin (+ (* tm 0.19) ph)) 50.0) (* (sin (+ (* tm 0.19 1.41421) (* ph 1.7))) 26.0)
                               (* (- (neomoon-wisp--vnoise (+ (* tm 0.13) ph)) 0.5) 40.0))))
                (oy (* calm (+ (* (cos (+ (* tm 0.15) (* ph 2.3))) 34.0) (* (sin (+ (* tm 0.15 1.61803) ph)) 16.0)
                               (* (- (neomoon-wisp--vnoise (+ (* tm 0.11) (* ph 3.0))) 0.5) 28.0))))
                (cyc (+ 16.0 seed))
                (n (ffloor (/ (+ tm (* ph 3.0)) cyc)))
                (f (- (/ (+ tm (* ph 3.0)) cyc) n))
                (bump (if (> (neomoon-wisp--hash1 (+ n (* seed 7.0))) 0.35)
                          (sin (* float-pi (max 0.0 (min 1.0 (/ (- f 0.2) 0.5))))) 0.0))
                (dvx (* (- (neomoon-wisp--hash1 (+ n (* seed 3.1))) 0.5) 240.0))
                (dvy (* (- (neomoon-wisp--hash1 (+ (* n 1.7) (* seed 5.3))) 0.5) 240.0))
                (m (neomoon-wisp--smooth 0.6 1.0 k2)))
           (cons (+ ax (* e2 (- zx ax)) (* m (+ ox (* dvx bump))))
                 (+ ay (* e2 (- zy ay)) (* m (+ oy (* dvy bump)))))))
      (_ (let* ((m (neomoon-wisp--smooth 0.7 1.0 k))
                (off (pcase mv
                       (4 (cons (* (cos (+ (* tm 1.6) ph)) 22.0) (* (sin (+ (* tm 1.6) ph)) 0.7 22.0)))
                       (3 (let ((row (- (ffloor (* (let ((v (+ (* tm 0.35) ph))) (- v (ffloor v))) 3.0)) 1.0)))
                            (cons (+ (* (sin (+ (* tm 2.0) ph)) 16.0) (* (sin (+ (* tm 7.0) ph)) 3.0)) (* row 6.0))))
                       (_ (cons (* (sin (+ (* tm 3.0) ph)) 1.5 (- 1 k)) (* (cos (+ (* tm 2.3) ph)) 1.5 (- 1 k)))))))
           (cons (+ fx (* m (car off))) (+ fy (* m (cdr off)))))))))

(defun neomoon-wisp--retarget-from (w)
  "Where a new flight of wisp W starts: where the shader has it now."
  (if (plist-get w :hop)
      (let ((p (neomoon-wisp--path-at w (neomoon-wisp--now))))
        (cons (car p) (cdr p)))
    (plist-get w :to)))

(defun neomoon-wisp--hop-velocity (w now)
  "The speed (VX . VY), px a second, of wisp W's hop line at NOW.
The drawn point's speed from `neomoon-wisp--path-at', less the idle drift's."
  (let* ((h 0.0002)
         (p1 (neomoon-wisp--path-at w (+ now h))) (p0 (neomoon-wisp--path-at w (- now h)))
         (d1 (neomoon-wisp--drift w (+ now h))) (d0 (neomoon-wisp--drift w (- now h))))
    (cons (/ (- (car p1) (car p0) (- (car d1) (car d0))) (* 2 h))
          (/ (- (cdr p1) (cdr p0) (- (cdr d1) (cdr d0))) (* 2 h)))))

(defun neomoon-wisp--carry (v from to mv)
  "The kick for a hop FROM to TO in movement MV that keeps the speed V (VX . VY).
Returns (CODE . VPERP), or nil when the hop is too short to carry it."
  (let* ((dx (- (car to) (car from))) (dy (- (cdr to) (cdr from)))
         (dist (sqrt (+ (* dx dx) (* dy dy)))))
    (when (>= dist 1.0)
      (let* ((cap neomoon-wisp--v-max)
             (par (/ (+ (* (car v) dx) (* (cdr v) dy)) (* dist dist)))
             (perp (/ (- (* (cdr v) dx) (* (car v) dy)) (* dist dist))))
        ;; the sideways axis of `hop_at' is (-dy, dx) / dist: its speed is (-vx dy + vy dx) / dist
        (cons (neomoon-wisp--kick-code (if (eql mv 7) 4 3) (max (- cap) (min cap par)))
              (max (- cap) (min cap perp)))))))

(defun neomoon-wisp--move (w to &optional mv kick fling)
  "Hop wisp W to TO; with MV, fly there in that movement (shader `path_at').
KICK (a `neomoon-wisp--kick-code') makes it the pointer's impulse (MV 7).
FLING (VX . VY) starts it at that speed, as a carried one does.
A hop out of one in flight carries its speed (`neomoon-wisp--carry')."
  (let* ((now (neomoon-wisp--now))
         (from (neomoon-wisp--retarget-from w))
         (hopped (and (plist-get w :hop) (not (eql (plist-get w :hop) 0))))
         (vel (or fling (and hopped (not kick) (neomoon-wisp--hop-velocity w now)))))
    (plist-put w :kick kick)
    (plist-put w :vperp nil)
    ;; movement 1 starts at its anchor, not at FROM: a move never uses it, 6 flies from FROM
    ;; the resize hop (7) is for one move: a later plain move is the fixer's hop again
    (let ((mv (or mv (if (eql (plist-get w :mv) 7) 0 (plist-get w :mv)))))
      (when mv (plist-put w :mv (if (eql mv 1) 6 mv))))
    ;; a hop's line adds the idle drift again: start it that much back, so the drawn point stays put
    (when (and hopped (memq (or (plist-get w :mv) 0) '(0 7)))
      (let ((dr (neomoon-wisp--drift w now)))
        (setq from (cons (- (car from) (car dr)) (- (cdr from) (cdr dr))))))
    (when (and vel (memq (or (plist-get w :mv) 0) '(0 7)))
      (when-let* ((c (neomoon-wisp--carry vel from to (or (plist-get w :mv) 0))))
        (plist-put w :kick (car c))
        (plist-put w :vperp (cdr c))))
    (plist-put w :from from)
    (plist-put w :resting nil)
    (plist-put w :pos nil)
    (plist-put w :to to)
    (plist-put w :hop now)
    (neomoon-wisp-cause w (or (car neomoon-wisp--why) 'move)
                        (or (cdr neomoon-wisp--why) (format "moved (movement %s)" (plist-get w :mv))))
    (neomoon-wisp--push w from)))

(defun neomoon-wisp--end (w fizzle)
  "Fade wisp W: with a pulse, as a dim fizzle when FIZZLE.
When FIZZLE is `quiet', just fade.  A session's exits
\(`neomoon-wisp--exit-kind'): `error' fizzles red-orange, `snuff' goes
out grey and quick."
  (unless (plist-get w :fade)
    ;; a kick lives in the fade field: stop where it is first, so the fade does not jump the path
    (when (plist-get w :kick)
      (let ((p (neomoon-wisp--retarget-from w)))
        (neomoon-wisp--move w (cons (round (car p)) (round (cdr p))) 7)
        ;; at rest there: no carried speed (the move would have kept it)
        (plist-put w :kick nil)
        (plist-put w :vperp nil)))
    (neomoon-wisp-cause w (or (car neomoon-wisp--why) 'exit)
                        (or (cdr neomoon-wisp--why) (format "fades (%s)" (or fizzle "done"))))
    (let ((now (neomoon-wisp--now)))
      (pcase fizzle
        ('quiet (plist-put w :mode 1))
        ('nil (plist-put w :mode 1)
              (plist-put w :rgb (neomoon-wisp--colour 'neomoon-wisp-done))
              (plist-put w :pulse now))
        ('error (plist-put w :mode 2) (plist-put w :rgb (neomoon-wisp--colour 'neomoon-wisp-exit-error)))
        ('snuff (plist-put w :mode 1) (plist-put w :rgb (neomoon-wisp--colour 'shadow)))
        (_ (plist-put w :mode 2) (plist-put w :rgb (neomoon-wisp--colour 'shadow))))
      ;; after the pulse or fizzle it fades where it is; a snuff has already burnt down
      (plist-put w :fade (+ now (cond ((eq fizzle 'snuff) -0.7) (fizzle 0.3) (t 0.9))))
      (neomoon-wisp--push-b w))))

(defun neomoon-wisp--new (id spot &optional mv)
  "A new wisp for repair ID at SPOT, or nil when no slot is free.
With MV (a movement of the shader's `path_at') it is an agent's, which may
take any slot but the manager's."
  (let ((slot (seq-find (lambda (i) (not (neomoon-wisp--slot-busy-p i)))
                        (cond ((equal id neomoon-wisp--patrol-id) (list neomoon-wisp--patrol-slot))
                              ((equal id neomoon-wisp--manager-id) (list neomoon-wisp--manager-slot))
                              (mv neomoon-wisp--agent-slots)
                              (t (number-sequence 0 (1- neomoon-wisp--repairs)))))))
    (when slot
      (let ((w (list :id id :slot slot :to spot :rgb (neomoon-wisp--colour 'neomoon-wisp-fast)
                     :mode 1 :hop 0 :pulse nil :fade nil :seen (float-time) :mv mv)))
        (push w neomoon-wisp--wisps)
        (neomoon-wisp--push w)
        w))))

(defun neomoon-wisp--slot-busy-p (i)
  "Non-nil when a wisp is out in slot I."
  (seq-find (lambda (w) (eql (plist-get w :slot) i)) neomoon-wisp--wisps))

(defun neomoon-wisp--repairs-out ()
  "How many repair wisps are out."
  (seq-count (lambda (w) (not (or (plist-get w :agent)
                                  (member (plist-get w :id)
                                          (list neomoon-wisp--patrol-id neomoon-wisp--manager-id)))))
             neomoon-wisp--wisps))

(defun neomoon-wisp--repair-slot-free-p ()
  "Non-nil when a repair's slot is free."
  (seq-some (lambda (i) (not (neomoon-wisp--slot-busy-p i)))
            (number-sequence 0 (1- neomoon-wisp--repairs))))

(defun neomoon-wisp--key (event)
  "The key later events of EVENT's repair share.
Its :key, else source and error id, else source, file and function; nil
when it has none (such an event is ignored)."
  (let ((data (plist-get event :data)))
    (cond ((plist-get event :key))
          ((plist-get data :id) (format "%s:%s" (plist-get event :src) (plist-get data :id)))
          ((and (plist-get data :file) (plist-get data :function))
           (format "%s:%s:%s" (plist-get event :src) (plist-get data :file) (plist-get data :function))))))

;;; The manager's wisp

(defconst neomoon-wisp--manager-linger 2.6 "Seconds the manager's wisp stays at a file after its call.")
(defconst neomoon-wisp--roam-every 4.5 "Seconds between two waypoints of the manager's wisp.")
(defconst neomoon-wisp--roam-idle 90 "Seconds without a call after which the manager's wisp stops roaming and rests.")
(defconst neomoon-wisp--roam-min 50 "Pixels a waypoint is at least from the wisp.")
(defconst neomoon-wisp--roam-radius 130 "Pixels around its spot the manager's wisp roams.")

(defun neomoon-wisp--manager-cancel ()
  "Cancel the manager wisp's pending hops."
  (neomoon-sched-cancel 'wisp-manager-home)
  (neomoon-sched-cancel 'wisp-manager-spark))

(defun neomoon-wisp--file-spot (file line)
  "Where FILE is in a window showing it: LINE if in view, else the corner.
Nil when no window shows it.  Reads the buffer without moving point."
  (when (and (stringp file) (not (string-empty-p file)))
    (seq-some
     (lambda (w)
       (when (equal (buffer-file-name (window-buffer w)) file)
         (or (and (natnump line) (> line 0)
                  (with-current-buffer (window-buffer w)
                    (save-excursion
                      (save-restriction
                        (widen)
                        (goto-char (point-min))
                        (forward-line (1- line))
                        (neomoon-wisp--at w (point))))))
             (neomoon-wisp--corner w))))
     (neomoon-wisp--windows))))

(defun neomoon-wisp--manager ()
  "The manager's wisp, made in the middle of the frame when it is not out.
Nil when wisps are off."
  (or (neomoon-wisp--find neomoon-wisp--manager-id)
      (when (and neomoon-wisp-manager (neomoon-wisp--gpu-p))
        (unless neomoon-wisp--wisps (setq neomoon-wisp--frame (neomoon-wisp--graphic-frame)))
        (when (and (frame-live-p neomoon-wisp--frame) (neomoon-wisp--install))
          (when-let* ((w (neomoon-wisp--new
                          neomoon-wisp--manager-id
                          (pcase-let ((`(,fw . ,fh) (neomoon-wisp--frame-size)))
                            (cons (round (/ fw 2.0)) (round (/ fh 2.0)))))))
            (plist-put w :rgb (neomoon-wisp--colour 'neomoon-wisp-manager))
            (plist-put w :hop 0)
            (plist-put w :resting t)
            (neomoon-wisp--push w)
            w)))))

(defun neomoon-wisp--roam-start ()
  "Start the manager's roaming; it stops itself once the wisp is idle and back."
  (unless (neomoon-sched-next-time 'wisp-manager-roam)
    (neomoon-sched-every neomoon-wisp--roam-every #'neomoon-wisp--manager-roam 'wisp-manager-roam)))

(defun neomoon-wisp--manager-sync ()
  "Make the manager's wisp when wisps can be drawn; else clear all."
  (if (and neomoon-wisp-manager (neomoon-wisp--gpu-p))
      (neomoon-wisp--manager)
    (when (neomoon-wisp--find neomoon-wisp--manager-id) (neomoon-wisp-clear))))

(defun neomoon-wisp--manager-watch (&rest _)
  "After a switch changed, sync the manager's wisp."
  (run-at-time 0 nil #'neomoon-wisp--manager-sync))

(defun neomoon-wisp--waypoint (from)
  "A random point near FROM, at least `neomoon-wisp--roam-min' from it."
  (let* ((c from) (r neomoon-wisp--roam-radius) (p nil) (tries 0))
    (while (and (< tries 8)
                (or (null p)
                    (< (sqrt (+ (expt (float (- (car from) (car p))) 2)
                                (expt (float (- (cdr from) (cdr p))) 2)))
                       neomoon-wisp--roam-min)))
      (setq p (cons (neomoon-wisp--random-in (round (- (car c) r)) (round (+ (car c) r)))
                    (neomoon-wisp--random-in (round (- (cdr c) (* 0.6 r))) (round (+ (cdr c) (* 0.6 r)))))
            tries (1+ tries)))
    (let ((q (neomoon-wisp--clamp p)))
      (cons (round (car q)) (round (cdr q))))))

(defun neomoon-wisp--manager-roam ()
  "Hop the manager's wisp to a waypoint near where it is, until it is idle long.
The timer stops itself when the wisp is gone or idle: it then rests where it is."
  (let* ((w (neomoon-wisp--find neomoon-wisp--manager-id))
         (idle (and w (- (float-time) (plist-get w :seen)))))
    (cond ((null w) (neomoon-sched-cancel 'wisp-manager-roam))
          (neomoon-wisp--held)
          (neomoon-wisp--play)          ; at play it goes where the play sends it
          ((plist-get w :persona))      ; a mood (neomoon-wisp-persona.el) steers it
          ((plist-get w :ask))          ; it waits at the cursor for an answer
          ((> idle neomoon-wisp--roam-idle)
           (plist-put w :resting t)
           (neomoon-sched-cancel 'wisp-manager-roam))
          ((< idle 2.0))                ; a call is just in
          (t (neomoon-wisp--because 'roam "idle, drifting to a waypoint"
               (neomoon-wisp--move w (neomoon-wisp--waypoint (plist-get w :to))))))))

(defcustom neomoon-wisp-handoff-sparks t
  "Whether a spawn sends a spark from the manager's wisp to the new one.
Off, or without a wisp for the newcomer, the spark goes toward the board."
  :type 'boolean :group 'neomoon-wisp)

(defun neomoon-wisp--spark-target (id)
  "Where the spark for new agent ID flies: its wisp's place, else the board."
  (or (and neomoon-wisp-handoff-sparks
           (when-let* ((a (neomoon-wisp--find id))
                       ((not (plist-get a :fade))))
             (plist-get a :to)))
      (when-let* ((board (get-buffer-window "*claude-board*" neomoon-wisp--frame)))
        (neomoon-wisp--corner board))))

(defun neomoon-wisp--manager-spark (w &optional id)
  "Send a spark of W to agent ID's new wisp, else toward the board, then back.
It is the shader's hop (an arc with its ghost trail), written once."
  (when-let* (((not neomoon-wisp--play))
              (target (neomoon-wisp--spark-target id))
              (back (plist-get w :to)))
    (plist-put w :pulse (neomoon-wisp--now))
    (neomoon-wisp--because 'spark "hand-off spark to the new agent's wisp"
      (neomoon-wisp--move w target 0))
    (neomoon-sched-cancel 'wisp-manager-spark)
    (neomoon-sched-after-idle
     0 (lambda ()
         (when (and (memq w neomoon-wisp--wisps) (not (plist-get w :fade)))
           (neomoon-wisp--because 'spark "spark returns home"
             (neomoon-wisp--move w back))))
     'wisp-manager-spark :wait 1.4)))

(defun neomoon-wisp--manager-event (event)
  "Move the manager's wisp for EVENT: a tool call, a spawn or a turn's end."
  (let ((kind (plist-get event :kind))
        (data (plist-get event :data)))
    (when (and neomoon-wisp-manager (neomoon-wisp--gpu-p)
               (or (member kind '("agent.start" "turn.stop")) (plist-get data :main)))
      (pcase kind
        ("tool.start"
         (neomoon-wisp--manager-cancel)
         (when-let* ((w (neomoon-wisp--manager)))
           (plist-put w :seen (float-time))
           (plist-put w :mode 3)
           (neomoon-wisp--roam-start)
           ;; a call with no file in view leaves the wisp where it roams: no hop home and back
           (when-let* ((spot (neomoon-wisp--file-spot (plist-get data :file) (plist-get data :line))))
             (neomoon-wisp--because 'work (format "tool call at %s" (neomoon-wisp--where (plist-get data :file) (plist-get data :line)))
               (neomoon-wisp--move w spot)))))
        ("tool.end"
         (when-let* ((w (neomoon-wisp--find neomoon-wisp--manager-id)))
           (plist-put w :seen (float-time))
           (neomoon-sched-after-idle 0 #'neomoon-wisp--manager-roam
                                     'wisp-manager-home :wait neomoon-wisp--manager-linger)))
        ("agent.start"
         (when-let* ((w (neomoon-wisp--find neomoon-wisp--manager-id)))
           (plist-put w :seen (float-time))
           (neomoon-wisp--manager-spark
            w (format "%s" (or (plist-get data :agent) (plist-get event :key))))))
        ("turn.stop"
         (neomoon-wisp--manager-cancel)
         (when-let* ((w (neomoon-wisp--find neomoon-wisp--manager-id)))
           (plist-put w :mode 1)
           (plist-put w :resting t)
           (neomoon-wisp--push-b w)))))))

;;; Every agent is a wisp
;;
;; A subagent appears at its board row on agent.start, tinted as `neomoon-wisp-agent', wanders near
;; it, works over the file its tool call touches (when a window shows it; else it circles its
;; board row), pulses once per call, and on agent.end fades where it is with a green flash (a grey
;; fizzle on failure).  A role session other than the manager (Bolt and the rest) is the same,
;; from its tool calls, and fades after `neomoon-wisp--role-idle' quiet seconds.  Only three
;; slots serve them (the fourth is the manager's): the most recently active win.  The paths are the shader's (`path_at'): Elisp writes the
;; movement and its anchor once per change, and one timer per agent that rests.

(defface neomoon-wisp-agent '((t :inherit neomoon-wisp-fast))
  "Colour of an agent's wisp.")

(defun neomoon-wisp--manager-turn-p (event)
  "Non-nil when tool or turn EVENT is the manager's, not another role session's."
  (let* ((data (plist-get event :data))
         (main (and (fboundp 'claude-main-session-id) (claude-main-session-id)))
         (who (or (plist-get data :agent) (plist-get event :key))))
    (and (or (equal (plist-get event :kind) "turn.stop") (plist-get data :main))
         (or (not main) (equal who main)))))

(defun neomoon-wisp--board-spot (id)
  "Where agent ID's row is on a board in view, else nil."
  (when-let* ((win (and (frame-live-p neomoon-wisp--frame)
                        (get-buffer-window "*claude-board*" neomoon-wisp--frame))))
    (with-current-buffer (window-buffer win)
      (let ((at (window-start win)) (end (window-end win t)) spot)
        (while (and at (< at end) (not spot))
          (when-let* ((task (get-text-property at 'claude-board-task))
                      ((string-suffix-p id (format "%s" (plist-get task :id)))))
            (setq spot (neomoon-wisp--at win (save-excursion (goto-char at) (line-end-position)))))
          (setq at (next-single-property-change at 'claude-board-task nil end)))
        spot))))

(defun neomoon-wisp--anchor (id)
  "Where agent ID's wisp lingers: its board row, or a corner."
  (or (neomoon-wisp--board-spot id)
      (neomoon-wisp--fallback)))

(defun neomoon-wisp--eye-spot (w)
  "What catches W's eye: the last file it touched, else the cursor."
  (or (plist-get w :eye)
      (let ((win (frame-selected-window (neomoon-wisp--host))))
        (or (neomoon-wisp--at win (window-point win)) (neomoon-wisp--corner win)))))

(defun neomoon-wisp--agent-register (id type role)
  "Note agent ID (of TYPE, a ROLE session or not) as active now."
  (let ((e (assoc id neomoon-wisp--agents)))
    (unless e (setq e (list id)) (push e neomoon-wisp--agents))
    (setcdr e (plist-put (plist-put (plist-put (cdr e) :seen (float-time))
                                    :type (or type (plist-get (cdr e) :type)))
                         :role (or role (plist-get (cdr e) :role))))
    e))

(defun neomoon-wisp--agent-timer (id)
  (format "wisp-agent-%s" id))

(defun neomoon-wisp--make-room ()
  "Free a slot for a newcomer: the patrol steps aside, else the quietest agent."
  (if (neomoon-wisp--find neomoon-wisp--patrol-id)
      (neomoon-wisp--patrol-end)
    (when-let* ((victim (car (sort (seq-filter (lambda (w) (and (plist-get w :agent) (not (plist-get w :fade))))
                                               (copy-sequence neomoon-wisp--wisps))
                                   (lambda (a b) (< (plist-get a :seen) (plist-get b :seen))))))
                ((> (- (float-time) (plist-get victim :seen)) neomoon-wisp--agent-evict)))
      (neomoon-wisp--end victim 'quiet)))
  nil)

(defun neomoon-wisp--agent-wisp (id)
  "Agent ID's wisp, at its board row when a slot is free; nil when none can be had."
  (or (neomoon-wisp--find id)
      (when (neomoon-wisp--gpu-p)
        (unless neomoon-wisp--wisps (setq neomoon-wisp--frame (neomoon-wisp--graphic-frame)))
        (when (and (frame-live-p neomoon-wisp--frame) (neomoon-wisp--install))
          (if-let* ((w (neomoon-wisp--new id (neomoon-wisp--anchor id) 2)))
              (progn
                (plist-put w :agent t)
                (plist-put w :born (neomoon-wisp--now))   ; fades in at its board row
                (plist-put w :rgb (neomoon-wisp--colour 'neomoon-wisp-agent))
                (neomoon-wisp--push-b w)
                (neomoon-sched-after-idle 0 (lambda () (neomoon-wisp--agent-wander id))
                                          (neomoon-wisp--agent-timer id) :wait 1.4)
                w)
            (neomoon-wisp--make-room))))))

(defun neomoon-wisp--agent-wander (id)
  "Let agent ID's wisp meander around where it is."
  (when-let* ((w (neomoon-wisp--find id))
              ((not (plist-get w :fade)))
              ((not (plist-get w :persona)))
              ((not (plist-get w :ask)))
              ((not neomoon-wisp--play)))
    (plist-put w :mode 1)
    (neomoon-wisp--host)                ; re-home a deleted frame
    ;; a glide from where it is to where it is: the meander fades in, nothing jumps
    (neomoon-wisp--because 'wander "no work, meandering"
      (neomoon-wisp--move w (neomoon-wisp--retarget-from w) 6))))

(defun neomoon-wisp--agent-work (id file line)
  "Agent ID called a tool on FILE (at LINE): its wisp works there, pulsing once."
  (when-let* ((w (neomoon-wisp--agent-wisp id)))
    (let* ((spot (neomoon-wisp--file-spot file line))
           (to (or spot (neomoon-wisp--board-spot id) (plist-get w :to)))
           (mv (if spot 3 4)))
      (neomoon-sched-cancel (neomoon-wisp--agent-timer id))
      (plist-put w :seen (float-time))
      (plist-put w :mode 3)
      (plist-put w :pulse (neomoon-wisp--now))
      (when spot (plist-put w :eye spot))
      (if (and (equal to (plist-get w :to)) (eql mv (plist-get w :mv)))
          (neomoon-wisp--push-b w)
        (neomoon-wisp--because 'work
            (if spot (format "editing %s" (neomoon-wisp--where file line)) "working, at its board row")
          (neomoon-wisp--move w to mv))))))

;; The agent's wisp beats with its board row: the board's pulse (the row's transcript grew) calls this.
(defun neomoon-wisp-row-pulse (task)
  "Pulse the wisp of the agent whose board TASK just pulsed, on the same beat."
  (let ((tid (format "%s" (plist-get task :id))))
    (dolist (w neomoon-wisp--wisps)
      (when (and (plist-get w :agent) (not (plist-get w :fade))
                 (string-suffix-p (format "%s" (plist-get w :id)) tid))
        (plist-put w :pulse (neomoon-wisp--now))
        (neomoon-wisp--push-b w)))))

(defun neomoon-wisp--agent-rest (id)
  "Agent ID's call ended: its wisp wanders again after a while."
  (when (neomoon-wisp--find id)
    (neomoon-sched-after-idle 0 (lambda () (neomoon-wisp--agent-wander id))
                              (neomoon-wisp--agent-timer id) :wait neomoon-wisp--agent-linger)))

(defun neomoon-wisp--exit-kind (code)
  "How exit CODE (a number, a string or nil) is shown.
Returns `clean', `error', `snuff' or `unknown'.  0 and 75 (a restart or
update) are clean, 143 137 15 9 a signal, other numbers an error."
  (let ((n (cond ((numberp code) code)
                 ((and (stringp code) (string-match-p "\\`[0-9]+\\'" code)) (string-to-number code)))))
    (cond ((null n) 'unknown)
          ((memq n '(0 75)) 'clean)
          ((memq n '(143 137 15 9)) 'snuff)
          (t 'error))))

(defun neomoon-wisp--leave-how (kind)
  "The `neomoon-wisp--end' argument for exit KIND."
  (pcase kind ('clean nil) ('error 'error) ('snuff 'snuff) (_ 'quiet)))

(defun neomoon-wisp--agent-leave (id kind)
  "Agent ID is done: its wisp ends as exit KIND says.
`clean' is a green flash, `error' and `snuff' as in `neomoon-wisp--end',
anything else a plain fade."
  (setq neomoon-wisp--agents (assoc-delete-all id neomoon-wisp--agents))
  (neomoon-sched-cancel (neomoon-wisp--agent-timer id))
  (when-let* ((w (neomoon-wisp--find id)))
    (neomoon-wisp--because 'exit (format "agent ended (%s)" kind)
      (neomoon-wisp--end w (neomoon-wisp--leave-how kind)))))

(defun neomoon-wisp--session-end (event)
  "A session's claude exited (session.end: :primary, :code): end its wisp."
  (let* ((data (plist-get event :data))
         (kind (neomoon-wisp--exit-kind (plist-get data :code)))
         (id (if (plist-get data :primary) neomoon-wisp--manager-id (format "%s" (plist-get event :key)))))
    (when (and neomoon-wisps (neomoon-wisp--gpu-p))
      (neomoon-wisp--agent-leave id kind))))

(defun neomoon-wisp--agent-admit ()
  "A slot is free: let in the most recently active agent that waits."
  (when (seq-some (lambda (i) (not (neomoon-wisp--slot-busy-p i))) neomoon-wisp--agent-slots)
    (when-let* ((e (car (sort (seq-remove (lambda (e) (neomoon-wisp--find (car e)))
                                          (copy-sequence neomoon-wisp--agents))
                              (lambda (a b) (> (plist-get (cdr a) :seen) (plist-get (cdr b) :seen)))))))
      (neomoon-wisp--agent-wisp (car e)))))

(defun neomoon-wisp--agent-event (event)
  "Move an agent's wisp for EVENT: a start, a tool call, an end."
  (let* ((kind (plist-get event :kind))
         (data (plist-get event :data))
         (id (format "%s" (or (plist-get data :agent) (plist-get event :key))))
         (role (and (not (equal kind "agent.start")) (plist-get data :main) t))
         (status (plist-get data :status))
         (how (cond ((plist-get data :code) (neomoon-wisp--exit-kind (plist-get data :code)))
                     ((member status '(nil "" "done")) 'clean)
                     ((member status '("cancelled" "killed")) 'snuff)
                     (t 'error))))
    (when (and neomoon-wisps (not (string-empty-p id)) (neomoon-wisp--gpu-p))
      (pcase kind
        ("agent.start"
         (neomoon-wisp--agent-register id (plist-get data :agent_type) nil)
         (neomoon-wisp--agent-wisp id))
        ("tool.start"
         (neomoon-wisp--agent-register id (and role "role") role)
         (neomoon-wisp--agent-work id (plist-get data :file) (plist-get data :line)))
        ((or "tool.end" "turn.stop") (neomoon-wisp--agent-rest id))
        ("agent.end" (neomoon-wisp--agent-leave id how))
        ("task.end"
         (when (equal (plist-get data :kind) "agent")
           (let ((state (plist-get data :state))
                 (tid (string-remove-prefix "agent-" (format "%s" (plist-get event :key)))))
             (cond ((or (equal state "cancelled") (plist-get (plist-get data :result) :cancelled))
                    (neomoon-wisp--agent-leave tid 'snuff))
                   ((equal state "failed") (neomoon-wisp--agent-leave tid 'error))
                   ((equal state "lost") (neomoon-wisp--agent-leave tid 'unknown))))))))))

;;; Edit trails
;;
;; An agent's Edit or Write on a file a window shows arms a one-shot `after-change-functions' hook in
;; that buffer (the buffer reverts when the file changes on disk).  The lines that changed and are
;; in view glow in the agent's colour and fade in `neomoon-wisp--trail-alphas' steps with overlays.
;; Nothing runs while no edit is under way: the hook is removed after `neomoon-wisp--trail-arm-for'.

(defcustom neomoon-wisp-edit-trails t
  "Whether lines an agent's Edit or Write changed glow and fade."
  :type 'boolean :group 'neomoon-wisp)

(defconst neomoon-wisp--trail-tools '("Edit" "MultiEdit" "Write" "NotebookEdit"))
(defconst neomoon-wisp--trail-alphas '(0.38 0.26 0.15 0.07) "Glow strength per step, about 1 s apart.")
(defconst neomoon-wisp--trail-arm-for 15 "Seconds a buffer waits for its edit's change.")
(defconst neomoon-wisp--trail-max-lines 60 "Lines at most that glow after one change.")
(defvar-local neomoon-wisp--trail-rgb nil "The colour (a vector of floats) the armed edit glows in.")
(defvar-local neomoon-wisp--trail-region nil "The changed region (BEG . END) not yet shown.")
(defvar-local neomoon-wisp--trail-overlays nil)

(defun neomoon-wisp--trail-blend (rgb alpha)
  "RGB (three floats) over the default background at ALPHA, as a colour."
  (let ((bg (or (color-name-to-rgb (or (face-background 'default nil t) "black")) '(0.0 0.0 0.0))))
    (apply #'color-rgb-to-hex
           (append (cl-loop for ch below 3
                            collect (+ (* alpha (aref rgb ch)) (* (- 1 alpha) (nth ch bg))))
                   '(2)))))

(defun neomoon-wisp--trail-show (buf &optional alphas wait)
  "Glow the visible lines of BUF's changed region, then fade them.
ALPHAS and WAIT (seconds per step) default to the edit trails' own."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (when-let* ((region neomoon-wisp--trail-region)
                  (rgb neomoon-wisp--trail-rgb))
        (setq neomoon-wisp--trail-region nil)
        (mapc #'delete-overlay neomoon-wisp--trail-overlays)
        (setq neomoon-wisp--trail-overlays nil)
        (unless (neomoon-wisp--trail-gpu buf region rgb (or alphas neomoon-wisp--trail-alphas) wait)
          (dolist (win (get-buffer-window-list buf nil t))
            (save-excursion
              (let* ((beg (max (car region) (window-start win)))
                     (end (min (cdr region) (window-end win t)))
                     (lines 0))
                (goto-char (min beg (point-max)))
                (beginning-of-line)
                (while (and (< (point) end) (< lines neomoon-wisp--trail-max-lines))
                  (let ((o (make-overlay (point) (min (1+ (line-end-position)) (point-max)) buf)))
                    (overlay-put o 'priority -10)
                    (overlay-put o 'window win)
                    (push o neomoon-wisp--trail-overlays))
                  (setq lines (1+ lines))
                  (forward-line 1)))))
          (when neomoon-wisp--trail-overlays
            (neomoon-wisp--trail-step buf rgb (or alphas neomoon-wisp--trail-alphas) wait)))))))

(defun neomoon-wisp--trail-gpu (buf region rgb alphas wait)
  "Glow the visible lines of REGION (BEG . END) in each window of BUF on the GPU.
One region effect per window, fading over the steps ALPHAS would take;
non-nil when drawn.  Nil leaves the overlays to do it (GNU Emacs, no GPU,
a renderer without region slots)."
  (let ((drawn nil))
    (dolist (win (get-buffer-window-list buf nil t))
      (let* ((beg (max (car region) (window-start win)))
             (end (min (cdr region) (window-end win t)))
             (cap (save-excursion (goto-char (min beg (point-max)))
                                  (forward-line neomoon-wisp--trail-max-lines) (point)))
             (rect (and (< beg end)
                        (neomoon-region-fx-rect win (min beg (point-max)) (max beg (1- (min end cap)))))))
        (when (and rect (neomoon-region-fx-add 'glow rect rgb :strength (car alphas)
                                               :duration (* (length alphas) (or wait 1.0))))
          (setq drawn t))))
    drawn))

(defun neomoon-wisp--trail-step (buf rgb alphas &optional wait)
  "Paint BUF's glow at the first of ALPHAS, come back for the rest, WAIT s apart.
With none left, remove it."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (if (null alphas)
          (progn (mapc #'delete-overlay neomoon-wisp--trail-overlays)
                 (setq neomoon-wisp--trail-overlays nil))
        (let ((face `(:extend t :background ,(neomoon-wisp--trail-blend rgb (car alphas)))))
          (dolist (o neomoon-wisp--trail-overlays) (overlay-put o 'face face)))
        (neomoon-sched-after-idle 0 (lambda () (neomoon-wisp--trail-step buf rgb (cdr alphas) wait))
                                  (format "wisp-trail-%s" (buffer-name buf)) :wait (or wait 1.0) :always t)))))

(defun neomoon-wisp--trail-change (beg end _len)
  "Note a change of BEG to END in an armed buffer; show it once changes settle."
  (let ((buf (current-buffer)))
    (setq neomoon-wisp--trail-region
          (cons (min beg (or (car neomoon-wisp--trail-region) beg))
                (max end (or (cdr neomoon-wisp--trail-region) end))))
    (neomoon-sched-after-idle 0 (lambda () (neomoon-wisp--trail-show buf))
                              (format "wisp-trail-show-%s" (buffer-name buf)) :wait 0.3 :always t)))

(defun neomoon-wisp--trail-disarm (buf)
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (remove-hook 'after-change-functions #'neomoon-wisp--trail-change t))))

(defun neomoon-wisp--trail-arm (event)
  "Tool.start EVENT of an edit on a shown file: watch that buffer's next change."
  (let* ((data (plist-get event :data))
         (file (plist-get data :file))
         (buf (and neomoon-wisp-edit-trails
                   (member (plist-get data :tool) neomoon-wisp--trail-tools)
                   (stringp file) (not (string-empty-p file))
                   (find-buffer-visiting file))))
    (when (and buf (get-buffer-window-list buf nil t))
      (let ((id (format "%s" (or (plist-get data :agent) (plist-get event :key)))))
        (with-current-buffer buf
          (setq neomoon-wisp--trail-rgb
                (or (plist-get (neomoon-wisp--find id) :rgb)
                    (neomoon-wisp--colour (if (plist-get data :main)
                                              'neomoon-wisp-manager 'neomoon-wisp-agent))))
          (add-hook 'after-change-functions #'neomoon-wisp--trail-change nil t))
        (neomoon-sched-cancel (format "wisp-trail-off-%s" (buffer-name buf)))
        (neomoon-sched-after-idle 0 (lambda () (neomoon-wisp--trail-disarm buf))
                                  (format "wisp-trail-off-%s" (buffer-name buf))
                                  :wait neomoon-wisp--trail-arm-for :always t)))))

;;; Waits at your cursor
;;
;; While a permission prompt or question is pending (`claude-approve-changed-hook': a request of the
;; spool, or a dialog waiting in the terminal) the wisp of the agent that asks (the manager's when
;; the request names none out) flies to the point of the selected window and hovers there, pulsing
;; every `neomoon-wisp--ask-beat' seconds.  The beat timer exists only while something is pending;
;; once all is answered the wisp is let go (the manager roams, an agent wanders).

(defcustom neomoon-wisp-ask-at-cursor t
  "Whether the wisp of an agent blocked on a prompt hovers at your cursor."
  :type 'boolean :group 'neomoon-wisp)

(defconst neomoon-wisp--ask-beat 2.4 "Seconds between two slow pulses of a wisp that waits.")
(defvar claude-approve--pending)
(defvar claude-approve--waiting)

(defun neomoon-wisp--ask-id ()
  "The id of the asking wisp: the agent of a pending request, else the manager's."
  (or (seq-some (lambda (r)
                  (let* ((a (alist-get 'agent r))
                         (id (cond ((stringp a) a) ((listp a) (alist-get 'id a)))))
                    (and (stringp id) (neomoon-wisp--find id) id)))
                (and (boundp 'claude-approve--pending) claude-approve--pending))
      neomoon-wisp--manager-id))

(defun neomoon-wisp--ask-spot ()
  "The point of the selected window of the wisps' frame, in frame pixels."
  (progn
    (let ((win (frame-selected-window (neomoon-wisp--host))))
      (or (neomoon-wisp--at win (window-point win)) (neomoon-wisp--corner win)))))

(defun neomoon-wisp--ask-release ()
  "Let the waiting wisp go back to its own ways."
  (neomoon-sched-cancel 'wisp-ask)
  (when-let* ((id neomoon-wisp--asker)
              (w (neomoon-wisp--find id)))
    (plist-put w :ask nil)
    (plist-put w :seen (float-time))
    (if (equal id neomoon-wisp--manager-id)
        (progn (plist-put w :mode 1)
               (neomoon-wisp--roam-start)
               (neomoon-wisp--push-b w))
      (neomoon-wisp--agent-rest id)))
  (setq neomoon-wisp--asker nil))

(defun neomoon-wisp--ask-beat ()
  "Fly the waiting wisp to the cursor if that moved, and pulse it slowly."
  (let ((w (and neomoon-wisp--asker (neomoon-wisp--find neomoon-wisp--asker)))
        (spot (neomoon-wisp--ask-spot)))
    (if (or (null w) (plist-get w :fade) (null spot))
        (neomoon-wisp--ask-release)
      (plist-put w :seen (float-time))
      (plist-put w :pulse (neomoon-wisp--now))
      (if (and (plist-get w :to) (< (neomoon-wisp--chebyshev (plist-get w :to) spot) 12))
          (neomoon-wisp--push-b w)
        (neomoon-wisp--because 'ask "waiting at the cursor for an answer"
          (neomoon-wisp--move w spot 2))))))

(defun neomoon-wisp--chebyshev (a b)
  "The larger of the x and y distances of pixels A and B."
  (max (abs (- (car a) (car b))) (abs (- (cdr a) (cdr b)))))

(defun neomoon-wisp--ask-sync ()
  "Hover the asking wisp at the cursor while a request is pending, then let go."
  (let ((pending (or (bound-and-true-p claude-approve--pending)
                     (bound-and-true-p claude-approve--waiting))))
    (cond
     ((not (and pending neomoon-wisps neomoon-wisp-ask-at-cursor (neomoon-wisp--gpu-p)))
      (when neomoon-wisp--asker (neomoon-wisp--ask-release)))
     (t
      (let ((id (neomoon-wisp--ask-id)))
        (when (and neomoon-wisp--asker (not (equal id neomoon-wisp--asker)))
          (neomoon-wisp--ask-release))
        (when-let* ((w (if (equal id neomoon-wisp--manager-id)
                           (neomoon-wisp--manager)
                         (neomoon-wisp--find id))))
          (setq neomoon-wisp--asker id)
          (neomoon-wisp--manager-cancel)
          (neomoon-sched-cancel (neomoon-wisp--agent-timer id))
          (plist-put w :ask t)
          (plist-put w :mode 3)
          (neomoon-wisp--ask-beat)
          (unless (neomoon-sched-next-time 'wisp-ask)
            (neomoon-sched-every neomoon-wisp--ask-beat #'neomoon-wisp--ask-beat 'wisp-ask
                                 :always t))))))))

;;; Writing along the buffer
;;
;; `neomoon-wisp-touch' is how a wisp shows that its agent is changing a buffer: it flies to POS in
;; the window that shows BUFFER, scribbles along the line like a quill, pulses, and leaves a
;; short-lived glow of its colour on the new text (the edit trails' overlays).  The manager's wisp
;; calls it while its reply streams into the transcript: the stream's `change-hook' says text is
;; coming, the `drawn-hook' says where it landed.  A tool call that appears gets a hop to its row.
;; A moment after the last touch it goes back to its ways.  Other agents' replies are not streamed
;; to Emacs, so they do not write.

(defconst neomoon-wisp--speak-every 0.35 "Seconds between two glowing touches of one wisp.")
(defconst neomoon-wisp--write-alphas '(0.30 0.17 0.07) "Glow strength per step of fresh text.")
(defconst neomoon-wisp--write-step 0.45 "Seconds between two steps of that glow.")
;; Whimsy: the fresh text dries like ink.  A sweep of up to four segments lights from left to
;; right, each fading as the next lights, its hue drifting a little around the wisp's; the newest
;; segment's letters lean toward the wisp's colour and a small sparkle pops at the chunk's end.
;; At most five overlays live, one ink per buffer, and nothing runs once the last step is done.

(defcustom neomoon-wisp-whimsy t
  "Whether fresh text a wisp writes dries like ink, with a sparkle.
Nil keeps the plain fade."
  :type 'boolean :group 'neomoon-wisp)
(defconst neomoon-wisp--ink-segments 4 "Segments of the sweep, at most.")
(defconst neomoon-wisp--ink-chars 160 "Characters the sweep covers, from a chunk's end.")
(defconst neomoon-wisp--ink-step 0.16 "Seconds between two steps of the sweep.")
(defconst neomoon-wisp--ink-sparks ["✦" "✧" "·"] "The sparkle's glyphs, per step.")
(defvar-local neomoon-wisp--ink-overlays nil "The sweep's overlays: segments, sparkle.")
(defvar-local neomoon-wisp--ink-gpu nil
  "Non-nil while the sweep's segments are GPU region effects.
The overlays then paint no faces.")

(defun neomoon-wisp--ink-gpu-p ()
  "Non-nil when Neomacs can draw a shader surface inline."
  (and (featurep 'neomacs-surface) (neomoon-wisp--gpu-p)))

(defun neomoon-wisp--ink-glitter (rgb)
  "A GPU-drawn glitter of three twinkling stars in RGB's hue, as a string.
The shader (a declarative surface, 30 Hz, so a few pixels of GPU work)
shimmers the hue around RGB, twinkles each star at its own pace and fades
the whole by itself in about a second.  RGB is quantised so a hundred
chunks share a handful of surfaces."
  (let ((q (lambda (c) (/ (fround (* 7.0 c)) 7.0))))
    (propertize
     " " 'display
     `(surface
       :width 26 :height 18 :animate t :fps 30
       :shader ,(format "fn star(p: vec2<f32>, c: vec2<f32>, r: f32) -> f32 {
  let d = abs(p - c);
  return exp(-(d.x * d.y) * 9.0 / (r * r)) * exp(-length(p - c) / r);
}
fn mainImage(fragCoord: vec2<f32>) -> vec4<f32> {
  let uv = fragCoord / u.iResolution.xy;
  let t = u.iTime;
  let fade = 1.0 - smoothstep(0.35, 1.1, t);
  let base = vec3<f32>(%.3f, %.3f, %.3f);
  let shimmer = vec3<f32>(0.12 * sin(t * 9.0), 0.12 * sin(t * 9.0 + 2.1), 0.12 * sin(t * 9.0 + 4.2));
  let col = clamp(base + shimmer + vec3<f32>(0.25), vec3<f32>(0.0), vec3<f32>(1.0));
  let s = star(uv, vec2<f32>(0.3, 0.55), 0.22) * (0.5 + 0.5 * sin(t * 17.0))
        + star(uv, vec2<f32>(0.62, 0.3), 0.16) * (0.5 + 0.5 * sin(t * 13.0 + 1.7))
        + star(uv, vec2<f32>(0.8, 0.7), 0.12) * (0.5 + 0.5 * sin(t * 21.0 + 3.1));
  let a = clamp(s * fade, 0.0, 1.0);
  return vec4<f32>(col * a, a);
}"
                        (funcall q (aref rgb 0)) (funcall q (aref rgb 1)) (funcall q (aref rgb 2)))))))

(defun neomoon-wisp--ink-rgb (rgb shift)
  "RGB (three floats) with its hue moved by SHIFT (a fraction of the circle)."
  (pcase-let ((`(,h ,s ,l) (color-rgb-to-hsl (aref rgb 0) (aref rgb 1) (aref rgb 2))))
    (let ((c (color-hsl-to-rgb (mod (+ h shift) 1.0) s l)))
      (vector (nth 0 c) (nth 1 c) (nth 2 c)))))

(defun neomoon-wisp--ink-clear (buf)
  "Remove BUF's sweep."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (mapc #'delete-overlay neomoon-wisp--ink-overlays)
      (setq neomoon-wisp--ink-overlays nil neomoon-wisp--ink-gpu nil))))

(defun neomoon-wisp--ink-start (buf beg end rgb)
  "Start the sweep over BEG..END of BUF in RGB, in place of any earlier one."
  (neomoon-wisp--ink-clear buf)
  (with-current-buffer buf
    (let* ((beg (max beg (- end neomoon-wisp--ink-chars) (point-min)))
           (n (max 1 (min neomoon-wisp--ink-segments (- end beg))))
           (win (car (get-buffer-window-list buf nil t))))
      (when (and win (< beg end))
        (dotimes (i n)
          (let ((o (make-overlay (+ beg (/ (* i (- end beg)) n)) (+ beg (/ (* (1+ i) (- end beg)) n)) buf)))
            (overlay-put o 'priority -10)
            (overlay-put o 'window win)
            (push o neomoon-wisp--ink-overlays)))
        (setq neomoon-wisp--ink-overlays (nreverse neomoon-wisp--ink-overlays))
        (let ((o (make-overlay end end buf)))
          (overlay-put o 'window win)
          (setq neomoon-wisp--ink-overlays (append neomoon-wisp--ink-overlays (list o))))
        (setq neomoon-wisp--ink-gpu (neomoon-wisp--ink-draw-gpu win beg end n rgb))
        (neomoon-wisp--ink-step buf rgb 0 n)))))

(defun neomoon-wisp--ink-draw-gpu (win beg end n rgb)
  "Draw the N segments of BEG..END in WIN as `glow' effects lit in turn.
Each starts `neomoon-wisp--ink-step' seconds after the one before and
fades by itself.  Non-nil when all drew."
  (let ((ok (neomoon-region-fx-available-p)))
    (dotimes (i (if ok n 0))
      (let* ((a (+ beg (/ (* i (- end beg)) n))) (b (+ beg (/ (* (1+ i) (- end beg)) n)))
             (rect (neomoon-region-fx-rect win a b t)))
        (unless (and rect
                     (neomoon-region-fx-add 'glow rect (neomoon-wisp--ink-rgb rgb (* 0.03 (sin (* 2 i))))
                                            :strength 0.34 :delay (* i neomoon-wisp--ink-step)
                                            :duration 0.9))
          (setq ok nil))))
    ok))

(defun neomoon-wisp--ink-step (buf rgb step n)
  "Paint STEP of the sweep of N segments in BUF, then come back for the next."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (let ((last (+ n (length neomoon-wisp--ink-sparks))))
        (if (or (>= step last) (null neomoon-wisp--ink-overlays))
            (neomoon-wisp--ink-clear buf)
          (cl-loop for o in (unless neomoon-wisp--ink-gpu neomoon-wisp--ink-overlays) for i from 0 below n
                   do (let ((age (- step i)))
                        (overlay-put o 'face
                                     (when (>= age 0)
                                       (let* ((c (neomoon-wisp--ink-rgb rgb (* 0.03 (sin (+ i age)))))
                                              (f `(:extend t :background
                                                   ,(neomoon-wisp--trail-blend c (* 0.34 (expt 0.55 age))))))
                                         (if (and (= i (1- n)) (< age 2))
                                             (append f `(:foreground ,(neomoon-wisp--trail-blend c 0.35)))
                                           f))))))
          (let ((o (car (last neomoon-wisp--ink-overlays))))
            (cond
             ((< step (1- n)) nil)
             ;; GPU: one shader surface, set once, animated and faded by the renderer
             ((neomoon-wisp--ink-gpu-p)
              (unless (overlay-get o 'after-string)
                (overlay-put o 'after-string (neomoon-wisp--ink-glitter rgb))))
             ;; GNU Emacs: a glyph that changes per step
             (t (overlay-put o 'after-string
                             (propertize (aref neomoon-wisp--ink-sparks
                                               (min (1- (length neomoon-wisp--ink-sparks))
                                                    (- step (1- n))))
                                         'face `(:foreground ,(neomoon-wisp--trail-blend rgb 0.9)))))))
          (neomoon-sched-after-idle 0 (lambda () (neomoon-wisp--ink-step buf rgb (1+ step) n))
                                    (format "wisp-ink-%s" (buffer-name buf))
                                    :wait neomoon-wisp--ink-step :always t))))))

(defconst neomoon-wisp--write-move-every 0.3 "Seconds between two writing-driven retargets.")
(defconst neomoon-wisp--quill'((8 . -2) (-5 . 2) (7 . -1) (-3 . 1))
  "Pixel offsets a wisp hops through along the line it writes.")
(defvar neomoon-wisp--spoken 0 "Characters of the streaming block already seen.")
(defvar neomoon-wisp--grown 0 "Characters that arrived since the last touch.")
(defvar neomoon-wisp--tool-seen "" "The open tool whose row the wisp has hopped to.")

(defun neomoon-wisp--scribble (w spot)
  "Hop wisp W to the next quill offset around SPOT, at most every 0.3 s.
Calls inside that window coalesce into one hop to the latest SPOT; the
shader's working orbit keeps the wisp alive between hops."
  (let* ((d (nth (mod (or (plist-get w :quill) 0) (length neomoon-wisp--quill)) neomoon-wisp--quill))
         (to (cons (+ (car spot) (car d)) (+ (cdr spot) (cdr d))))
         (wait (max 0.05 (- (+ (or (plist-get w :quilled) 0.0) neomoon-wisp--write-move-every)
                            (float-time)))))
    (neomoon-sched-cancel 'wisp-quill)
    (neomoon-sched-after-idle
     0 (lambda ()
         (unless (plist-get w :fade)
           (plist-put w :quilled (float-time))
           (plist-put w :quill (1+ (or (plist-get w :quill) 0)))
           (neomoon-wisp--because 'speak "scribbling while writing"
             (neomoon-wisp--move w to))))
     'wisp-quill :wait wait :always t)))

(defun neomoon-wisp--write-done ()
  "The manager's wisp has written enough: back to its ways."
  (when-let* ((w (neomoon-wisp--find neomoon-wisp--manager-id)))
    (plist-put w :speaking nil))
  (neomoon-wisp--manager-roam))

(defun neomoon-wisp-touch (buffer pos &optional beg id)
  "Show wisp ID (default the manager's) writing at POS of BUFFER.
It flies there, scribbles, pulses, and with BEG the text from BEG to POS glows
in its colour for a moment.  With BEG a touch comes at most every
`neomoon-wisp--speak-every' seconds.  Non-nil when the wisp moved."
  (when (and neomoon-wisps (buffer-live-p buffer) (neomoon-wisp--gpu-p))
    (let* ((mgr (or (null id) (equal id neomoon-wisp--manager-id)))
           (w (if mgr (and neomoon-wisp-manager (neomoon-wisp--manager)) (neomoon-wisp--find id)))
           (now (float-time)))
      (when (and w (not (plist-get w :fade))
                 (or (null beg) (> (- now (or (plist-get w :touched) 0.0)) neomoon-wisp--speak-every)))
        (when-let* ((win (seq-find (lambda (x) (eq (window-buffer x) buffer)) (neomoon-wisp--windows)))
                    (spot (neomoon-wisp--at win pos)))
          (plist-put w :touched now)
          (plist-put w :seen now)
          (plist-put w :mode 3)
          (plist-put w :pulse (neomoon-wisp--now))
          (when mgr
            (neomoon-wisp--manager-cancel)
            (plist-put w :speaking t)
            (neomoon-wisp--roam-start)
            (neomoon-sched-after-idle 0 #'neomoon-wisp--write-done 'wisp-manager-home
                                      :wait neomoon-wisp--manager-linger))
          (if (and (> (neomoon-wisp--gap spot (or (plist-get w :to) '(0 . 0))) 3.0)
                   (> (- (float-time) (or (plist-get w :quilled) 0.0)) neomoon-wisp--write-move-every))
              (neomoon-wisp--because 'speak (if beg "streaming reply" "tool call in the transcript")
                (plist-put w :quilled (float-time))
                (neomoon-wisp--move w spot))
            (neomoon-wisp--push-b w))
          (neomoon-wisp--scribble w spot)
          (when (and beg (plist-get w :rgb))
            (if neomoon-wisp-whimsy
                (neomoon-wisp--ink-start buffer (max (point-min) beg) (min (point-max) pos) (plist-get w :rgb))
              (with-current-buffer buffer
                (setq neomoon-wisp--trail-rgb (plist-get w :rgb)
                      neomoon-wisp--trail-region (cons (max (point-min) beg) (min (point-max) pos)))
                (neomoon-wisp--trail-show buffer neomoon-wisp--write-alphas neomoon-wisp--write-step))))
          t)))))

(defun neomoon-wisp--gap (a b)
  "Pixels between the points A and B, both (X . Y)."
  (sqrt (+ (expt (float (- (car a) (car b))) 2) (expt (float (- (cdr a) (cdr b))) 2))))

(defun neomoon-wisp--speak (state text)
  "The streaming block is in STATE with TEXT: note what grew.
The wisp goes to the text once it is drawn (`neomoon-wisp--stream-drawn')."
  (condition-case err
      (if (eq state 'streaming)
          (setq neomoon-wisp--grown (+ neomoon-wisp--grown (max 0 (- (length text) neomoon-wisp--spoken)))
                neomoon-wisp--spoken (length text))
        (setq neomoon-wisp--spoken 0 neomoon-wisp--grown 0 neomoon-wisp--tool-seen "")
        (when-let* ((w (neomoon-wisp--find neomoon-wisp--manager-id))
                    ((plist-get w :speaking)))
          (neomoon-sched-after-idle 0 #'neomoon-wisp--write-done
                                    'wisp-manager-home :wait neomoon-wisp--manager-linger)))
    (error (message "wisp speech: %s" (error-message-string err)))))

(defun neomoon-wisp--stream-drawn ()
  "The streaming entry was drawn in the current buffer: write along its end."
  (condition-case err
      (when (and neomoon-wisps (eq claude-transcript-stream--state 'streaming)
                 (claude-transcript--main-buffer-p))
        (let ((tool claude-transcript-stream--tool) (pos (point-max)))
          (cond ((string-empty-p tool) (setq neomoon-wisp--tool-seen ""))
                ((not (equal tool neomoon-wisp--tool-seen))
                 (setq neomoon-wisp--tool-seen tool)
                 (neomoon-wisp-touch (current-buffer) pos)))
          (when (and (> neomoon-wisp--grown 0)
                     (neomoon-wisp-touch (current-buffer) pos
                                         (max (point-min) (- pos (min neomoon-wisp--grown 240)))))
            (setq neomoon-wisp--grown 0 neomoon-wisp--wrote-at (float-time)))))
    (error (message "wisp writing: %s" (error-message-string err)))))

(defconst neomoon-wisp--reply-steps 5 "Touches along a whole reply that did not stream.")

(defun neomoon-wisp--reply-sweep (buffer beg end i)
  "Touch step I of the sweep along BEG..END of BUFFER, then schedule the next."
  (when (buffer-live-p buffer)
    (let* ((n neomoon-wisp--reply-steps)
           (from (+ beg (/ (* (1- i) (- end beg)) n)))
           (to (+ beg (/ (* i (- end beg)) n))))
      (with-current-buffer buffer
        (when (and (<= to (point-max)) (< from to))
          (neomoon-wisp-touch buffer to from)))
      (when (< i n)
        (neomoon-sched-after-idle 0 (lambda () (neomoon-wisp--reply-sweep buffer beg end (1+ i)))
                                  'wisp-reply-sweep :wait (* 1.05 neomoon-wisp--speak-every))))))

(defun neomoon-wisp--entered (regions)
  "Replies entered the current buffer whole in REGIONS: the wisp sweeps along them.
A reply that streamed was written along already."
  (condition-case err
      (when (and neomoon-wisps (claude-transcript--main-buffer-p)
                 (> (- (float-time) neomoon-wisp--wrote-at) 30))
        (let ((r (car (last regions))))
          (when (and r (< (car r) (cdr r)))
            (neomoon-wisp--reply-sweep (current-buffer) (car r) (cdr r) 1))))
    (error (message "wisp sweep: %s" (error-message-string err)))))

(defun neomoon-wisp-event (event)
  "Move the wisps for EVENT, a plist of the event log."
  (let ((kind (plist-get event :kind)))
    (when (and neomoon-wisps (equal kind "tool.start")) (neomoon-wisp--trail-arm event))
    (cond ((equal kind "agent.start")
           ;; the newcomer's wisp first: the manager's spark flies to it
           (neomoon-wisp--agent-event event)
           (neomoon-wisp--manager-event event))
          ((member kind '("tool.start" "tool.end" "turn.stop"))
           (if (neomoon-wisp--manager-turn-p event)
               (neomoon-wisp--manager-event event)
             (neomoon-wisp--agent-event event)))
          ((member kind '("agent.end" "task.end")) (neomoon-wisp--agent-event event))
          ((equal kind "session.end") (neomoon-wisp--session-end event))
          (t (neomoon-wisp--repair-event event)))))

(defun neomoon-wisp--repair-event (event)
  "Move the repair wisps for EVENT, a plist of the event log."
  (let* ((kind (plist-get event :kind))
         (id (neomoon-wisp--key event))
         (data (plist-get event :data))
         (w (and id (neomoon-wisp--find id))))
    (when (and (member kind '("livefix.start" "livefix.prompt" "livefix.test" "livefix.done"
                              "hotfix.start" "hotfix.test" "hotfix.done"
                              "patch.apply" "patch.refused" "patch.rollback"))
               id
               (not (and w (plist-get w :fade)))
               (neomoon-wisp--gpu-p))
      (if (and (not w) (>= (neomoon-wisp--repairs-out) neomoon-wisp--repairs))
          (setq neomoon-wisp--waiting (append neomoon-wisp--waiting (list event)))
        (unless neomoon-wisp--wisps (setq neomoon-wisp--frame (neomoon-wisp--graphic-frame)))
        (when (and (frame-live-p neomoon-wisp--frame) (neomoon-wisp--install))
          (unless w
            (setq w (neomoon-wisp--new id (or (neomoon-wisp--work-spot id) (neomoon-wisp--fallback))))
            (unless w
              ;; the slots are taken (by agents): one of them dives back, the repair waits
              (neomoon-wisp--make-room)
              (setq neomoon-wisp--waiting (append neomoon-wisp--waiting (list event)))))
          (when w
            (plist-put w :seen (float-time))
            (when (plist-get data :file) (plist-put w :file (plist-get data :file)))
            (when (plist-get data :function) (plist-put w :function (plist-get data :function)))
            (when (equal (plist-get event :src) "hotfix")
              (plist-put w :rgb (neomoon-wisp--colour 'neomoon-wisp-hotfix)))
            (let ((source (neomoon-wisp--source-spot (plist-get w :file) (plist-get w :function))))
              (pcase kind
                ("hotfix.start" (plist-put w :mode 3))
                ("hotfix.test"
                 (plist-put w :mode 3)
                 (when source (neomoon-wisp--because 'repair "fixer testing a hotfix"
                                (neomoon-wisp--move w source))))
                ("livefix.prompt"
                 (plist-put w :mode 3)
                 (plist-put w :rgb (neomoon-wisp--colour
                                    (if (string-match-p "sonnet\\|opus" (or (plist-get data :model) ""))
                                        'neomoon-wisp-strong 'neomoon-wisp-fast)))
                 (neomoon-wisp--because 'repair "fixer prompting a live fix"
                   (neomoon-wisp--move w (or source (let ((to (plist-get w :to)))
                                                      (cons (- (car to) 60) (+ (cdr to) 24)))))))
                ("livefix.test"
                 (plist-put w :mode 3)
                 (let ((at (or source (plist-get w :to))))
                   (neomoon-wisp--because 'repair "fixer testing a live fix"
                     (neomoon-wisp--move w (cons (+ (car at) (* 8 (frame-char-width (neomoon-wisp--host))))
                                                 (+ (cdr at) (frame-char-height (neomoon-wisp--host))))))))
                ("patch.apply" (neomoon-wisp--because 'repair "patch applied" (neomoon-wisp--end w nil)))
                ((or "patch.refused" "patch.rollback")
                 (neomoon-wisp--because 'repair (format "fixer: %s" kind) (neomoon-wisp--end w t)))
                ((or "livefix.done" "hotfix.done")
                 (unless (equal (plist-get data :state) "workaround")
                   (neomoon-wisp--because 'repair (format "fixer: %s" kind) (neomoon-wisp--end w t))))))))))))

(defun neomoon-wisp-call (id spot)
  "Call the wisp ID to SPOT (X . Y), a frame pixel, and keep it there.
Another app's wisp: it lives until `neomoon-wisp-release'.
Nil when no wisp can be drawn (no GPU, no free slot, the wisps off)."
  (when (and neomoon-wisps (neomoon-wisp--gpu-p))
    (unless neomoon-wisp--wisps (setq neomoon-wisp--frame (neomoon-wisp--graphic-frame)))
    (when (and (frame-live-p neomoon-wisp--frame) (neomoon-wisp--install))
      (neomoon-wisp--manager)
      (let ((w (or (neomoon-wisp--find id) (neomoon-wisp--new id spot))))
        (when w
          (plist-put w :seen (float-time))
          (plist-put w :mode 3)
          (neomoon-wisp--because 'call "called to a spot" (neomoon-wisp--move w spot))
          w)))))

(defun neomoon-wisp-release (id &optional fizzle)
  "Let the wisp ID go: a pulse, or a dim fizzle when FIZZLE."
  (when-let* ((w (neomoon-wisp--find id)))
    (neomoon-wisp--end w fizzle)))

(defun neomoon-wisp-clear ()
  "Remove every wisp now."
  (interactive)
  (setq neomoon-wisp--waiting nil)
  (neomoon-wisp--manager-cancel)
  (neomoon-wisp--patrol-stop)
  (neomoon-wisp--uninstall))

(defun neomoon-wisp-start ()
  "Follow the event log for the fixer's phases, and plan the patrols.
Nil when the log cannot be followed."
  (neomoon-wisp--patrol-schedule)
  (neomoon-wisp-grab-mode 1)
  (neomoon-wisp--track)
  (dolist (v '(neomoon-wisps neomoon-neomacs-fx neomoon-wisp-manager))
    (add-variable-watcher v #'neomoon-wisp--manager-watch))
  (add-hook 'server-after-make-frame-hook #'neomoon-wisp--manager-sync)
  (add-hook 'delete-frame-functions #'neomoon-wisp--rehome)
  (setq neomoon-wisp--last-size (neomoon-wisp--frame-size))
  (add-hook 'window-size-change-functions #'neomoon-wisp--size-changed)
  (add-hook 'claude-transcript-stream-change-hook #'neomoon-wisp--speak)
  (add-hook 'claude-transcript-stream-drawn-hook #'neomoon-wisp--stream-drawn)
  (add-hook 'claude-transcript-view-entered-hook #'neomoon-wisp--entered)
  (add-hook 'claude-approve-changed-hook #'neomoon-wisp--ask-sync)
  (neomoon-wisp--manager-sync)
  (neomoon-events-subscribe 'neomoon-wisp #'neomoon-wisp-event))

(defun neomoon-wisp-demo-manager ()
  "Play a fake manager turn: a tool call on this file, one elsewhere, a spawn."
  (interactive)
  (unless (neomoon-wisp--gpu-p) (user-error "Wisps need Neomacs with its effects on"))
  (let ((file (or buffer-file-name "")) (line (line-number-at-pos (window-start))))
    (cl-loop for (delay kind data) in `((0 "tool.start" (:main t :file ,file :line ,(+ line 3)))
                                        (2.5 "tool.end" (:main t))
                                        (6 "tool.start" (:main t :file ""))
                                        (7.5 "agent.start" nil)
                                        (10 "tool.end" (:main t))
                                        (13 "turn.stop" (:main t)))
             do (neomoon-sched-after-idle
                 0 (apply-partially #'neomoon-wisp-event (list :src "demo" :kind kind :key "demo" :data data))
                 (format "wisp-demo-manager-%s-%s" kind delay) :wait delay))))

(defun neomoon-wisp-demo (&optional manager)
  "Play a fake repair: a wisp appears, thinks, tests, and lands with a pulse.
With a prefix argument MANAGER, play a manager turn instead."
  (interactive "P")
  (if manager (neomoon-wisp-demo-manager) (neomoon-wisp--demo-repair)))

(defun neomoon-wisp--demo-repair ()
  "Play a fake repair."
  (unless (neomoon-wisp--gpu-p) (user-error "Wisps need Neomacs with its effects on"))
  (let* ((id (format "demo%04d" (random 10000)))
         (file (or (and buffer-file-name (file-name-nondirectory buffer-file-name)) ""))
         (fn (or (save-excursion (beginning-of-defun)
                                 (and (looking-at "(\\(?:cl-\\)?defun[ \t]+\\([^ \t\n()]+\\)")
                                      (match-string-no-properties 1)))
                 "")))
    (cl-loop for (delay kind data) in `((0 "livefix.start" (:file ,file :function ,fn))
                                        (1.5 "livefix.prompt" (:model "claude-haiku-5-5"))
                                        (4.0 "livefix.test" (:model "claude-haiku-5-5"))
                                        (6.5 "patch.apply" nil))
             do (neomoon-sched-after-idle
                 0 (apply-partially #'neomoon-wisp-event
                                    (list :src "demo" :kind kind :key id :data data))
                 (format "wisp-demo-%s-%s" id kind) :wait delay))))

;;; Patrols

(defconst neomoon-wisp--patrol-idle 8 "Seconds Emacs must be idle before a patrol starts.")
(defconst neomoon-wisp--linger 2.6 "Seconds a patrol wisp lingers at a spot.")

(defun neomoon-wisp--patrol-schedule (&optional delay)
  "Plan the next patrol in DELAY seconds, or after a randomized interval."
  (neomoon-sched-cancel 'wisp-patrol)
  (when (numberp neomoon-wisp-patrol-interval)
    (neomoon-sched-after-idle
     0 #'neomoon-wisp--patrol 'wisp-patrol
     :wait (or delay (* neomoon-wisp-patrol-interval (+ 0.5 (/ (random 1000) 1000.0)))))))

(defun neomoon-wisp--patrol-stop ()
  "Cancel the patrol's timer and stop watching for keys."
  (neomoon-sched-cancel 'wisp-patrol)
  (remove-hook 'pre-command-hook #'neomoon-wisp--patrol-end))

(defun neomoon-wisp--patrol-ok-p ()
  "Non-nil when a patrol may start.
Emacs idle, its frame focused and visible, no wisp at work."
  (let ((f (neomoon-wisp--graphic-frame)))
    (and (neomoon-wisp--gpu-p) (null neomoon-wisp--wisps) (null neomoon-wisp--waiting)
         f (frame-visible-p f) (eq (frame-focus-state f) t)
         (>= (float-time (or (current-idle-time) 0)) neomoon-wisp--patrol-idle))))

(defun neomoon-wisp--random-in (lo hi)
  "A random integer from LO to HI."
  (+ lo (random (max 1 (- hi lo)))))

(defun neomoon-wisp--patrol-spots ()
  "Two to four spots worth a look on the wisps' frame."
  (let* ((windows (neomoon-wisp--windows))
         (rows (seq-mapcat
                (lambda (w)
                  (when (equal (buffer-name (window-buffer w)) (bound-and-true-p neomoon-work-buffer))
                    (with-current-buffer (window-buffer w)
                      (let ((at (window-start w)) (end (window-end w t)) spots)
                        (while (and at (< at end))
                          (when-let* (((get-text-property at 'neomoon-repair-id))
                                      (xy (neomoon-wisp--at
                                           w (save-excursion (goto-char at) (line-end-position)))))
                            (push xy spots))
                          (setq at (next-single-property-change at 'neomoon-repair-id nil end)))
                        spots))))
                windows))
         (text (delq nil (mapcar (lambda (w)
                                   (pcase-let ((`(,l ,top ,r ,bot) (window-inside-pixel-edges w)))
                                     (when (> (- bot top) 60)
                                       (cons (neomoon-wisp--random-in (+ l 20) (- r 20))
                                             (neomoon-wisp--random-in (+ top 20) (- bot 20))))))
                                 windows)))
         (lines (delq nil (mapcar (lambda (w)
                                    (when (> (window-mode-line-height w) 0)
                                      (pcase-let ((`(,l ,_ ,r ,bot) (window-pixel-edges w)))
                                        (cons (neomoon-wisp--random-in (+ l 40) (- r 40))
                                              (- bot (/ (window-mode-line-height w) 2))))))
                                  windows)))
         (pick (lambda (l) (and l (nth (random (length l)) l)))))
    (delq nil (list (funcall pick rows) (funcall pick text) (funcall pick lines)
                    (and (zerop (random 2)) (funcall pick text))))))

(defun neomoon-wisp--patrol ()
  "Start a patrol when Emacs allows it, else try again in a minute."
  (if (not (neomoon-wisp--patrol-ok-p))
      (neomoon-wisp--patrol-schedule 60)
    (setq neomoon-wisp--frame (neomoon-wisp--graphic-frame))
    (let ((spots (neomoon-wisp--patrol-spots)))
      (if (not (and spots (neomoon-wisp--install)))
          (neomoon-wisp--patrol-schedule)
        (let ((w (neomoon-wisp--new neomoon-wisp--patrol-id (car spots))))
          (plist-put w :rgb (neomoon-wisp--colour 'neomoon-wisp-patrol))
          (neomoon-wisp--push w)
          (add-hook 'pre-command-hook #'neomoon-wisp--patrol-end)
          (neomoon-wisp--patrol-step w (cdr spots)))))))

(defun neomoon-wisp--patrol-step (w spots)
  "After a linger, hop W to the first of SPOTS, or fade it when none is left."
  (neomoon-sched-cancel 'wisp-patrol)
  (neomoon-sched-after-idle
   0 (lambda ()
       (when (and (memq w neomoon-wisp--wisps) (not (plist-get w :fade)))
         (if (null spots) (neomoon-wisp--patrol-end)
           (neomoon-wisp--because 'patrol "on patrol" (neomoon-wisp--move w (car spots)))
           (neomoon-wisp--patrol-step w (cdr spots)))))
   'wisp-patrol :wait neomoon-wisp--linger))

(defun neomoon-wisp--patrol-end ()
  "Fade the patrol wisp, if any, and plan the next patrol."
  (remove-hook 'pre-command-hook #'neomoon-wisp--patrol-end)
  (when-let* ((w (neomoon-wisp--find neomoon-wisp--patrol-id)))
    (neomoon-wisp--because 'patrol "patrol over" (neomoon-wisp--end w 'quiet)))
  (neomoon-wisp--patrol-schedule))

;; Following on load, so a live reload starts it too (subscribing twice is the same subscription)
(defun neomoon-wisp--slot-change (state)
  "Slot became STATE: idle drops the wisps, active restores them and the patrols."
  (cond ((neomoon-wisp--slot-ok-p)
         (neomoon-wisp--patrol-schedule)
         (neomoon-wisp--manager-sync))
        ((eq state 'idle) (neomoon-wisp-clear))))

(with-eval-after-load 'neomoon-slot
  (add-hook 'neomoon-slot-change-hook #'neomoon-wisp--slot-change))

;;; Play (Vibe)
;;
;; While the Vibe row of the board is selected the wisps are free: the manager's, the agents' that are
;; not at work and up to `neomoon-wisp--play-extra' extra ones in free slots take the shader's play
;; movement (5).  Every `neomoon-wisp--play-every' seconds one timer alternately gathers them round
;; one spot and scatters them; each trip is a single write of the slot's uniforms, the shader draws
;; the slow flight, the meander and its detours.  Nothing else runs, so it costs nothing at rest.

(defconst neomoon-wisp--play-mv 5 "The shader's movement of a playing wisp.")
(defconst neomoon-wisp--play-every 25.0 "Seconds between a gathering and a scattering.")
(defconst neomoon-wisp--play-extra 2 "Wisps made for play, when slots are free.")
(defconst neomoon-wisp--play-busy 6.0 "Seconds after a call during which a wisp is left to its work.")

(defun neomoon-wisp--random-spot ()
  "A random point (X . Y) of the frame, away from its edges."
  (pcase-let ((`(,w . ,h) (neomoon-wisp--frame-size)))
    (let ((p (neomoon-wisp--clamp (cons (neomoon-wisp--random-in 0 (round w))
                                        (neomoon-wisp--random-in 0 (round h))))))
      (cons (round (car p)) (round (cdr p))))))

(defun neomoon-wisp--play-fill ()
  "Make play's extra wisps where slots are free; non-nil when the manager is out."
  (when (neomoon-wisp--manager)
    (dotimes (i neomoon-wisp--play-extra)
      (let ((id (format "play-%d" i)))
        (unless (neomoon-wisp--find id)
          (when-let* ((w (neomoon-wisp--new id (neomoon-wisp--random-spot) neomoon-wisp--play-mv)))
            (plist-put w :agent t)
            (plist-put w :play t)
            (plist-put w :rgb (neomoon-wisp--colour 'neomoon-wisp-agent))
            (neomoon-wisp--push-b w)))))
    t))

(defun neomoon-wisp--play-step ()
  "Send the wisps that are not at work to a gathering spot, or to scattered ones."
  (if (not (and neomoon-wisp--play (neomoon-wisp--gpu-p) (frame-live-p neomoon-wisp--frame)))
      (neomoon-sched-cancel 'wisp-play)
    (when (neomoon-wisp--play-fill)
      (let* ((now (float-time))
             (gather (eq (setq neomoon-wisp--play (if (eq neomoon-wisp--play 'gather) 'scatter 'gather))
                         'gather))
             (centre (neomoon-wisp--random-spot)))
        (dolist (w neomoon-wisp--wisps)
          (when (and (not (plist-get w :fade))
                     (not (and (equal (plist-get w :id) neomoon-wisp--manager-id)
                               neomoon-wisp--held))
                     (or (plist-get w :play) (> (- now (plist-get w :seen)) neomoon-wisp--play-busy)))
            (when (plist-get w :play) (plist-put w :seen now))
            (plist-put w :mode 1)
            (neomoon-wisp--because 'play (if gather "play: gathering" "play: scattering")
             (neomoon-wisp--move
             w (if gather
                   (let ((p (neomoon-wisp--clamp (cons (+ (car centre) (- (random 91) 45))
                                                       (+ (cdr centre) (- (random 91) 45))))))
                     (cons (round (car p)) (round (cdr p))))
                 (neomoon-wisp--random-spot))
             neomoon-wisp--play-mv))))))))

(defun neomoon-wisp-play (on)
  "Let the wisps play when ON (Vibe), else bring them back to their ways."
  (cond
   (on
    (unless neomoon-wisp--play
      (setq neomoon-wisp--play 'scatter)
      (neomoon-wisp--play-step)
      (neomoon-sched-every neomoon-wisp--play-every #'neomoon-wisp--play-step 'wisp-play)))
   (neomoon-wisp--play
    (setq neomoon-wisp--play nil)
    (neomoon-sched-cancel 'wisp-play)
    (dolist (w (copy-sequence neomoon-wisp--wisps))
      (cond ((plist-get w :play) (neomoon-wisp--end w 'quiet))
            ((equal (plist-get w :id) neomoon-wisp--manager-id)
             (plist-put w :resting t)
             (neomoon-wisp--move w (plist-get w :to) 0))
            ((plist-get w :agent) (neomoon-wisp--agent-wander (plist-get w :id))))))))

(unless noninteractive (neomoon-wisp-start))

(when (fboundp 'neomoon-sched-retime) (neomoon-sched-retime 'wisp-sweep 2))

(provide 'neomoon-wisp)
;;; neomoon-wisp.el ends here
