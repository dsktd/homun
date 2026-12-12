;;; nm-fx.el --- The one owner of GPU drawing: frame-shader layers and marks -*- lexical-binding: t -*-

;; Motion and non-text visuals are shader layers on the GPU clock, never Lisp
;; timers (P8, P9).  An effect is one layer of Neomacs' single full-frame
;; shader:
;;
;;   (nm-deffx NAME :layer WGSL :uniforms FN :reads PATHS)
;;
;; WGSL defines `fn layer_NAME(p, base)' and reads its uniforms as `u_x()'.
;; FN returns every uniform of the layer as an alist (NAME . [x y z w]), or
;; `:idle' when nothing is lit; times in it go through `nm-fx-time'.  Uniforms
;; are written when a path of PATHS changes (or `nm-fx-update' is called), and
;; only those whose value changed.  The shader is installed while an effect is
;; on and removed after the last, so an idle frame has no shader.  GNU Emacs,
;; no GPU, or a refused shader: nothing is drawn and the text stands alone.
;;
;; Marks are the effect `marks': small rects of the frame that glow, pulse,
;; blink as a caret, breathe as an LED or turn as a spinner, placed on a node
;; of a view.  A binding (`nm-fx-bind') says which marks a view's state wants;
;; it runs once per flush for the views on screen.  A mark that ends frees its
;; slot through one `nm-defer' job, armed only while a mark is ending.  This
;; and `nm-region' are the only modules that call window functions.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'nm-sched)
(require 'nm-state)
(require 'nm-theme)
(require 'nm-view)
(require 'nm-transcript)

(declare-function nm-heal-report "nm-heal")
(declare-function neomacs-frame-shader "neomacs-surface")
(declare-function neomacs-frame-shader-set-uniform "neomacs-surface")
(declare-function neomacs-frame-shader-set-uniforms "neomacs-surface")

(defvar nm-fx--defs nil "The effects, bottom layer first: (NAME . plist of :layer :uniforms :reads).")
(defvar nm-fx--on nil "The names of the effects that are on.")
(defvar nm-fx--subs nil "The subscriptions of the effects that are on: (NAME . SUBS).")
(defvar nm-fx--origin nil "`float-time' of the shader's install, or nil without a shader.")
(defvar nm-fx--sent (make-hash-table :test #'eq) "The last value written to each uniform.")
(defvar nm-fx--refused nil "Effects the renderer refused; they stay off until `nm-fx-retry'.")

(defun nm-fx-available-p ()
  "Non-nil where a frame shader can be drawn."
  (and (fboundp 'neomacs-frame-shader) (seq-some #'display-graphic-p (frame-list)) t))

(defun nm-fx-time (wall)
  "The shader's clock at WALL, a `float-time'; 0 without a shader."
  (if nm-fx--origin (- wall nm-fx--origin) 0.0))

(defmacro nm-deffx (name &rest props)
  "Define the effect NAME; PROPS are :layer, :uniforms and :reads."
  (declare (indent 1))
  `(setf (alist-get ',name nm-fx--defs) (list ,@props)))

(defun nm-fx--prop (name prop) (plist-get (alist-get name nm-fx--defs) prop))

(defun nm-fx--reset ()
  "Forget the shader after it went away."
  (setq nm-fx--origin nil)
  (clrhash nm-fx--sent))

(defun nm-fx--write (alist)
  "Write the uniforms of ALIST that differ from what the shader has."
  (let ((changed (seq-remove (lambda (u) (equal (cdr u) (gethash (car u) nm-fx--sent)))
                             alist)))
    (when changed
      (if (fboundp 'neomacs-frame-shader-set-uniforms)
          (neomacs-frame-shader-set-uniforms changed)
        (pcase-dolist (`(,name . ,value) changed)
          (neomacs-frame-shader-set-uniform name value)))
      (pcase-dolist (`(,name . ,value) changed)
        (puthash name value nm-fx--sent)))))

(defun nm-fx--compose ()
  "The shader source and uniform inits of the effects that are on."
  (let ((names (seq-filter (lambda (n) (memq n nm-fx--on)) (mapcar #'car nm-fx--defs))))
    (cons (concat (mapconcat (lambda (n) (nm-fx--prop n :layer)) names "\n")
                  "\nfn mainImage(fragCoord: vec2<f32>) -> vec4<f32> {
  let res = u.iResolution.xy;
  let p = vec2<f32>(fragCoord.x, res.y - fragCoord.y);
  var c = textureSample(iChannel0, iChannel0Sampler, p / res);\n"
                  (mapconcat (lambda (n) (format "  c = layer_%s(p, c);\n" n)) names "")
                  "  return c;\n}\n")
          (mapcan (lambda (n) (let ((u (funcall (nm-fx--prop n :uniforms))))
                                (and (consp u) (copy-sequence u))))
                  names))))

(defun nm-fx--refit ()
  "Install the shader of the effects that are on, or remove it when none is."
  (condition-case err
      (if (null nm-fx--on)
          (when nm-fx--origin (neomacs-frame-shader nil) (nm-fx--reset))
        (let* ((src (nm-fx--compose))
               (epoch (neomacs-frame-shader (car src) nil (cdr src))))
          (nm-fx--reset)
          (setq nm-fx--origin (if (floatp epoch) epoch (float-time)))
          (mapc #'nm-fx-update nm-fx--on)))
    (error (nm-fx--refuse (format "the shader was refused, effects are off: %s"
                                  (error-message-string err))))))

(defun nm-fx--refuse (text)
  "Turn every effect off for the session and log TEXT once, without a window."
  (let ((first (null nm-fx--refused)))
    (setq nm-fx--refused (cl-union (mapcar #'car nm-fx--defs) nm-fx--refused))
    (mapc #'nm-fx-off (copy-sequence nm-fx--on))
    (nm-fx--reset)
    (when first
      (message "nm-fx: %s" text)
      (when (fboundp 'nm-heal-report) (nm-heal-report 'warning 'nm-fx text)))))

(defun nm-fx-on (name)
  "Switch the effect NAME on (installing the shader); non-nil when drawn."
  (cond ((memq name nm-fx--on) t)
        ((or (memq name nm-fx--refused) (not (nm-fx-available-p))) nil)
        (t (push name nm-fx--on)
           (push (cons name (mapcar (lambda (p) (nm-subscribe p (lambda (_) (nm-fx-update name))))
                                    (nm-fx--prop name :reads)))
                 nm-fx--subs)
           (nm-fx--refit)
           (and (memq name nm-fx--on) t))))

(defun nm-fx-off (name)
  "Switch the effect NAME off; the shader goes with the last."
  (when (memq name nm-fx--on)
    (setq nm-fx--on (delq name nm-fx--on))
    (mapc #'nm-unsubscribe (cdr (assq name nm-fx--subs)))
    (setq nm-fx--subs (assq-delete-all name nm-fx--subs))
    (unless (memq name nm-fx--refused) (nm-fx--refit))))

(defun nm-fx-retry ()
  "Allow the refused effects again."
  (setq nm-fx--refused nil))

(defun nm-fx-update (name)
  "Write the uniforms of the effect NAME that changed; off when it is `:idle'."
  (when (memq name nm-fx--on)
    (let ((u (funcall (nm-fx--prop name :uniforms))))
      (if (eq u :idle) (nm-fx-off name)
        (condition-case err (nm-fx--write u)
          (error (nm-fx--refuse (format "%s lost the shader: %s" name (error-message-string err)))))))))

;;; Marks

(defconst nm-fx-slots 6 "Marks at a time.")
(defconst nm-fx--kinds '(glow pulse caret led spin) "Mark kinds; the shader's kind is the position plus one.")
(defconst nm-fx--rest 0.6 "Seconds after its end that a one-shot mark stays in its slot.")
(defvar nm-fx--marks nil "The marks, each (KEY . plist of :kind :spot :rgb :strength :start :end :rect).")
(defvar nm-fx--binds nil "The bindings: (VIEW . FUNCTION).")
(defvar nm-fx--asked (make-hash-table :test #'equal) "Open permission asks last seen, by role.")

(defconst nm-fx--marks-wgsl "
fn mark(p: vec2<f32>, s: f32, a: vec4<f32>, b: vec4<f32>, base: vec4<f32>) -> vec4<f32> {
  let kind = floor(b.z / 262144.0);
  let code = b.z - kind * 262144.0;
  let rgb = vec3<f32>(code % 64.0, floor(code / 64.0) % 64.0, floor(code / 4096.0)) / 63.0;
  let q = p - a.xy * s;
  let size = a.zw * s;
  if (kind < 0.5 || min(size.x, size.y) <= 0.0 || q.x < 0.0 || q.y < 0.0 || q.x > size.x || q.y > size.y) { return base; }
  let t = u.iTime - b.x;
  let x = t / max(b.y - b.x, 0.001);
  let r = min(size.x, size.y) * 0.5;
  let c = q - size * 0.5;
  var k = 0.0;
  if (kind < 1.5) { k = select(0.0, (1.0 - x) * (1.0 - x), x >= 0.0 && x < 1.0); }
  else if (kind < 2.5) { k = select(0.0, (1.0 - x) * min(1.0, x / 0.12), x >= 0.0 && x < 1.0); }
  else if (kind < 3.5) { k = select(0.0, 0.6 + 0.4 * sin(t * 5.0), q.x < 3.0 * s); }
  else if (kind < 4.5) { k = (1.0 - smoothstep(0.55, 0.8, length(c) / r)) * (0.7 + 0.3 * sin(t * 3.0)); }
  else {
    let d = length(c) / r;
    let tail = 1.0 - fract(atan2(c.y, c.x) / 6.28318 - t * 0.9);
    k = smoothstep(0.5, 0.6, d) * (1.0 - smoothstep(0.8, 0.9, d)) * tail * tail;
  }
  return vec4<f32>(mix(base.rgb, rgb, clamp(k * b.w, 0.0, 1.0)), base.a);
}

fn layer_marks(p: vec2<f32>, base: vec4<f32>) -> vec4<f32> {
  let s = max(u.iResolution.z, 1.0);
  var c = base;\n")

(defun nm-fx--pack (kind rgb)
  "KIND (a symbol) and RGB (three floats) as one integer float.
Three 6-bit channels, then the kind."
  (float (+ (cl-loop for ch below 3 for scale = 1 then (* scale 64)
                     sum (* scale (round (* 63 (max 0.0 (min 1.0 (aref rgb ch)))))))
            (* 262144 (1+ (cl-position kind nm-fx--kinds))))))

(defun nm-fx-rgb (color)
  "COLOR, a name or a palette role, as a vector of three floats.
What is neither a role nor a colour is dim: this runs in process filters."
  (apply #'vector (or (color-name-to-rgb (or (nm-theme-color color) (and (stringp color) color)))
                      (color-name-to-rgb (nm-theme-color 'dim)))))

(defun nm-fx--marks-uniforms ()
  "The uniforms of the marks effect, or `:idle'."
  (if (null nm-fx--marks) :idle
    (cl-loop for i below nm-fx-slots
             for m = (cdr (nth i nm-fx--marks))
             append (list (cons (intern (format "ma%d" i)) (if m (apply #'vector (or (plist-get m :rect) '(0 0 0 0))) [0 0 0 0]))
                          (cons (intern (format "mb%d" i))
                                (if m (vector (nm-fx-time (plist-get m :start)) (nm-fx-time (plist-get m :end))
                                              (nm-fx--pack (plist-get m :kind) (plist-get m :rgb))
                                              (plist-get m :strength))
                                  [0 0 0 0]))))))

(nm-deffx marks
  :layer (concat nm-fx--marks-wgsl
                 (mapconcat (lambda (i) (format "  c = mark(p, s, u_ma%d(), u_mb%d(), c);\n" i i))
                            (number-sequence 0 (1- nm-fx-slots)) "")
                 "  return c;\n}\n")
  :uniforms #'nm-fx--marks-uniforms)

(defun nm-fx--box (win beg end where)
  "The frame rect of the text BEG to END in WIN, as WHERE says.
`node' is all its lines; `line' or `end' a square after its first or last."
  (let* ((e (window-inside-pixel-edges win)) (h (frame-char-height (window-frame win)))
         (stop (save-excursion (goto-char (if (eq where 'line) beg end))
                               (if (eq where 'line) (line-end-position) (progn (skip-chars-backward " \t\n" beg) (point)))))
         (top (pos-visible-in-window-p (if (eq where 'node) beg stop) win t))
         (bot (and top (pos-visible-in-window-p (max beg (1- end)) win t))))
    (when (and top bot)
      (if (eq where 'node)
          (list (nth 0 e) (+ (nth 1 e) (nth 1 top)) (- (nth 2 e) (nth 0 e)) (+ h (- (nth 1 bot) (nth 1 top))))
        (list (+ (nth 0 e) (nth 0 top) 2) (+ (nth 1 e) (nth 1 top)) h h)))))

(defun nm-fx-node-rect (buf key where)
  "The frame rect of node KEY of the view BUF as WHERE says.
See `nm-fx--box'; nil when the node is off screen."
  (with-current-buffer buf
    (when-let* ((cell (assoc key nm-view--cells))
                (beg (text-property-any (point-min) (point-max) 'nm-node (nth 2 cell)))
                (win (get-buffer-window buf t)))
      (nm-fx--box win beg (or (next-single-property-change beg 'nm-node) (point-max)) where))))

(defun nm-fx--rect (spot)
  "SPOT as a frame rect.
SPOT is a rect, a function returning one, or (BUFFER NODE-KEY WHERE)."
  (cond ((functionp spot) (funcall spot))
        ((numberp (car spot)) spot)
        (t (apply #'nm-fx-node-rect spot))))

(defun nm-fx-mark (key kind spot rgb &rest props)
  "Start or update the mark KEY of KIND over SPOT in RGB; KEY, or nil.
Nil means nothing is drawn and the text stands alone.
KIND is `glow' or `pulse' (one-shot: :duration seconds, :strength), or the
persistent `caret', `led' or `spin'; no one-shot with `nm-reduced-motion'.
Marking an existing KEY keeps its start
unless :restart is non-nil."
  (let* ((old (alist-get key nm-fx--marks nil nil #'equal))
         (once (memq kind '(glow pulse))) (now (float-time))
         (m (list :kind kind :spot spot :rgb rgb :strength (float (or (plist-get props :strength) 0.3))
                  :start (if (and old (not (plist-get props :restart)) (eq kind (plist-get old :kind))) (plist-get old :start) now)
                  :end 0.0)))
    (when (and (or old (< (length nm-fx--marks) nm-fx-slots)) (nm-fx-available-p)
               (not (and once nm-reduced-motion)))
      (plist-put m :end (+ (plist-get m :start) (if once (or (plist-get props :duration) 1.0) 1e6)))
      (plist-put m :rect (nm-fx--rect spot))
      (setf (alist-get key nm-fx--marks nil nil #'equal) m)
      (if (not (nm-fx-on 'marks))
          (setq nm-fx--marks (cl-remove key nm-fx--marks :key #'car :test #'equal))
        (nm-fx-update 'marks)
        (when once (nm-defer #'nm-fx--sweep (+ (- (plist-get m :end) now) nm-fx--rest) 'nm-fx-sweep))
        key))))

(defun nm-fx-unmark (key)
  "End the mark KEY; the shader goes with the last effect."
  (when (assoc key nm-fx--marks)
    (setq nm-fx--marks (cl-remove key nm-fx--marks :key #'car :test #'equal))
    (nm-fx-update 'marks)))

(defun nm-fx--sweep ()
  "Free the one-shot marks that ended; re-arm for the next to end."
  (let ((now (float-time)) next)
    (dolist (m (copy-sequence nm-fx--marks))
      (let ((end (plist-get (cdr m) :end)))
        (cond ((> (- end (plist-get (cdr m) :start)) 1e5))
              ((> now (+ end nm-fx--rest)) (nm-fx-unmark (car m)))
              (t (setq next (min (or next 1e9) (+ end nm-fx--rest)))))))
    (when next (nm-defer #'nm-fx--sweep (- next now) 'nm-fx-sweep))))

(defun nm-fx--place (&rest _)
  "Put every mark on its spot again: after a draw, a scroll or a resize."
  (when nm-fx--marks
    (dolist (m nm-fx--marks)
      (plist-put (cdr m) :rect (nm-fx--rect (plist-get (cdr m) :spot))))
    (nm-fx-update 'marks)))

;;; Bindings

(defun nm-fx-bind (view fn)
  "Have FN, called in each visible buffer of VIEW, return the marks it wants.
Each is (KEY KIND NODE-KEY WHERE RGB . PROPS), the persistent kinds; FN may
also fire one-shots itself.  A mark of an earlier call not returned ends."
  (setf (alist-get view nm-fx--binds) fn))

(defvar-local nm-fx--owned nil "The keys of the marks this view buffer's binding holds.")

(defun nm-fx--bound (buf fn)
  "Run the binding FN for the view buffer BUF and reconcile its marks."
  (with-current-buffer buf
    (let ((want (funcall fn buf)))
      (dolist (k (cl-set-difference nm-fx--owned (mapcar #'car want) :test #'equal)) (nm-fx-unmark k))
      (setq nm-fx--owned
            (cl-loop for (key kind node where rgb . props) in want
                     when (apply #'nm-fx-mark key kind (list buf node where) rgb props) collect key)))))

(defun nm-fx--flush ()
  "After the views drew: run the bindings of those on screen, then place marks."
  (when (nm-fx-available-p)
    (dolist (buf nm-view--live)
      (when-let* (((buffer-live-p buf)) ((get-buffer-window buf t))
                  (fn (alist-get (nm-view--def-name (buffer-local-value 'nm-view--def buf)) nm-fx--binds)))
        (nm-fx--bound buf fn))))
  (nm-fx--place))

(add-hook 'nm-state-flush-hook #'nm-fx--flush 90)
(add-hook 'window-scroll-functions #'nm-fx--place)
(add-hook 'window-size-change-functions #'nm-fx--place)

(defun nm-fx--transcript (buf)
  "The marks a transcript wants: a caret on the reply being written, a spinner
on each tool still running, an LED on its head (accent running, warn asked, bad
link down).  A delta glows the node it grew; a new ask pulses the head."
  (let* ((role nm-view--arg) (key (concat "session/" role)) (blocks (nm-get key 'blocks))
         (state (nm-get key 'session 'state)) (link (alist-get 'state (nm-get (concat "ui/shim/" role))))
         (asked (cl-count "asked" (nm-get key 'permissions) :key (lambda (p) (alist-get 'state p)) :test #'equal))
         (pairs (and (equal state "running") (nm-transcript--pairs blocks (nm-get key 'agents))))
         (open (and pairs (cl-find-if (lambda (b) (and (equal (alist-get 'type b) "text") (equal (alist-get 'state b) "open")
                                                       (not (alist-get 'agent b))))
                                      blocks :from-end t)))
         (led (cond ((and link (not (equal link "live"))) 'bad) ((> asked 0) 'warn) ((equal state "running") 'accent))))
    (when (and open (member (alist-get 'id open) nm-view-drawn))
      (nm-fx-mark (list 'ink role) 'glow (list buf (alist-get 'id open) 'node) (nm-fx-rgb 'accent) :strength 0.12 :duration 0.8 :restart t))
    (when (> asked (gethash role nm-fx--asked 0))
      (nm-fx-mark (list 'ask role) 'pulse (list buf "head" 'node) (nm-fx-rgb 'warn) :duration 1.2))
    (puthash role asked nm-fx--asked)
    (append (and open (list (list (list 'caret role) 'caret (alist-get 'id open) 'end (nm-fx-rgb 'accent))))
            (cl-loop for b in blocks
                     when (and pairs (equal (alist-get 'type b) "tool_use") (not (alist-get 'agent b))
                               (not (gethash (alist-get 'id b) pairs)))
                     collect (list (list 'spin (alist-get 'id b)) 'spin (alist-get 'id b) 'line (nm-fx-rgb 'accent)))
            (and led (list (list (list 'led role) 'led "head" 'line (nm-fx-rgb led)))))))

(nm-fx-bind 'transcript #'nm-fx--transcript)

(provide 'nm-fx)
;;; nm-fx.el ends here
