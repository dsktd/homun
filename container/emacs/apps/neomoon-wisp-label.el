;;; neomoon-wisp-label.el --- A wisp's voice: a pixel-font label drawn by the frame shader -*- lexical-binding: t -*-
;; SPDX-License-Identifier: Unlicense

;; Serves MISSION principles 7 (agents present), 8 (GPU first), 9 (light at rest), 12 (calm).
;;
;; Right-click a wisp and a label (who, doing what: two short lines) fades in next to it, holds,
;; and fades out, all on the shader's clock (iTime).  The shader owns the font (a 5x7 bitmap as
;; WGSL constants) and the placement (it follows the wisp's slot), so Elisp writes three vec4
;; uniforms when the label starts or ends and nothing in between: no timer, no redraw.
;;
;; The click rule (`neomoon-wisp-label-click'): a right-click on a wisp that has no label showing
;; shows its label; a right-click on a wisp whose label is showing (before it has faded) ends the
;; label and opens talk as before.  Hover stays the shader's outline.
;;
;; Uniforms (the `label' layer of `neomoon-gpu-fx', present only when Neomacs allows more than the
;; wisp layer's 8 vec4 slots; otherwise no label is drawn and a right-click talks at once):
;;   label0 = slot (-1 off), start, end (iTime seconds), longest line in characters
;;   label1, label2 = the two lines, 16 characters each, 4 characters per float of 6 bits each
;;   (24 bits: exact in a float).

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'neomoon-gpu-fx)
(require 'neomoon-wisp)

(declare-function neomoon-wisp-chat-persona "neomoon-wisp-chat")
(declare-function neomacs-frame-shader-set-uniform "neomacs-surface")

(defconst neomoon-wisp-label-hold 4.0 "Seconds a label stays, fades included.")
(defconst neomoon-wisp-label--width 16 "Characters of a line.")

;;;; The font

(defconst neomoon-wisp-label--font
  '((?\s 0 0 0 0 0 0 0)
    (?A #x0E #x11 #x11 #x1F #x11 #x11 #x11) (?B #x1E #x11 #x11 #x1E #x11 #x11 #x1E)
    (?C #x0E #x11 #x10 #x10 #x10 #x11 #x0E) (?D #x1E #x11 #x11 #x11 #x11 #x11 #x1E)
    (?E #x1F #x10 #x10 #x1E #x10 #x10 #x1F) (?F #x1F #x10 #x10 #x1E #x10 #x10 #x10)
    (?G #x0E #x11 #x10 #x17 #x11 #x11 #x0F) (?H #x11 #x11 #x11 #x1F #x11 #x11 #x11)
    (?I #x0E #x04 #x04 #x04 #x04 #x04 #x0E) (?J #x07 #x02 #x02 #x02 #x02 #x12 #x0C)
    (?K #x11 #x12 #x14 #x18 #x14 #x12 #x11) (?L #x10 #x10 #x10 #x10 #x10 #x10 #x1F)
    (?M #x11 #x1B #x15 #x15 #x11 #x11 #x11) (?N #x11 #x11 #x19 #x15 #x13 #x11 #x11)
    (?O #x0E #x11 #x11 #x11 #x11 #x11 #x0E) (?P #x1E #x11 #x11 #x1E #x10 #x10 #x10)
    (?Q #x0E #x11 #x11 #x11 #x15 #x12 #x0D) (?R #x1E #x11 #x11 #x1E #x14 #x12 #x11)
    (?S #x0F #x10 #x10 #x0E #x01 #x01 #x1E) (?T #x1F #x04 #x04 #x04 #x04 #x04 #x04)
    (?U #x11 #x11 #x11 #x11 #x11 #x11 #x0E) (?V #x11 #x11 #x11 #x11 #x11 #x0A #x04)
    (?W #x11 #x11 #x11 #x15 #x15 #x15 #x0A) (?X #x11 #x11 #x0A #x04 #x0A #x11 #x11)
    (?Y #x11 #x11 #x11 #x0A #x04 #x04 #x04) (?Z #x1F #x01 #x02 #x04 #x08 #x10 #x1F)
    (?0 #x0E #x11 #x13 #x15 #x19 #x11 #x0E) (?1 #x04 #x0C #x04 #x04 #x04 #x04 #x0E)
    (?2 #x0E #x11 #x01 #x02 #x04 #x08 #x1F) (?3 #x1F #x02 #x04 #x02 #x01 #x11 #x0E)
    (?4 #x02 #x06 #x0A #x12 #x1F #x02 #x02) (?5 #x1F #x10 #x1E #x01 #x01 #x11 #x0E)
    (?6 #x06 #x08 #x10 #x1E #x11 #x11 #x0E) (?7 #x1F #x01 #x02 #x04 #x08 #x08 #x08)
    (?8 #x0E #x11 #x11 #x0E #x11 #x11 #x0E) (?9 #x0E #x11 #x11 #x0F #x01 #x02 #x0C)
    (?. 0 0 0 0 0 #x0C #x0C) (?, 0 0 0 0 #x0C #x04 #x08) (?: 0 #x0C #x0C 0 #x0C #x0C 0)
    (?- 0 0 0 #x1F 0 0 0) (?_ 0 0 0 0 0 0 #x1F) (?' #x0C #x04 #x08 0 0 0 0)
    (?/ #x01 #x01 #x02 #x04 #x08 #x10 #x10) (?\( #x02 #x04 #x08 #x08 #x08 #x04 #x02)
    (?\) #x08 #x04 #x02 #x02 #x02 #x04 #x08) (?! #x04 #x04 #x04 #x04 #x04 0 #x04)
    (?? #x0E #x11 #x01 #x02 #x04 0 #x04) (?+ 0 #x04 #x04 #x1F #x04 #x04 0)
    (?# #x0A #x0A #x1F #x0A #x1F #x0A #x0A) (?* 0 #x04 #x15 #x0E #x15 #x04 0)
    (?= 0 0 #x1F 0 #x1F 0 0) (?% #x18 #x19 #x02 #x04 #x08 #x13 #x03))
  "Glyphs: the character, then its seven rows (5 bits, the left pixel is bit 4).
The position in the list is the 6-bit code the shader reads; 0 is the space.")

(defun neomoon-wisp-label--code (ch)
  "The 6-bit code of character CH (letters upcased), `?' for one the font lacks."
  (let ((ch (upcase ch)))
    (or (seq-position neomoon-wisp-label--font ch (lambda (g c) (eq (car g) c)))
        (seq-position neomoon-wisp-label--font ?? (lambda (g c) (eq (car g) c))))))

(defun neomoon-wisp-label--wgsl-font ()
  "The font as a WGSL const: rows 0-3 in x, rows 4-6 in y of each vec2<u32>."
  (format "const FONT = array<vec2<u32>, %d>(\n%s);\n"
          (length neomoon-wisp-label--font)
          (mapconcat
           (lambda (g)
             (let ((r (cdr g)))
               (format "  vec2<u32>(%du, %du)"
                       (+ (ash (nth 0 r) 15) (ash (nth 1 r) 10) (ash (nth 2 r) 5) (nth 3 r))
                       (+ (ash (nth 4 r) 10) (ash (nth 5 r) 5) (nth 6 r)))))
           neomoon-wisp-label--font ",\n")))

;;;; Packing

(defun neomoon-wisp-label--pack (string)
  "STRING (cut or padded to 16 characters) as a vector of four floats.
Each float holds four 6-bit codes, the first character in the low bits."
  (let* ((s (substring (string-pad (or string "") neomoon-wisp-label--width) 0 neomoon-wisp-label--width))
         (codes (mapcar #'neomoon-wisp-label--code s)))
    (apply #'vector
           (cl-loop for i below 4
                    collect (float (cl-loop for k below 4
                                            sum (ash (nth (+ (* i 4) k) codes) (* 6 k))))))))

(defun neomoon-wisp-label--short (text)
  "TEXT upcased and cut to a line; a cut ends in a full stop."
  (let ((s (upcase (string-trim (format "%s" text)))))
    (if (> (length s) neomoon-wisp-label--width)
        (concat (substring s 0 (1- neomoon-wisp-label--width)) ".")
      s)))

;;;; Words

(defconst neomoon-wisp-label--doing
  '((0 . "hopping") (1 . "wandering") (2 . "on a mission") (3 . "working") (4 . "working")
    (5 . "playing") (6 . "wandering") (7 . "springing"))
  "What a movement number says in one short phrase.")

(defun neomoon-wisp-label--lines (w)
  "The two lines of wisp W's label: who it is, what it is doing."
  (let* ((id (format "%s" (plist-get w :id)))
         (name (or (and (fboundp 'neomoon-wisp-chat-persona)
                        (ignore-errors (plist-get (neomoon-wisp-chat-persona id) :name)))
                   id))
         (recipe (plist-get (plist-get (plist-get w :persona) :recipe) :name)))
    (list (neomoon-wisp-label--short name)
          (neomoon-wisp-label--short
           (cond ((plist-get w :fade) "fading out")
                 ((plist-get w :ask) "waiting for you")
                 (recipe recipe)
                 (t (cdr (assq (or (plist-get w :mv) 0) neomoon-wisp-label--doing))))))))

;;;; The shader layer

(defconst neomoon-wisp-label--shader-body "
fn label_wanders(b: vec4<f32>) -> f32 {
  let mv = floor(b.w / 2097152.0) % 8.0;
  return select(0.0, 1.0, mv > 0.5 && (mv < 1.5 || (mv > 4.5 && mv < 6.5)));
}

// where slot i's wisp is drawn (logical px, without the small drift) and its packed colour word
fn label_wisp(i: f32) -> vec3<f32> {
  let q0 = slot_pos(u_a0(), u_b0(), 0.0);
  let q1 = slot_pos(u_a1(), u_b1(), 1.0);
  let q2 = slot_pos(u_a2(), u_b2(), 2.0);
  let q3 = slot_pos(u_a3(), u_b3(), 3.0);
  if (i < 0.5) { return vec3<f32>(q0.xy + push_from(q0, q1, q2, q3, 0.0) * label_wanders(u_b0()), u_b0().w); }
  if (i < 1.5) { return vec3<f32>(q1.xy + push_from(q1, q0, q2, q3, 0.0) * label_wanders(u_b1()), u_b1().w); }
  if (i < 2.5) { return vec3<f32>(q2.xy + push_from(q2, q0, q1, q3, 0.0) * label_wanders(u_b2()), u_b2().w); }
  return vec3<f32>(q3.xy + push_from(q3, q0, q1, q2, 0.0) * label_wanders(u_b3()), u_b3().w);
}

fn label_char(line: i32, k: i32) -> u32 {
  var t = u_label1();
  if (line == 1) { t = u_label2(); }
  var m = array<f32, 4>(1.0, 64.0, 4096.0, 262144.0);
  return u32(floor(t[k / 4] / m[k % 4]) % 64.0);
}

// 1.0 when the dot at column ix, row iy of the label's grid is lit (6 x 9 dots a character)
fn label_lit(ix: i32, iy: i32) -> f32 {
  if (ix < 0 || iy < 0) { return 0.0; }
  let line = iy / 9;
  let ry = iy % 9;
  let k = ix / 6;
  let gx = ix % 6;
  if (line > 1 || ry > 6 || k > 15 || gx > 4) { return 0.0; }
  let code = label_char(line, k);
  if (code == 0u) { return 0.0; }
  let g = FONT[code];
  var row = 0u;
  if (ry < 4) { row = (g.x >> u32(5 * (3 - ry))) & 31u; }
  else { row = (g.y >> u32(5 * (6 - ry))) & 31u; }
  return f32((row >> u32(4 - gx)) & 1u);
}

fn layer_label(p: vec2<f32>, base: vec4<f32>) -> vec4<f32> {
  let c = u_label0();
  let t = u.iTime;
  if (c.x < -0.5 || t < c.y || t > c.z) { return base; }
  let alpha = smoothstep(c.y, c.y + 0.3, t) * (1.0 - smoothstep(c.z - 0.7, c.z, t));
  let s = max(u.iResolution.z, 1.0);
  let px = round(s) + 1.0;            // 2 px a dot at 1x, 3 px at 2x
  let wp = label_wisp(c.x);
  let sz = vec2<f32>(c.w * 6.0, 16.0) * px;
  var o = vec2<f32>(wp.x * s + 22.0 * s, wp.y * s - 8.0 * px);
  if (o.x + sz.x > u.iResolution.x) { o.x = wp.x * s - 22.0 * s - sz.x; }
  o.y = clamp(o.y, 4.0, max(u.iResolution.y - sz.y - 4.0, 4.0));
  let q = (p - o) / px;
  if (q.x < -2.0 || q.y < -2.0 || q.x > c.w * 6.0 + 2.0 || q.y > 18.0) { return base; }
  let ix = i32(floor(q.x));
  let iy = i32(floor(q.y));
  var core = 0.0;
  var glow = 0.0;
  for (var dy = -1; dy <= 1; dy = dy + 1) {
    for (var dx = -1; dx <= 1; dx = dx + 1) {
      let lit = label_lit(ix + dx, iy + dy);
      if (lit > 0.5) {
        let d = length(q - vec2<f32>(f32(ix + dx) + 0.5, f32(iy + dy) + 0.5));
        core = max(core, 1.0 - smoothstep(0.38, 0.62, d));
        glow = glow + exp(-d * d / 1.4);
      }
    }
  }
  let w = wp.z;
  let rgb = pow(vec3<f32>(w % 64.0, floor(w / 64.0) % 64.0, floor(w / 4096.0) % 64.0) / 63.0, vec3<f32>(2.2));
  let ink = mix(rgb, vec3<f32>(1.0), 0.7);
  // a faint dark pool under the text keeps it legible on a light page
  let shade = clamp(glow * 0.25, 0.0, 0.35) * alpha;
  let lit_rgb = base.rgb * (1.0 - shade) + ink * (core + 0.35 * glow) * alpha;
  return vec4<f32>(lit_rgb, base.a);
}
")

(defun neomoon-wisp-label--shader ()
  "The label layer's WGSL: the font constants, then the layer."
  (concat (neomoon-wisp-label--wgsl-font) neomoon-wisp-label--shader-body))

(defun neomoon-wisp-label-define ()
  "Register the label layer with `neomoon-gpu-fx'; the wisp brings it if allowed."
  (neomoon-gpu-fx-define
   'label (neomoon-wisp-label--shader)
   (list (cons 'label0 [-1 0 0 0]) (cons 'label1 [0 0 0 0]) (cons 'label2 [0 0 0 0]))))

(defun neomoon-wisp-label-available-p ()
  "Non-nil when the installed shader has the label layer."
  (and neomoon-wisp--origin (neomoon-gpu-fx-included-p 'label)))

;;;; Showing

(defvar neomoon-wisp-label--state nil
  "The label in the shader: (ID . END) with END on the shader's clock, or nil.")

(defun neomoon-wisp-label--write (name value)
  "Write uniform NAME; report once per failure, never end the wisps for it."
  (condition-case err (neomacs-frame-shader-set-uniform name value)
    (error (display-warning 'neomoon-wisp-label (format "Label uniform %s failed: %S" name err)))))

(defun neomoon-wisp-label-showing-p (id)
  "Non-nil while wisp ID's label is on the shader's clock before its end."
  (and neomoon-wisp-label--state (equal (car neomoon-wisp-label--state) id)
       (< (neomoon-wisp--now) (cdr neomoon-wisp-label--state))))

(defun neomoon-wisp-label-show (id)
  "Start the label of wisp ID; non-nil when the shader can draw it."
  (when-let* (((neomoon-wisp-label-available-p))
              (w (neomoon-wisp--find id))
              (slot (plist-get w :slot))
              (lines (neomoon-wisp-label--lines w)))
    (let* ((t0 (neomoon-wisp--now)) (t1 (+ t0 neomoon-wisp-label-hold)))
      (neomoon-wisp-label--write 'label1 (neomoon-wisp-label--pack (car lines)))
      (neomoon-wisp-label--write 'label2 (neomoon-wisp-label--pack (cadr lines)))
      (neomoon-wisp-label--write 'label0 (vector slot t0 t1 (apply #'max 1 (mapcar #'length lines))))
      (setq neomoon-wisp-label--state (cons id t1))
      t)))

(defun neomoon-wisp-label-end ()
  "End the label now (one uniform write), if one is up."
  (when neomoon-wisp-label--state
    (setq neomoon-wisp-label--state nil)
    (neomoon-wisp-label--write 'label0 [-1 0 0 0])))

(defun neomoon-wisp-label-click (id)
  "The right-click rule: non-nil when the click only showed ID's label.
A click on a wisp whose label is showing ends it and returns nil, so talk opens."
  (cond ((neomoon-wisp-label-showing-p id) (neomoon-wisp-label-end) nil)
        (t (neomoon-wisp-label-show id))))

(defun neomoon-wisp-label--reset (&rest _)
  "The shader was reinstalled: its clock restarted and the label is gone."
  (setq neomoon-wisp-label--state nil))

(add-hook 'neomoon-gpu-fx-install-hook #'neomoon-wisp-label--reset)
(add-hook 'neomoon-wisp-click-functions #'neomoon-wisp-label-click)
(neomoon-wisp-label-define)

(provide 'neomoon-wisp-label)
;;; neomoon-wisp-label.el ends here
