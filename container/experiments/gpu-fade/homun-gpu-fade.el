;;; homun-gpu-fade.el --- Lab: GPU token fade-in and glowing caret for the stream -*- lexical-binding: t -*-

;; An experiment, off until `homun-gpu-fade-mode' is turned on.  On Neomacs, text the stream
;; adds to the transcript comes in through a frame post-shader (`neomacs-frame-shader') instead
;; of Elisp overlays: Elisp computes the pixel rectangle of each visual line of the new text
;; once, hands the rectangles and their birth times to the shader as uniforms, and the GPU blends
;; the pixels inside a young rectangle toward the window background by age (smoothstep over
;; `homun-gpu-fade-seconds').  No timer runs while a chunk fades: the shader reads its own
;; `iTime'.  A soft caret glow pulses at the end of the streaming text, in the same shader.
;; `homun-gpu-fade-ink' adds a glow that brightens fresh text toward the speaker colour once it
;; has faded in, and cools over `homun-gpu-fade-ink-seconds'.
;;
;; The frame shader has 8 `vec4' user slots, so the limit is 7 rectangles (one visual line each,
;; newest kept) and one slot of globals: [line-height caret-x caret-y 0].  A rectangle is
;; [x y width birth], frame-relative pixels, height the line height.  Births are seconds since
;; the shader was installed, which is `iTime''s zero.
;;
;; The shader is installed with the first chunk of a stream and removed when nothing is young and
;; no stream is writing, so it costs nothing at rest.  While `homun-gpu-fade-mode' is on, the
;; Elisp overlay fade (`claude-transcript--fade-p') is off.  Scroll and resize recompute the
;; rectangles through one hook, `homun-gpu-fade--refresh'.
;;
;; Load it, then turn it on:
;;   (load "<homun>/container/experiments/gpu-fade/homun-gpu-fade.el")
;;   M-x homun-gpu-fade-mode

;;; Code:

(require 'cl-lib)
(require 'subr-x)

(declare-function neomacs-frame-shader "neomacs-shaders")
(declare-function neomacs-frame-shader-set-uniform "neomacs-shaders")
(declare-function neomoon-view-region "neomoon-view")
(defvar claude-transcript-stream--state)
(defvar homun-gpu-fade-mode)

(defgroup homun-gpu-fade nil "GPU fade-in of streaming text." :group 'applications)

(defcustom homun-gpu-fade-seconds 0.3 "How long new text takes to fade in." :type 'number)
(defcustom homun-gpu-fade-ink nil
  "Non-nil: fresh text glows toward the speaker colour, then cools."
  :type 'boolean)
(defcustom homun-gpu-fade-ink-seconds 1.0 "How long the ink glow takes to cool." :type 'number)
(defcustom homun-gpu-fade-caret-linger 1.5
  "Seconds without new text after which the caret goes out."
  :type 'number)

(defconst homun-gpu-fade-limit 7
  "Rectangles the shader takes: 8 `vec4' slots, one of them the globals.")

(defvar homun-gpu-fade--chunks nil
  "Live chunks, newest first: (BEG END BIRTH), offsets from the stream start.")
(defvar homun-gpu-fade--epoch nil "Clock when the shader was installed; nil when off.")
(defvar homun-gpu-fade--last-chunk nil "Clock reading of the newest chunk.")
(defvar homun-gpu-fade--seen 0 "Length of the stream text last shown.")
(defvar homun-gpu-fade--sent nil "The uniform values last pushed.")
(defvar homun-gpu-fade--timer nil)
(defvar homun-gpu-fade--pushes 0 "Uniform pushes so far: the Elisp work (tests).")
(defvar homun-gpu-fade--clock #'float-time "Function giving seconds; tests set it.")

(defun homun-gpu-fade--now () (funcall homun-gpu-fade--clock))

(defun homun-gpu-fade--available-p ()
  (and (display-graphic-p) (fboundp 'neomacs-frame-shader) (fboundp 'neomacs-frame-shader-set-uniform)))

;;;; Shader

(defun homun-gpu-fade--rgb (colour fallback)
  "COLOUR as a WGSL vec3 literal, FALLBACK when it is not a colour."
  (let ((rgb (or (and (stringp colour) (ignore-errors (color-name-to-rgb colour)))
                 (ignore-errors (color-name-to-rgb fallback))
                 '(0.0 0.0 0.0))))
    (format "vec3<f32>(%.4f, %.4f, %.4f)" (nth 0 rgb) (nth 1 rgb) (nth 2 rgb))))

(defun homun-gpu-fade--source ()
  "The WGSL source, with the current colours and times compiled in."
  (let ((fade (max homun-gpu-fade-seconds 0.01))
        (ink (if homun-gpu-fade-ink (max homun-gpu-fade-ink-seconds 0.01) 0.0))
        (bg (homun-gpu-fade--rgb (ignore-errors (face-background 'default nil t)) "#000000"))
        (speaker (homun-gpu-fade--rgb (ignore-errors (face-foreground 'claude-transcript-claude-name nil t))
                                      "#d97757")))
    (concat
     (format "const FADE: f32 = %.4f;\nconst INK: f32 = %.4f;\nconst BG: vec3<f32> = %s;\nconst SPEAKER: vec3<f32> = %s;\n"
             fade ink bg speaker)
     "
struct Young { fade: f32, ink: f32 };
fn young(p: vec2<f32>, r: vec4<f32>, lh: f32, t: f32) -> Young {
    var y = Young(0.0, 0.0);
    if (r.z <= 0.0 || p.x < r.x || p.x >= r.x + r.z || p.y < r.y || p.y >= r.y + lh) { return y; }
    let age = t - r.w;
    y.fade = 1.0 - smoothstep(0.0, FADE, age);
    if (INK > 0.0) {
        y.ink = smoothstep(FADE * 0.6, FADE, age) * (1.0 - smoothstep(FADE, FADE + INK, age));
    }
    return y;
}
fn mainImage(fragCoord: vec2<f32>) -> vec4<f32> {
    let res = u.iResolution.xy;
    let uv = vec2<f32>(fragCoord.x, res.y - fragCoord.y) / res;
    var col = textureSample(iChannel0, iChannel0Sampler, uv).rgb;
    let p = vec2<f32>(fragCoord.x, res.y - fragCoord.y) / max(u.iResolution.z, 1.0);
    let g = u_g();
    let t = u.iTime;
    var fade = 0.0;
    var ink = 0.0;
    var y = young(p, u_r0(), g.x, t); fade = max(fade, y.fade); ink = max(ink, y.ink);
    y = young(p, u_r1(), g.x, t); fade = max(fade, y.fade); ink = max(ink, y.ink);
    y = young(p, u_r2(), g.x, t); fade = max(fade, y.fade); ink = max(ink, y.ink);
    y = young(p, u_r3(), g.x, t); fade = max(fade, y.fade); ink = max(ink, y.ink);
    y = young(p, u_r4(), g.x, t); fade = max(fade, y.fade); ink = max(ink, y.ink);
    y = young(p, u_r5(), g.x, t); fade = max(fade, y.fade); ink = max(ink, y.ink);
    y = young(p, u_r6(), g.x, t); fade = max(fade, y.fade); ink = max(ink, y.ink);
    let text = clamp(length(col - BG) * 2.0, 0.0, 1.0);
    col = mix(col, SPEAKER, 0.45 * ink * text);
    col = mix(col, BG, fade);
    if (g.y >= 0.0) {
        let d = distance(p, vec2<f32>(g.y, g.z + g.x * 0.5));
        let pulse = 0.5 + 0.5 * sin(t * 4.0);
        col = mix(col, SPEAKER, exp(-(d * d) / (g.x * g.x * 0.35)) * (0.3 + 0.4 * pulse));
    }
    return vec4<f32>(col, 1.0);
}
")))

(defun homun-gpu-fade--uniforms ()
  "The initial uniform alist: globals and the empty rectangles."
  (cons (cons 'g (vector 0.0 -1.0 0.0 0.0))
        (cl-loop for i below homun-gpu-fade-limit
                 collect (cons (intern (format "r%d" i)) (vector 0.0 0.0 0.0 0.0)))))

(defun homun-gpu-fade--install ()
  "Install the shader unless it is on; its clock starts now."
  (unless homun-gpu-fade--epoch
    (setq homun-gpu-fade--epoch (homun-gpu-fade--now) homun-gpu-fade--sent nil)
    (condition-case err
        (neomacs-frame-shader (homun-gpu-fade--source) nil (homun-gpu-fade--uniforms))
      (error (setq homun-gpu-fade--epoch nil)
             (message "homun-gpu-fade: %s" (error-message-string err))))))

(defun homun-gpu-fade--uninstall ()
  (when homun-gpu-fade--epoch
    (setq homun-gpu-fade--epoch nil homun-gpu-fade--sent nil)
    (ignore-errors (neomacs-frame-shader nil))))

;;;; Rectangles

(defun homun-gpu-fade--rects (beg end &optional window)
  "Frame-relative rectangles (X Y WIDTH) of BEG to END, one per visual line.
Lines that are not on screen in WINDOW are left out."
  (when-let* ((window (or window (get-buffer-window (current-buffer) t)))
              (edges (window-body-pixel-edges window)))
    (let ((pos beg) rects)
      (while (< pos end)
        (let* ((next (save-excursion (goto-char pos) (vertical-motion 1 window) (point)))
               (stop (if (<= next pos) end (min next end)))
               (from (posn-at-point pos window))
               (to (posn-at-point (if (< stop next) stop (max pos (1- stop))) window)))
          (when (and from to (posn-x-y from) (posn-x-y to) (<= 0 (cdr (posn-x-y from))))
            (let ((x0 (car (posn-x-y from))) (x1 (car (posn-x-y to))))
              (when (> x1 x0)
                (push (list (+ (nth 0 edges) x0) (+ (nth 1 edges) (cdr (posn-x-y from))) (- x1 x0))
                      rects))))
          (setq pos (if (<= next pos) end next))))
      (nreverse rects))))

(defun homun-gpu-fade--lifetime ()
  (+ homun-gpu-fade-seconds (if homun-gpu-fade-ink homun-gpu-fade-ink-seconds 0.0) 0.05))

(defun homun-gpu-fade--drop ()
  "Forget the chunks that finished."
  (let ((now (homun-gpu-fade--now)))
    (setq homun-gpu-fade--chunks
          (cl-remove-if (lambda (c) (> (- now (nth 2 c)) (homun-gpu-fade--lifetime)))
                        homun-gpu-fade--chunks))))

(defun homun-gpu-fade--caret-p ()
  (and homun-gpu-fade--last-chunk
       (eq (bound-and-true-p claude-transcript-stream--state) 'streaming)
       (< (- (homun-gpu-fade--now) homun-gpu-fade--last-chunk) homun-gpu-fade-caret-linger)))

(defun homun-gpu-fade--values ()
  "The uniform values for the live chunks: an alist (NAME . VECTOR)."
  (let* ((region (neomoon-view-region 'stream))
         (base (car region))
         (rects nil) (caret nil))
    (when base
      (dolist (chunk homun-gpu-fade--chunks)
        (dolist (r (homun-gpu-fade--rects (+ base (nth 0 chunk))
                                          (min (cdr region) (+ base (nth 1 chunk)))))
          (setq rects (append rects (list (vector (nth 0 r) (nth 1 r) (float (nth 2 r))
                                                  (- (nth 2 chunk) homun-gpu-fade--epoch)))))))
      (setq rects (cl-subseq rects 0 (min (length rects) homun-gpu-fade-limit)))
      (when (homun-gpu-fade--caret-p)
        (when-let* ((tail (save-excursion (goto-char (cdr region)) (skip-chars-backward "\n" base) (point)))
                    (last (car (last (homun-gpu-fade--rects
                                      (max base (save-excursion (goto-char tail) (line-beginning-position)))
                                      tail)))))
          (setq caret (list (+ (nth 0 last) (nth 2 last)) (nth 1 last))))))
    `((g . ,(vector (float (frame-char-height)) (float (or (nth 0 caret) -1))
                    (float (or (nth 1 caret) 0)) 0.0))
      ,@(cl-loop for i below homun-gpu-fade-limit
                 collect (cons (intern (format "r%d" i))
                               (or (nth i rects) (vector 0.0 0.0 0.0 0.0)))))))

(defun homun-gpu-fade--push ()
  "Send the rectangles to the shader; only the slots that changed."
  (when homun-gpu-fade--epoch
    (let ((values (homun-gpu-fade--values)) (n 0))
      (dolist (entry values)
        (unless (equal entry (assq (car entry) homun-gpu-fade--sent))
          (cl-incf n)
          (ignore-errors (neomacs-frame-shader-set-uniform (car entry) (cdr entry)))))
      (when (> n 0) (cl-incf homun-gpu-fade--pushes))
      (setq homun-gpu-fade--sent values))))

;;;; Life cycle

(defun homun-gpu-fade--settle ()
  "Drop finished chunks; shader off when nothing is young and no caret glows."
  (setq homun-gpu-fade--timer nil)
  (homun-gpu-fade--drop)
  (if (or homun-gpu-fade--chunks (homun-gpu-fade--caret-p))
      (progn (homun-gpu-fade--push) (homun-gpu-fade--arm))
    (homun-gpu-fade--uninstall)))

(defun homun-gpu-fade--arm ()
  (unless homun-gpu-fade--timer
    (setq homun-gpu-fade--timer (run-at-time 0.5 nil #'homun-gpu-fade--settle))))

(defun homun-gpu-fade-chunk (beg end)
  "Fade in the stream text from offset BEG to END of its region."
  (when (and homun-gpu-fade-mode (homun-gpu-fade--available-p) (< beg end))
    (homun-gpu-fade--install)
    (when homun-gpu-fade--epoch
      (homun-gpu-fade--drop)
      (setq homun-gpu-fade--last-chunk (homun-gpu-fade--now))
      (push (list beg end homun-gpu-fade--last-chunk) homun-gpu-fade--chunks)
      (setq homun-gpu-fade--chunks
            (cl-subseq homun-gpu-fade--chunks 0 (min (length homun-gpu-fade--chunks)
                                                     homun-gpu-fade-limit)))
      (homun-gpu-fade--push)
      (homun-gpu-fade--arm))))

(defun homun-gpu-fade--refresh (&rest _)
  "Recompute the rectangles after a scroll or a resize: the one hook of both."
  (when (and homun-gpu-fade--epoch homun-gpu-fade--chunks)
    (homun-gpu-fade--push)))

(defun homun-gpu-fade--after-redraw (&rest _)
  "After the stream redrew: the text it gained since last time is a new chunk."
  (when-let* ((region (ignore-errors (neomoon-view-region 'stream))))
    (let ((len (- (cdr region) (car region))))
      (if (not (eq (bound-and-true-p claude-transcript-stream--state) 'streaming))
          (setq homun-gpu-fade--seen 0)
        (when (> len homun-gpu-fade--seen)
          (homun-gpu-fade-chunk homun-gpu-fade--seen len))
        (setq homun-gpu-fade--seen len)))))

(defun homun-gpu-fade--no-overlay-fade (&rest _) nil)

;;;###autoload
(define-minor-mode homun-gpu-fade-mode
  "Fade streaming text in on the GPU, with a glowing caret.
The Elisp overlay fade is off while it is on."
  :global t :group 'homun-gpu-fade
  (if homun-gpu-fade-mode
      (progn
        (advice-add 'claude-transcript--fade-p :override #'homun-gpu-fade--no-overlay-fade)
        (advice-add 'claude-transcript-stream--redraw :after #'homun-gpu-fade--after-redraw)
        (add-hook 'window-scroll-functions #'homun-gpu-fade--refresh)
        (add-hook 'window-size-change-functions #'homun-gpu-fade--refresh))
    (advice-remove 'claude-transcript--fade-p #'homun-gpu-fade--no-overlay-fade)
    (advice-remove 'claude-transcript-stream--redraw #'homun-gpu-fade--after-redraw)
    (remove-hook 'window-scroll-functions #'homun-gpu-fade--refresh)
    (remove-hook 'window-size-change-functions #'homun-gpu-fade--refresh)
    (when homun-gpu-fade--timer (cancel-timer homun-gpu-fade--timer) (setq homun-gpu-fade--timer nil))
    (setq homun-gpu-fade--chunks nil homun-gpu-fade--last-chunk nil homun-gpu-fade--seen 0)
    (homun-gpu-fade--uninstall)))

(provide 'homun-gpu-fade)
;;; homun-gpu-fade.el ends here
