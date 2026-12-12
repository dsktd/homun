;;; widgetry-backdrop.el --- Shader backdrops behind card text -*- lexical-binding: t; -*-

;; This is free and unencumbered software released into the public domain.

;; Package-Requires: ((emacs "29.1"))

;;; Commentary:

;; A library of small WGSL `mainImage' backdrops for the `:backdrop' face attribute of
;; Neomacs (feature `neomacs-backdrop').  Everything here is inert elsewhere:
;; `widgetry-backdrop-spec' returns nil unless `(featurep 'neomacs-backdrop)', so a face
;; built from it is the plain face on GNU Emacs and on a Neomacs without the feature.
;;
;; Each backdrop paints the face's own background (`iFaceBg') and moves it a little
;; towards a tone, never beyond a few percent, so the text on it keeps its contrast; it
;; also nudges away from the text colour (`iFaceFg').  Everything moves slowly (no
;; flicker) and reads well at 15 fps.  Uniforms: c is the tone (linear, as the chips'),
;; p.x the strength (0..1, default 1) and p.y the speed (default 1).
;;
;; Entries (`widgetry-backdrop-names'): aurora, plasma, grid (doing), calm (done),
;; glow (attention), stars (idle), scan (error).  `widgetry-backdrop-for-state' picks
;; one per state.

;;; Code:

(require 'cl-lib)

(defconst widgetry-backdrop--wgsl-common
  "fn bd_bg() -> vec4<f32> { return u.iFaceBg; }
fn bd_fg() -> vec4<f32> { return u.iFaceFg; }
fn bd_px(frag: vec2<f32>) -> vec2<f32> { return frag / (max(u.iResolution.z, 1.0) * 90.0); }
fn bd_t() -> f32 { return u.iTime * u_p().y; }
fn bd_hash(p: vec2<f32>) -> f32 {
  var q = fract(p * vec2<f32>(123.34, 456.21));
  q = q + vec2<f32>(dot(q, q + vec2<f32>(45.32)));
  return fract(q.x * q.y);
}
fn bd_noise(p: vec2<f32>) -> f32 {
  let i = floor(p);
  let f = fract(p);
  let w = f * f * (vec2<f32>(3.0) - 2.0 * f);
  let a = mix(bd_hash(i), bd_hash(i + vec2<f32>(1.0, 0.0)), w.x);
  let b = mix(bd_hash(i + vec2<f32>(0.0, 1.0)), bd_hash(i + vec2<f32>(1.0, 1.0)), w.x);
  return mix(a, b, w.y);
}
fn bd_fbm(p: vec2<f32>) -> f32 {
  return 0.5 * bd_noise(p) + 0.3 * bd_noise(p * 2.03 + vec2<f32>(7.1, 3.7))
    + 0.2 * bd_noise(p * 4.01 + vec2<f32>(1.3, 9.2));
}
// the pattern PAT (0..1) as a face-coloured pixel: a small step towards the tone
fn bd_finish(pat: f32) -> vec4<f32> {
  let bg = bd_bg().rgb;
  let fg = bd_fg().rgb;
  let k = clamp(u_p().x, 0.0, 1.0) * clamp(pat, 0.0, 1.0);
  let lum = vec3<f32>(0.299, 0.587, 0.114);
  let away = sign(dot(bg - fg, lum));
  let col = mix(bg, mix(bg, u_c().rgb, 0.4), k) + vec3<f32>(away * 0.03 * k);
  return vec4<f32>(clamp(col, vec3<f32>(0.0), vec3<f32>(1.0)), 1.0);
}
"
  "Helpers shared by the backdrops.
Only `bd_bg' and `bd_fg' read the V2 prelude.")

(defconst widgetry-backdrop--wgsl
  '((aurora . "fn mainImage(fragCoord: vec2<f32>) -> vec4<f32> {
  let p = bd_px(fragCoord);
  let t = bd_t();
  let n = bd_fbm(vec2<f32>(p.x * 0.7 + t * 0.06, p.y * 0.5 - t * 0.04));
  let band = 0.5 + 0.5 * sin(p.x * 0.9 + n * 4.0 + t * 0.2 + p.y * 0.6);
  return bd_finish(smoothstep(0.25, 1.0, band * (0.5 + 0.5 * n)));
}")
    (plasma . "fn mainImage(fragCoord: vec2<f32>) -> vec4<f32> {
  let p = bd_px(fragCoord) * 1.4;
  let t = bd_t() * 0.35;
  let v = sin(p.x * 1.3 + t) + sin(p.y * 1.7 - t * 1.2)
    + sin((p.x + p.y) * 0.9 + t * 0.7) + sin(length(p - vec2<f32>(2.0, 1.0)) * 1.6 - t);
  return bd_finish(0.5 + 0.125 * v);
}")
    (grid . "fn mainImage(fragCoord: vec2<f32>) -> vec4<f32> {
  let cell = max(u.iResolution.z, 1.0) * 18.0;
  let g = fragCoord / cell;
  let f = abs(fract(g) - vec2<f32>(0.5));
  let line = smoothstep(0.42, 0.5, max(f.x, f.y));
  let wave = 0.5 + 0.5 * sin((g.x + g.y) * 0.35 - bd_t() * 0.9);
  return bd_finish(line * (0.25 + 0.75 * wave) * 1.3 + 0.12 * wave);
}")
    (calm . "fn mainImage(fragCoord: vec2<f32>) -> vec4<f32> {
  let p = bd_px(fragCoord);
  let n = bd_fbm(p * 0.8 + vec2<f32>(bd_t() * 0.03, 0.0));
  return bd_finish(smoothstep(0.2, 0.8, n) * 0.7);
}")
    (glow . "fn mainImage(fragCoord: vec2<f32>) -> vec4<f32> {
  let res = u.iResolution.xy;
  let uv = (fragCoord - res * 0.5) / res.y;
  let pulse = 0.5 + 0.5 * sin(bd_t() * 1.3);
  let d = length(uv * vec2<f32>(0.6, 1.0));
  return bd_finish((1.0 - smoothstep(0.0, 0.9, d)) * (0.55 + 0.45 * pulse));
}")
    (stars . "fn mainImage(fragCoord: vec2<f32>) -> vec4<f32> {
  let g = fragCoord / (max(u.iResolution.z, 1.0) * 26.0) + vec2<f32>(bd_t() * 0.02, 0.0);
  let id = floor(g);
  let f = fract(g) - vec2<f32>(0.5);
  let r = bd_hash(id);
  let at = vec2<f32>(bd_hash(id + vec2<f32>(3.1, 1.7)), bd_hash(id + vec2<f32>(5.3, 8.1))) - vec2<f32>(0.5);
  let d = length(f - at * 0.6);
  let twinkle = 0.65 + 0.35 * sin(bd_t() * (0.4 + r) + r * 40.0);
  let size = 0.05 + 0.1 * r * r;
  let dot_ = (1.0 - smoothstep(size * 0.4, size * 1.6, d)) * step(0.45, r) * twinkle;
  return bd_finish(dot_ * 0.9);
}")
    (scan . "fn mainImage(fragCoord: vec2<f32>) -> vec4<f32> {
  let res = u.iResolution.xy;
  let y = fragCoord.y / max(u.iResolution.z, 1.0);
  let lines = 0.5 + 0.5 * sin(y * 1.1);
  let beam = smoothstep(0.22, 0.0, abs(fract(fragCoord.y / res.y - bd_t() * 0.12) - 0.5) - 0.28);
  return bd_finish(0.3 * lines + 0.7 * beam * 0.6);
}"))
  "The fragment shaders by name, each a `mainImage' over the common helpers.")

(defconst widgetry-backdrop-names (mapcar #'car widgetry-backdrop--wgsl)
  "The names of the backdrops.")

(defconst widgetry-backdrop-fps 15
  "The frame rate of a backdrop: low, as each makes a full render.")

(defun widgetry-backdrop-available-p ()
  "Non-nil when this Emacs draws the face attribute `:backdrop' (Neomacs)."
  (featurep 'neomacs-backdrop))

(defun widgetry-backdrop-for-state (&optional state)
  "The name of the backdrop of STATE.
doing, done (ok), attention (warn), error (bad), idle (dim); else aurora."
  (pcase state
    ('doing 'grid)
    ((or 'done 'ok) 'calm)
    ((or 'attention 'warn) 'glow)
    ((or 'error 'bad) 'scan)
    ((or 'idle 'dim) 'stars)
    (_ 'aurora)))

(defun widgetry-backdrop-source (name)
  "The full WGSL source of backdrop NAME, nil when there is none."
  (when-let* ((body (alist-get name widgetry-backdrop--wgsl)))
    (concat widgetry-backdrop--wgsl-common body)))

(defvar widgetry-backdrop--specs (make-hash-table :test #'equal)
  "The `:backdrop' specs made so far, by (NAME RGB).")

(defun widgetry-backdrop-spec (name colour &optional group)
  "The `:backdrop' value of backdrop NAME toned by COLOUR, a colour string.
Nil unless `neomacs-backdrop' is available.  GROUP, a key, makes the rows
of one card one surface."
  (when (and (widgetry-backdrop-available-p) (alist-get name widgetry-backdrop--wgsl))
    (let* ((rgb (or (color-values colour) '(34952 34952 34952)))
           (key (list name rgb))
           (base (or (gethash key widgetry-backdrop--specs)
                     (puthash key
                              `(:shader ,(widgetry-backdrop-source name)
                                :uniforms ((c . ,(vconcat (mapcar (lambda (v) (expt (/ v 65535.0) 2.2))
                                                                  rgb)
                                                          [1.0]))
                                           (p . [1.0 1.0 0.0 0.0]))
                                :extent span
                                :fps ,widgetry-backdrop-fps)
                              widgetry-backdrop--specs))))
      ;; a group key is new per drawn card: only the small plist is made again
      (if group `(,@base :group ,group) base))))

(provide 'widgetry-backdrop)
;;; widgetry-backdrop.el ends here
