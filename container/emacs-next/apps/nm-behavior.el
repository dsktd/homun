;;; nm-behavior.el --- SPC t v: how the wisps and the frame behave -*- lexical-binding: t -*-

;; The old tree's `neomoon-behavior', ported: one transient with Vibe,
;; whimsy, reduced motion, the wisps, the behaviour agent and its rate, and
;; "calm everyone".  Each switch is a setting, changed through
;; `nm-settings-set', so it is kept across a restart and the settings page
;; shows it; `nm-reduced-motion' (nm-theme) is the one switch for motion.
;; Vibe is an `nm-fx' layer that dims every part of the frame but the main
;; and foot regions; the shader does the dimming, no Lisp runs while it is
;; on.  Its old mpd line and timeout are not ported (they polled).

;;; Code:

(require 'transient)
(require 'nm-state)
(require 'nm-fx)
(require 'nm-region)
(require 'nm-settings)
(require 'nm-apps)
(require 'nm-keys)
(require 'nm-wisp)
(require 'nm-wisp-persona)

(defcustom nm-vibe nil
  "Non-nil: Vibe, every region but main and foot dimmed."
  :type 'boolean :group 'nm)

(defcustom nm-vibe-dim 0.45
  "How bright a dimmed region stays under Vibe, 0 to 1."
  :type 'number :group 'nm)

;;; Vibe

(defun nm-behavior--rect (region)
  "REGION's window as a frame rect vector, or zeros."
  (if-let* ((win (nm-region-window region)))
      (let ((e (window-inside-pixel-edges win)))
        (vector (nth 0 e) (nth 1 e) (- (nth 2 e) (nth 0 e)) (- (nth 3 e) (nth 1 e))))
    [0 0 0 0]))

(defun nm-behavior--vibe-uniforms ()
  "The rects Vibe leaves bright and its dimming, or `:idle'."
  (if (not nm-vibe) :idle
    `((va . ,(nm-behavior--rect 'main)) (vb . ,(nm-behavior--rect 'foot))
      (vc . ,(vector (float nm-vibe-dim) 0 0 0)))))

(nm-deffx vibe
  :layer "
fn vibe_in(p: vec2<f32>, r: vec4<f32>, s: f32) -> bool {
  let q = p - r.xy * s;
  return q.x >= 0.0 && q.y >= 0.0 && q.x < r.z * s && q.y < r.w * s;
}

fn layer_vibe(p: vec2<f32>, base: vec4<f32>) -> vec4<f32> {
  let s = max(u.iResolution.z, 1.0);
  if (vibe_in(p, u_va(), s) || vibe_in(p, u_vb(), s)) { return base; }
  return vec4<f32>(base.rgb * u_vc().x, base.a);
}
"
  :uniforms #'nm-behavior--vibe-uniforms
  :reads '(("ui/regions")))

(defun nm-behavior--vibe-sync (&rest _)
  "Switch the Vibe layer to match `nm-vibe'."
  (if nm-vibe (progn (nm-fx-on 'vibe) (nm-fx-update 'vibe)) (nm-fx-off 'vibe)))

(defvar nm-behavior--sub nil "The subscription to the settings.")

(defun nm-behavior-start ()
  "Follow the settings and the frame's size for Vibe."
  (unless nm-behavior--sub
    (setq nm-behavior--sub (nm-subscribe '("ui/settings")#'nm-behavior--vibe-sync)))
  (add-hook 'window-size-change-functions #'nm-behavior--vibe-resize)
  (nm-behavior--vibe-sync))

(defun nm-behavior--vibe-resize (&optional _frame)
  "The frame changed size: move the bright rects."
  (when nm-vibe (nm-fx-update 'vibe)))

;;; Switches

(defun nm-behavior--flip (var)
  "Flip the boolean setting VAR."
  (nm-settings-set var (not (symbol-value var))))

(defun nm-behavior--mark (on) "ON as on or off." (if on "on" "off"))

(defun nm-behavior-vibe () "Vibe on or off." (interactive) (nm-behavior--flip 'nm-vibe))
(defun nm-behavior-whimsy () "Whimsy (wisp recipes) on or off." (interactive)
       (nm-behavior--flip 'nm-wisp-whimsy) (nm-wisp-refresh))
(defun nm-behavior-reduced-motion () "Reduced motion on or off." (interactive)
       (nm-behavior--flip 'nm-reduced-motion))
(defun nm-behavior-agent () "The behaviour agent on or off." (interactive)
       (nm-behavior--flip 'nm-wisp-persona-enabled))
(defun nm-behavior-wisps () "Wisps on or off." (interactive)
       (nm-wisp-mode (if nm-wisp-mode -1 1)))

(defun nm-behavior-rate (per-hour)
  "Ask the behaviour agent at most PER-HOUR times an hour."
  (interactive (list (read-number "Behaviour agent calls an hour: " nm-wisp-persona-per-hour)))
  (nm-settings-set 'nm-wisp-persona-per-hour (max 1 (round per-hour))))

(defun nm-behavior-calm ()
  "Stop every recipe a wisp runs, so each goes back to its usual ways."
  (interactive)
  (setq nm-wisp-persona--active nil)
  (nm-wisp-refresh)
  (message "Everyone is calm"))

(transient-define-prefix nm-behavior ()
  "How the wisps and the frame behave (SPC t v)."
  [["Wisps"
    ("w" (lambda () (format "Wisps: %s" (nm-behavior--mark nm-wisp-mode))) nm-behavior-wisps :transient t)
    ("a" (lambda () (format "Behaviour agent: %s" (nm-behavior--mark nm-wisp-persona-enabled)))
     nm-behavior-agent :transient t)
    ("r" (lambda () (format "  rate: %d an hour" nm-wisp-persona-per-hour)) nm-behavior-rate :transient t)
    ("c" "Calm everyone" nm-behavior-calm)]
   ["Mood"
    ("v" (lambda () (format "Vibe: %s" (nm-behavior--mark nm-vibe))) nm-behavior-vibe :transient t)
    ("y" (lambda () (format "Whimsy: %s" (nm-behavior--mark nm-wisp-whimsy))) nm-behavior-whimsy :transient t)
    ("m" (lambda () (format "Reduced motion: %s" (nm-behavior--mark nm-reduced-motion)))
     nm-behavior-reduced-motion :transient t)]])

(transient-append-suffix 'nm-keys-toggle-menu "f" '("v" "Behaviour" nm-behavior))

(defvar nm-start-hook)
(nm-app nm-behavior
  :fx (vibe)
  :commands ((nm-behavior "v" "view"))
  :points ((nm-start-hook . nm-behavior-start)))

(provide 'nm-behavior)
;;; nm-behavior.el ends here
