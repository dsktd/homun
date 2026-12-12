;;; neomoon-wisp-test.el --- ERT for the live fixer's wisps -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)
(require 'neomoon-wisp)
(setq neomoon-wisp-cause-log-file nil)  ; tests never write the real behaviour log
(require 'neomoon-host nil t)           ; loaded before `neomoon-has' is stubbed

;; The macro binds it: without a declaration here the `let' is lexical and the wisps see it unset.
(defvar neomoon-neomacs-fx)

(defmacro neomoon-wisp-test--with(calls &rest body)
  "Run BODY with the renderer stubbed; CALLS collects (NAME . VALUE) uniform writes."
  (declare (indent 1))
  `(let ((neomoon-wisps t) (neomoon-neomacs-fx t) (neomoon-wisp--failed nil)
         (neomoon-wisp-manager nil)
         (neomoon-wisp--wisps nil) (neomoon-wisp--waiting nil)
         (neomoon-wisp--origin nil) (,calls nil) (installs 0)
         (neomoon-gpu-fx--requested nil) (neomoon-gpu-fx--included nil) (neomoon-gpu-fx--origin nil)
         (neomoon-gpu-fx--no-regions nil))
     (cl-letf (((symbol-function 'neomacs-frame-shader)
                (lambda (src &rest _) (if src (cl-incf installs) (push '(removed) ,calls))))
               ((symbol-function 'neomacs-frame-shader-set-uniform)
                (lambda (name value) (push (cons name value) ,calls)))
               ((symbol-function 'neomoon-has) (lambda (_) t))
               ((symbol-function 'display-graphic-p) (lambda (&rest _) t))
               ;; a batch frame is 80 px wide: every spot would clamp into its corner
               ((symbol-function 'neomoon-wisp--frame-size) (lambda () '(1280 . 720)))
               ((symbol-function 'neomoon-wisp--fallback) (lambda () '(500 . 40))))
       (unwind-protect (progn ,@body)
         (neomoon-sched-cancel 'wisp-manager-roam)
         (neomoon-sched-cancel 'wisp-sweep)))))

(defun neomoon-wisp-test--ev (kind &optional data)
  (list :src "livefix" :kind kind :key "e1" :data data))

(ert-deftest neomoon-wisp-nothing-without-the-renderer ()
  (let ((neomoon-wisps t) (neomoon-neomacs-fx t) (neomoon-wisp--wisps nil))
    (cl-letf (((symbol-function 'neomacs-frame-shader) nil))
      (fmakunbound 'neomacs-frame-shader)
      (neomoon-wisp-event (neomoon-wisp-test--ev "livefix.start"))
      (should-not neomoon-wisp--wisps))))

(ert-deftest neomoon-wisp-off-switch-draws-nothing ()
  (neomoon-wisp-test--with calls
    (setq neomoon-wisps nil)
    (neomoon-wisp-event (neomoon-wisp-test--ev "livefix.start"))
    (should (= installs 0))
    (should-not neomoon-wisp--wisps)))

(ert-deftest neomoon-wisp-follows-the-phases-and-pulses-on-apply ()
  (neomoon-wisp-test--with calls
    (neomoon-wisp-event (neomoon-wisp-test--ev "livefix.start" '(:file "x.el" :function "fixme-a")))
    (should (= installs 1))
    (let ((w (car neomoon-wisp--wisps)))
      (should (equal (plist-get w :to) '(500 . 40)))
      (neomoon-wisp-event (neomoon-wisp-test--ev "livefix.prompt" '(:model "claude-haiku-5-5")))
      (should-not (equal (plist-get w :to) '(500 . 40)))
      (should (plist-get w :hop))
      (neomoon-wisp-event (neomoon-wisp-test--ev "patch.apply"))
      (should (plist-get w :pulse))
      (should (plist-get w :fade))
      (should (= (plist-get w :mode) 1)))
    (should (= installs 1))))

(ert-deftest neomoon-wisp-fizzles-when-refused-or-triaged ()
  (neomoon-wisp-test--with calls
    (neomoon-wisp-event (neomoon-wisp-test--ev "livefix.start"))
    (neomoon-wisp-event (neomoon-wisp-test--ev "livefix.done" '(:state "triaged")))
    (let ((w (car neomoon-wisp--wisps)))
      (should (= (plist-get w :mode) 2))
      (should-not (plist-get w :pulse)))))

(ert-deftest neomoon-wisp-third-repair-waits-and-shader-goes-when-faded ()
  (neomoon-wisp-test--with calls
    (dolist (id '("a" "b" "c"))
      (neomoon-wisp-event (list :kind "livefix.start" :key id :data nil)))
    (should (= (length neomoon-wisp--wisps) 2))
    (should (= (length neomoon-wisp--waiting) 1))
    (dolist (id '("a" "b" "c"))
      (neomoon-wisp-event (list :kind "patch.refused" :key id :data nil)))
    (setq neomoon-wisp--origin (- (float-time) 100))
    (neomoon-wisp--sweep)                ; frees a and b, lets c in
    (should (equal (mapcar (lambda (w) (plist-get w :id)) neomoon-wisp--wisps) '("c")))
    (neomoon-wisp-event (list :kind "patch.refused" :key "c" :data nil))
    (setq neomoon-wisp--origin (- (float-time) 1000))
    (neomoon-wisp--sweep)
    (should-not neomoon-wisp--wisps)
    (should-not neomoon-wisp--origin)
    (should (member '(removed) calls))))

(ert-deftest neomoon-wisp-works-in-mode-3-and-lands-lit ()
  (neomoon-wisp-test--with calls
    (neomoon-wisp-event (neomoon-wisp-test--ev "livefix.start"))
    (let ((w (car neomoon-wisp--wisps)))
      (should (= (plist-get w :mode) 1))
      (neomoon-wisp-event (neomoon-wisp-test--ev "livefix.prompt" '(:model "claude-haiku-5-5")))
      (should (= (plist-get w :mode) 3))
      (should (= (% (floor (aref (cdr (assq 'b0 calls)) 3) 262144) 4) 3))
      (neomoon-wisp-event (neomoon-wisp-test--ev "livefix.test"))
      (should (= (plist-get w :mode) 3))
      (neomoon-wisp-event (neomoon-wisp-test--ev "patch.apply"))
      (should (= (plist-get w :mode) 1)))))

(ert-deftest neomoon-wisp-patrol-visits-spots-and-fades-quietly ()
  (neomoon-wisp-test--with calls
    (let ((neomoon-wisp-patrol-interval 240) (steps nil))
      (cl-letf (((symbol-function 'neomoon-wisp--patrol-ok-p) (lambda () t))
                ((symbol-function 'neomoon-wisp--patrol-spots) (lambda () '((10 . 10) (90 . 50))))
                ((symbol-function 'neomoon-sched-after-idle)
                 (lambda (_ f &rest _) (push (list f) steps) nil)))
        (neomoon-wisp--patrol)
        (let ((w (neomoon-wisp--find "patrol")))
          (should w)
          (should (memq #'neomoon-wisp--patrol-end pre-command-hook))
          (funcall (car (pop steps)))          ; linger, then hop
          (should (equal (plist-get w :to) '(90 . 50)))
          (funcall (car (pop steps)))          ; linger, then fade
          (should (plist-get w :fade))
          (should-not (plist-get w :pulse))
          (should (= (plist-get w :mode) 1))
          (should-not (memq #'neomoon-wisp--patrol-end pre-command-hook)))))))

(ert-deftest neomoon-wisp-patrol-waits-when-busy ()
  (neomoon-wisp-test--with calls
    (let ((neomoon-wisp-patrol-interval 240) delay)
      (cl-letf (((symbol-function 'neomoon-wisp--patrol-ok-p) (lambda () nil))
                ((symbol-function 'neomoon-sched-after-idle)
                 (lambda (_ _ _ &rest k) (setq delay (plist-get k :wait)))))
        (neomoon-wisp--patrol)
        (should (= delay 60))
        (should (= installs 0))
        (setq delay nil neomoon-wisp-patrol-interval nil)
        (neomoon-wisp--patrol-schedule)
        (should-not delay)))))

(ert-deftest neomoon-wisp-finds-the-function-in-a-window-showing-its-file ()
  (let* ((dir (make-temp-file "wisp" t))
         (file (expand-file-name "fixme-a.el" dir)))
    (with-temp-file file (insert "(defun fixme-a (x)\n  (car x))\n"))
    (save-window-excursion
      (find-file file)
      (let ((neomoon-wisp--frame (selected-frame)))
        (should (consp (neomoon-wisp--source-spot "fixme-a.el" "fixme-a")))
        (should-not (neomoon-wisp--source-spot "other.el" "fixme-a")))
      (kill-buffer))
    (delete-directory dir t)))

(ert-deftest neomoon-wisp-repair-fades-where-it-is-after-its-pulse ()
  (neomoon-wisp-test--with calls
    (let ((neomoon-wisp-manager t))
      (cl-letf (((symbol-function 'neomoon-wisp--frame-size) (lambda () '(1000 . 800))))
        (neomoon-wisp-event (neomoon-wisp-test--ev "livefix.start"))
        (let ((w (cl-find "e1" neomoon-wisp--wisps :key (lambda (w) (plist-get w :id)) :test #'equal)))
          (should (equal (plist-get w :to) '(500 . 40)))
          (neomoon-wisp-event (neomoon-wisp-test--ev "patch.apply"))
          (should (equal (plist-get w :to) '(500 . 40)))         ; fades where it is
          (should (> (plist-get w :fade) (plist-get w :pulse)))  ; after the pulse
          (should (= (aref (cdr (assq 'b0 calls)) 2) (plist-get w :fade)))))
      (neomoon-wisp-clear))))

(ert-deftest neomoon-wisp-hotfix-source-has-its-own-colour ()
  (neomoon-wisp-test--with calls
    (let ((ev (lambda (k &optional d) (list :src "hotfix" :kind k :key "h1" :data d))))
      (neomoon-wisp-event (funcall ev "hotfix.start" '(:file "x.el")))
      (let ((w (car neomoon-wisp--wisps)))
        (should (equal (plist-get w :rgb) (neomoon-wisp--colour 'neomoon-wisp-hotfix)))
        (neomoon-wisp-event (funcall ev "hotfix.test" '(:function "f")))
        (neomoon-wisp-event (funcall ev "patch.apply"))
        (should (plist-get w :pulse))))))

(ert-deftest neomoon-wisp-keyless-event-gets-a-derived-key-or-is-ignored ()
  (neomoon-wisp-test--with calls
    (neomoon-wisp-event (list :src "livefix" :kind "livefix.start" :data nil))
    (should-not neomoon-wisp--wisps)
    (neomoon-wisp-event (list :src "livefix" :kind "livefix.start" :data '(:file "x.el" :function "f")))
    (neomoon-wisp-event (list :src "livefix" :kind "livefix.test" :data '(:file "x.el" :function "f")))
    (should (= (length neomoon-wisp--wisps) 1))))

(ert-deftest neomoon-wisp-idle-slot-draws-nothing-until-render-or-switch ()
  (neomoon-wisp-test--with calls
    (cl-letf (((symbol-function 'neomoon-slot-quiet-p) (lambda () t)))
      (let ((neomoon-slot-idle-render nil))
        (neomoon-wisp-event (neomoon-wisp-test--ev "livefix.start"))
        (should-not neomoon-wisp--wisps)
        (should-not (neomoon-wisp--patrol-ok-p)))
      (let ((neomoon-slot-idle-render t))
        (neomoon-wisp-event (neomoon-wisp-test--ev "livefix.start"))
        (should neomoon-wisp--wisps))
      (let ((neomoon-slot-idle-render nil))
        (neomoon-wisp--slot-change 'idle)
        (should-not neomoon-wisp--wisps)
        (should (member '(removed) calls))))))

;;; Slots: the real neomoon-slot code drives the wisps through `neomoon-slot-change-hook'

(require 'neomoon-slot)

(defun neomoon-wisp-test--timers ()
  (seq-filter (lambda (tm) (string-prefix-p
                            "sched:wisp"
                            (or (neomoon-sched-timer-label (timer--function tm) (timer--args tm)) "")))
              (append timer-list timer-idle-list)))

(defmacro neomoon-wisp-test--slot (use &rest body)
  "Run BODY as slot a, `editor/use' (a temp file) holding USE, GPU stubbed, the hook wired."
  (declare (indent 1))
  `(let* ((dir (make-temp-file "wisp-slot" t))
          (neomoon-slot-use-file (expand-file-name "use" dir))
          (neomoon-slot--state nil) (neomoon-slot-idle-render nil)
          (neomoon-slot-change-hook '(neomoon-wisp--slot-change))
          (neomoon-slot--shared-drafts dir) (neomoon-draft-dir dir)
          (neomoon-wisp-patrol-interval 1000)
          (process-environment (cons "NEOMOON_SLOT=a" process-environment)))
     (unwind-protect
         (neomoon-wisp-test--with calls
           (with-temp-file neomoon-slot-use-file (insert ,use "\n"))
           (unwind-protect (progn ,@body)
             (neomoon-wisp--patrol-stop)))
       (delete-directory dir t))))

(ert-deftest neomoon-wisp-slot-active-schedules-patrol-and-syncs-the-manager ()
  (neomoon-wisp-test--slot "b"
    (let ((synced 0))
      (cl-letf (((symbol-function 'neomoon-wisp--manager-sync) (lambda () (cl-incf synced))))
        (neomoon-slot--apply)
        (should (eq neomoon-slot--state 'idle))
        (should-not (neomoon-sched-next-time 'wisp-patrol))
        (should (= synced 0))
        (with-temp-file neomoon-slot-use-file (insert "a\n"))
        (neomoon-slot--apply)
        (should (eq neomoon-slot--state 'active))
        (should (neomoon-sched-next-time 'wisp-patrol))
        (should (= synced 1))))))

(ert-deftest neomoon-wisp-slot-idle-clears-through-the-hook ()
  (neomoon-wisp-test--slot "a"
    (cl-letf (((symbol-function 'neomoon-wisp--manager-sync) #'ignore))
      (neomoon-slot--apply)
      (should (neomoon-sched-next-time 'wisp-patrol))
      (with-temp-file neomoon-slot-use-file (insert "b\n"))
      (neomoon-slot--apply)
      (should (eq neomoon-slot--state 'idle))
      (should-not (neomoon-sched-next-time 'wisp-patrol))
      (should-not (neomoon-wisp-test--timers)))))

(ert-deftest neomoon-wisp-clear-on-idle-leaves-no-timers ()
  (neomoon-wisp-test--slot "a"
    (neomoon-wisp-event (neomoon-wisp-test--ev "livefix.start" '(:file "x.el" :function "f")))
    (neomoon-wisp--patrol-schedule)
    (should (neomoon-wisp-test--timers))
    (with-temp-file neomoon-slot-use-file (insert "b\n"))
    (neomoon-slot--apply)
    (neomoon-wisp-clear)
    (should-not (neomoon-wisp-test--timers))
    (should-not neomoon-wisp--waiting)))

;;; The manager's wisp

(defun neomoon-wisp-test--tool (kind &optional data)
  (list :src "hook" :kind kind :key "s1" :data (append '(:main t) data)))

(ert-deftest neomoon-wisp-manager-hops-to-a-shown-file-and-ends-home ()
  (neomoon-wisp-test--with calls
    (let ((neomoon-wisp-manager t))
      (cl-letf (((symbol-function 'neomoon-wisp--file-spot)
                 (lambda (file _line) (and (equal file "/w/x.el") '(300 . 120)))))
        (neomoon-wisp-event (neomoon-wisp-test--tool "tool.start" '(:file "/w/x.el")))
        (let ((w (car neomoon-wisp--wisps)))
          (should (= (plist-get w :slot) 3))
          (should (= (plist-get w :mode) 3))
          (should (equal (plist-get w :to) '(300 . 120)))
          (neomoon-wisp-event (neomoon-wisp-test--tool "turn.stop"))
          (should-not (plist-get w :fade))                       ; it stays where it is
          (should (equal (plist-get w :to) '(300 . 120)))
          (should (= (plist-get w :mode) 1)))))
    (neomoon-wisp-clear)))

(ert-deftest neomoon-wisp-manager-has-its-own-slot-beside-a-subagent-and-repairs ()
  (neomoon-wisp-test--with calls
    (let ((neomoon-wisp-manager t) (neomoon-wisp--agents nil))
      (neomoon-wisp-event (list :kind "tool.start" :key "a1" :data '(:main nil :file "/w/x.el")))
      (should (equal (mapcar (lambda (w) (plist-get w :id)) neomoon-wisp--wisps) '("a1")))
      (neomoon-wisp-event (neomoon-wisp-test--tool "tool.start"))
      (dolist (id '("a" "b"))
        (neomoon-wisp-event (list :kind "livefix.start" :key id :data nil)))
      (should (= (length neomoon-wisp--wisps) 4))
      (should-not neomoon-wisp--waiting)
      (neomoon-wisp-clear))))

(ert-deftest neomoon-wisp-manager-off-switches-draw-nothing ()
  (dolist (off '(neomoon-wisp-manager neomoon-wisps neomoon-neomacs-fx))
    (neomoon-wisp-test--with calls
      (let ((neomoon-wisp-manager t))
        (set off nil)
        (neomoon-wisp-event (neomoon-wisp-test--tool "tool.start"))
        (should-not neomoon-wisp--wisps)
        (should (= installs 0))))))

(ert-deftest neomoon-wisp-manager-idle-slot-draws-nothing ()
  (neomoon-wisp-test--with calls
    (cl-letf (((symbol-function 'neomoon-slot-quiet-p) (lambda () t)))
      (let ((neomoon-slot-idle-render nil))
        (neomoon-wisp-event (neomoon-wisp-test--tool "tool.start"))
        (should-not neomoon-wisp--wisps)))))

(ert-deftest neomoon-wisp-manager-spawn-sparks-toward-the-board ()
  (neomoon-wisp-test--with calls
    (let ((board (get-buffer-create "*claude-board*")))
      (unwind-protect
          (save-window-excursion
            (switch-to-buffer board)
            (let ((neomoon-wisp--frame (selected-frame)) (neomoon-wisp-manager t))
              (neomoon-wisp-event (neomoon-wisp-test--tool "tool.start"))
              (let* ((w (car neomoon-wisp--wisps)) (before (plist-get w :to)))
                (neomoon-wisp-event (list :kind "agent.start" :key "a1" :data nil))
                (should-not (equal (plist-get w :to) before))
                (should (plist-get w :pulse))
                (should (neomoon-sched-next-time 'wisp-manager-spark)))
              (neomoon-wisp-clear)
              (should-not (neomoon-sched-next-time 'wisp-manager-spark))))
        (kill-buffer board)))))

(ert-deftest neomoon-wisp-manager-spawn-without-board-stays-put ()
  (neomoon-wisp-test--with calls
    (neomoon-wisp-event (neomoon-wisp-test--tool "tool.start"))
    (let* ((w (car neomoon-wisp--wisps)) (before (plist-get w :to)))
      (neomoon-wisp-event (list :kind "agent.start" :key "a1" :data nil))
      (should (equal (plist-get w :to) before))
      (neomoon-wisp-clear))))

(ert-deftest neomoon-wisp-manager-shape-is-a-uniform ()
  (dolist (case '((bead . 1) (glow . 0)))
    (neomoon-wisp-test--with calls
      (let ((neomoon-wisp-manager-shape (car case)) (shader nil))
        (cl-letf (((symbol-function 'neomacs-frame-shader)
                   (lambda (_src _x uniforms) (setq shader uniforms))))
          (neomoon-wisp--install))
        (should (= (floor (aref (cdr (assq 'b3 shader)) 3) 1048576) (cdr case)))
        (should (assq 'a3 shader))
        ;; The wisps alone fit the 8 vec4 uniforms of a renderer without region slots.
        (should (<= (length (seq-filter (lambda (u) (string-match-p "\\`[ab][0-3]\\'" (symbol-name (car u))))
                                        shader))
                    8))))))

(ert-deftest neomoon-wisp-pointer-reaction-is-a-shader-switch ()
  (dolist (case '((t . "REACT_K > 0.5") (nil . "0.0 > 0.5")))
    (let ((neomoon-wisp-pointer-reaction (car case)) (src nil) (neomoon-wisp--origin nil))
      (neomoon-wisp-test--with calls
        (cl-letf (((symbol-function 'neomacs-frame-shader)
                   (lambda (s _x _u) (setq src s))))
          (neomoon-wisp--install))
        (should-not (string-search "REACT_K" src))
        (should (string-search (if (car case) "1.0 > 0.5" "0.0 > 0.5") src))))))

(ert-deftest neomoon-wisp-pack-keeps-colour-and-mode ()
  (let* ((neomoon-wisp-manager-shape 'glow)
         (v (truncate (neomoon-wisp--pack '(:rgb [1.0 0.0 0.5] :mode 3)))))
    (should (= (% v 32) 31))
    (should (= (% (/ v 32) 32) 0))
    (should (= (% (/ v 1024) 32) 16))
    (should (= (% (/ v 32768) 2) 0))
    (should (= (% (/ (truncate (neomoon-wisp--pack '(:rgb [1.0 0.0 0.5] :mode 3 :paused t))) 32768) 2) 1))
    (should (= (% (/ v 262144) 4) 3))))

(ert-deftest neomoon-wisp-manager-demo-plays-a-turn ()
  (neomoon-wisp-test--with calls
    (cl-letf (((symbol-function 'neomoon-sched-after-idle)
               (lambda (_idle fn _key &rest args) (push (cons (plist-get args :wait) fn) calls))))
      (neomoon-wisp-demo '(4))
      (should (>= (length calls) 5))
      (should-not neomoon-wisp--wisps))))

(ert-deftest neomoon-wisp-pointer-counts-in-every-graphic-frame ()
  "The frame shader draws the wisps in every frame, so a pointer over any graphic
frame is over them; a terminal frame's is not."
  (let ((neomoon-wisp--frame 'home))
    (cl-letf (((symbol-function 'display-graphic-p) (lambda (f) (memq f '(home other)))))
      (cl-letf (((symbol-function 'mouse-pixel-position) (lambda () '(other 120 . 80))))
        (should (equal (neomoon-wisp--pointer) '(120 . 80))))
      (cl-letf (((symbol-function 'mouse-pixel-position) (lambda () '(tty 5 . 5))))
        (should-not (neomoon-wisp--pointer)))
      (cl-letf (((symbol-function 'mouse-pixel-position) (lambda () '(other nil . nil))))
        (should-not (neomoon-wisp--pointer))))))

(defmacro neomoon-wisp-test--rest (&rest body)
  "Run BODY with a 1000x800 frame and a manager wisp resting in the middle."
  `(let* ((neomoon-wisp--held nil)
          (w (list :id neomoon-wisp--manager-id :slot 3 :to '(500 . 400) :resting t
                   :seen (float-time) :mode 1 :rgb [1 1 1]))
          (neomoon-wisp--wisps (list w)) (neomoon-wisp--origin 0.0))
     (cl-letf (((symbol-function 'neomoon-wisp--frame-size) (lambda () '(1000 . 800)))
               ((symbol-function 'neomoon-wisp--pointer) (lambda () nil))
               ((symbol-function 'neomoon-wisp--set) #'ignore)
               ((symbol-function 'neomoon-sched-cancel) #'ignore)
               ((symbol-function 'neomoon-sched-every) #'ignore))
       ,@body)))

(ert-deftest neomoon-wisp-manager-roams-near-where-it-is-then-rests-when-idle ()
  (neomoon-wisp-test--rest
   (let ((moved nil))
     (cl-letf (((symbol-function 'neomoon-wisp--move) (lambda (_ to) (setq moved to))))
       (plist-put w :seen (- (float-time) 10))
       (plist-put w :resting nil)
       (neomoon-wisp--manager-roam)
       (should (<= (abs (- (car moved) 500)) 131))
       (should (<= (abs (- (cdr moved) 400)) 79))
       (setq moved nil)
       (plist-put w :seen (- (float-time) 1000))
       (neomoon-wisp--manager-roam)
       (should-not moved)                                   ; it stays where it is
       (should (plist-get w :resting))))))

(ert-deftest neomoon-wisp-fling-is-one-shader-hop-bounced-inside-the-frame ()
  (neomoon-wisp-test--rest
   (let ((writes 0))
     (cl-letf (((symbol-function 'neomoon-wisp--set-all) (lambda (&rest _) (cl-incf writes))))
       (neomoon-wisp--place w '(950.0 . 100.0))
       (setq writes 0)
       (neomoon-wisp--release w '(600.0 . 0.0))
       (should (= writes 1))                                   ; a and b, one update
       (should (<= 16 (car (plist-get w :to)) 984))            ; bounced off the right edge
       (should (< (car (plist-get w :to)) 950))
       (should (plist-get w :kick))))))                        ; starts at the release speed

(ert-deftest neomoon-wisp-retarget-is-continuous-and-idle-writes-nothing ()
  (neomoon-wisp-test--rest
   (let ((writes 0))
     (cl-letf (((symbol-function 'neomoon-wisp--set-all) (lambda (&rest _) (cl-incf writes))))
       (neomoon-wisp--move w '(800 . 300))
       (should (= writes 1))
       (setq writes 0)
       ;; no write however long it runs: the shader owns the motion
       (dolist (tm '(0.3 1.0 5.0 60.0)) (neomoon-wisp--path-at w tm))
       (should (= writes 0))
       (let* ((tm (+ (plist-get w :hop) 0.2))
              (before (neomoon-wisp--path-at w tm)))
         (cl-letf (((symbol-function 'neomoon-wisp--now) (lambda () tm)))
           (neomoon-wisp--move w '(100 . 700)))
         (should (= writes 1))
         (let ((after (neomoon-wisp--path-at w tm)))
           (should (< (abs (- (car after) (car before))) 1.0))
           (should (< (abs (- (cdr after) (cdr before))) 1.0))))))))

(ert-deftest neomoon-wisp-slow-release-just-settles ()
  (neomoon-wisp-test--rest
   (neomoon-wisp--place w '(300.0 . 300.0))
   (neomoon-wisp--release w '(1.0 . 1.0))
   (should (equal (plist-get w :to) '(300 . 300)))
   (should (plist-get w :resting))))

(ert-deftest neomoon-wisp-velocity-ignores-old-samples ()
  (should (< (abs (- (car (neomoon-wisp--velocity '((10.0 200 . 0) (9.9 100 . 0) (5.0 0 . 0))))
                     1000.0))
             1e-6))
  (should (equal (neomoon-wisp--velocity nil) '(0.0 . 0.0))))

(ert-deftest neomoon-wisp-left-button-never-grabs ()
  "Cal's rule: a left press on a wisp is the text's, not the wisp's."
  (neomoon-wisp-test--rest
   (should-not (lookup-key neomoon-wisp-grab-mode-map [down-mouse-1]))
   (should-not (memq 'neomoon-wisp--grab-press pre-command-hook))
   (should-not (advice-member-p 'neomoon-wisp--grab-first 'mouse-drag-region))))

(ert-deftest neomoon-wisp-right-press-without-moving-is-a-click ()
  "A right press and release on the spot: the wisp's click, and it stays put."
  (neomoon-wisp-test--rest
   (let ((ptr '(505 . 400)) (events (list '(mouse-movement) 'up)) talked)
     (cl-letf (((symbol-function 'neomoon-wisp--pointer) (lambda () ptr))
               ((symbol-function 'neomoon-wisp-talk-at-pointer) (lambda () (setq talked t)))
               ((symbol-function 'read-event) (lambda (&rest _) (setq ptr '(507 . 401)) (pop events))))
       (neomoon-wisp-right-click '(down-mouse-3 nil))
       (should talked)
       (should-not neomoon-wisp--held)
       (should (equal (plist-get w :to) '(500 . 400)))))))

(ert-deftest neomoon-wisp-right-drag-moves-and-does-not-talk ()
  (neomoon-wisp-test--rest
   (let ((ptr '(505 . 400)) (events (list '(mouse-movement) '(mouse-movement) 'up))
         (moves '((600 . 400) (700 . 450))) talked)
     (cl-letf (((symbol-function 'neomoon-wisp--pointer) (lambda () ptr))
               ((symbol-function 'neomoon-wisp--roam-start) #'ignore)
               ((symbol-function 'neomoon-wisp-talk-at-pointer) (lambda () (setq talked t)))
               ((symbol-function 'read-event)
                (lambda (&rest _) (sleep-for 0.2) (when moves (setq ptr (pop moves))) (pop events))))
       (neomoon-wisp-right-click '(down-mouse-3 nil))
       (should-not talked)
       (should (> (car (plist-get w :to)) 650))))))

(ert-deftest neomoon-wisp-drag-sequence-moves-the-wisp ()
  "Press on the wisp, move the pointer, release: the wisp ends elsewhere."
  (neomoon-wisp-test--rest
   (let* ((ptr '(505 . 400))
          (events (list '(mouse-movement) '(mouse-movement) '(mouse-movement) 'up))
          (moves '((600 . 400) (700 . 450) (700 . 450))))
     (cl-letf (((symbol-function 'neomoon-wisp--pointer) (lambda () ptr))
               ((symbol-function 'neomoon-wisp--roam-start) #'ignore)
               ((symbol-function 'read-event)
                (lambda (&rest _)
                  (sleep-for 0.2)       ; a held pointer: no fling speed at the release
                  (when moves (setq ptr (pop moves))) (pop events))))
       (neomoon-wisp-grab nil)
       (should-not neomoon-wisp--held)
       (let ((to (plist-get w :to)))
         (should (> (car to) 650))
         (should (> (cdr to) 400)))))))

(ert-deftest neomoon-wisp-agent-wisp-is-grabbed-dragged-and-rests-where-dropped ()
  "An agent's wisp is hit-tested and dragged like the manager's, a press anywhere."
  (neomoon-wisp-test--rest
   ;; :pos pins where it is drawn: its meander at the wall clock's time could carry it off the pointer
   (let* ((a (list :id "ag" :slot 1 :agent t :to '(200 . 200) :pos '(200 . 200) :mv 6 :hop 0 :resting nil
                   :seen (float-time) :mode 1 :rgb [1 1 1]))
          (neomoon-wisp--wisps (list w a))
          (ptr '(205 . 200))
          (events (list '(mouse-movement) '(mouse-movement) 'up))
          (moves '((300 . 250) (400 . 300) (400 . 300)))
          )
     (cl-letf (((symbol-function 'neomoon-wisp--pointer) (lambda () ptr))
               ((symbol-function 'neomoon-wisp--roam-start) #'ignore)
               ((symbol-function 'read-event)
                (lambda (&rest _)
                  (sleep-for 0.2)
                  (when moves (setq ptr (pop moves))) (pop events))))
       (should (equal (neomoon-wisp--under-pointer) "ag"))
       (neomoon-wisp-grab nil)
       (should (> (car (plist-get a :to)) 350))
       (should (eql (plist-get a :mv) 0))
       (should (neomoon-wisp--hits-p a (plist-get a :to)))
       (should (equal (plist-get w :to) '(500 . 400)))))))

(ert-deftest neomoon-wisp-flung-wisp-rests-where-it-can-be-grabbed ()
  "After a fling the hit test finds the wisp at its rest point."
  (neomoon-wisp-test--rest
   (let ((neomoon-wisp--origin (- (float-time) 100.0)) (neomoon-gpu-fx--lead 0.0))
     (neomoon-wisp--place w '(500.0 . 400.0))
     (neomoon-wisp--release w '(300.0 . 100.0))
     (plist-put w :hop (- (neomoon-wisp--now) 30.0))
     (let ((at (neomoon-wisp--drawn w)) (to (plist-get w :to)))
       (should (< (abs (- (car at) (car to))) 30))
       (should (neomoon-wisp--hits-p w to)))
     ;; grabbing it again: the held wisp has no carried speed left
     (should (plist-get w :kick))
     (neomoon-wisp--place w '(300.0 . 300.0))
     (should-not (plist-get w :kick))
     (should-not (plist-get w :vperp)))))

(ert-deftest neomoon-wisp-shader-reinstall-keeps-the-wisp-where-it-is ()
  "A reinstall restarts iTime; the wisps' clock and times follow, so no jump."
  (let* ((old (- (float-time) 100.0)) (neomoon-gpu-fx--lead 0.0)
         (neomoon-wisp--origin old) (neomoon-gpu-fx--origin old)
         (w (list :id "w" :slot 1 :from '(0 . 0) :to '(400 . 300) :mv 0 :mode 1 :rgb [1 1 1]
                  :hop (- (neomoon-wisp--now) 0.2)))
         (neomoon-wisp--wisps (list w)) (pushes 0)
         (since (- (neomoon-wisp--now) (plist-get w :hop))))
    (cl-letf (((symbol-function 'neomoon-wisp--set-all) (lambda (&rest _) (cl-incf pushes))))
      ;; Neomacs restarted the clock 90 s later than the old one began
      (setq neomoon-gpu-fx--origin (+ old 90.0))
      (neomoon-wisp--rebase 90.0)
      (should (= neomoon-wisp--origin neomoon-gpu-fx--origin))
      (should (= pushes 1))
      ;; the hop is as old on the new clock as it was on the old one
      (should (< (abs (- (- (neomoon-wisp--now) (plist-get w :hop)) since)) 0.01))
      (should (> (plist-get w :hop) 0.0)))))

(ert-deftest neomoon-wisp-held-then-idle-has-one-location ()
  "A wisp grabbed mid-flight and let go slowly is where Lisp and the shader both put it."
  (neomoon-wisp-test--rest
   (let ((neomoon-wisp--origin (- (float-time) 100.0)) (neomoon-gpu-fx--lead 0.0) (a nil))
     (plist-put w :from '(0 . 0))
     (plist-put w :mv 0)
     (plist-put w :hop (- (neomoon-wisp--now) 0.2))
     (cl-letf (((symbol-function 'neomoon-wisp--set-all)
                (lambda (alist) (setq a (cdr (assq 'a3 alist))))))
       (neomoon-wisp--place w '(200.0 . 200.0))
       (neomoon-wisp--release w '(1.0 . 1.0)))
     ;; the shader got from = to = (200 200); Lisp must read the same segment
     (should (equal (list (aref a 0) (aref a 1)) (list 200 200)))
     (let ((at (neomoon-wisp--path-at w (+ (plist-get w :hop) 0.5))))
       (should (< (abs (- (car at) 200)) 10))
       (should (< (abs (- (cdr at) 200)) 10)))
     (should-not (plist-get w :pos)))))

(ert-deftest neomoon-wisp-right-drag-off-a-wisp-swallows-the-moves ()
  "A right press off a wisp reads its moves and release: nothing echoes, nothing is left."
  (let ((events (list '(mouse-movement) '(mouse-movement) '(drag-mouse-3 nil)))
        (unread-command-events nil))
    (cl-letf (((symbol-function 'neomoon-wisp--under-pointer) (lambda () nil))
              ((symbol-function 'read-event) (lambda (&rest _) (pop events))))
      (neomoon-wisp-right-click '(down-mouse-3 nil))
      (should-not events)
      (should-not unread-command-events)))
  (let ((events (list '(mouse-movement) ?a)) (unread-command-events nil))
    (cl-letf (((symbol-function 'neomoon-wisp--under-pointer) (lambda () nil))
              ((symbol-function 'read-event) (lambda (&rest _) (pop events))))
      (neomoon-wisp-right-click '(down-mouse-3 nil))
      (should (equal unread-command-events '(?a))))))

(ert-deftest neomoon-wisp-right-click-off-a-wisp-does-nothing ()
  "Cal's rule: a right press off a wisp runs no hook, no menu, no default."
  (let (clicked talked)
    (cl-letf (((symbol-function 'neomoon-wisp--under-pointer) (lambda () nil)))
      (let ((neomoon-wisp-click-functions (list (lambda (_) (setq clicked t))))
            (neomoon-wisp-talk-functions (list (lambda (_) (setq talked t)))))
        (should-not (neomoon-wisp-right-click `(down-mouse-3 (,(selected-window) 1 (4 . 4) 0))))
        (should-not clicked)
        (should-not talked)))))

(ert-deftest neomoon-wisp-right-click-on-a-wisp-clicks-it ()
  (let (clicked)
    (cl-letf (((symbol-function 'neomoon-wisp--under-pointer) (lambda () "w")))
      (let ((neomoon-wisp-click-functions (list (lambda (id) (setq clicked id)))))
        (neomoon-wisp-right-click '(mouse-3 nil))
        (should-not clicked)
        (neomoon-wisp-right-click '(down-mouse-3 nil))
        (should (equal clicked "w"))))))

(ert-deftest neomoon-wisp-right-button-is-the-wisps-everywhere ()
  "Every area binds the button to the entry point, and the pre-command hook
takes it from any keymap under the pointer (a text property's menu, a mode's map)."
  (dolist (area neomoon-wisp--click-areas)
    (dolist (e '(down-mouse-3 mouse-3 drag-mouse-3))
      (should (eq (lookup-key global-map (if area (vector area e) (vector e)))
                  #'neomoon-wisp-right-click))))
  (should (memq #'neomoon-wisp--right-press pre-command-hook))
  (dolist (ev '((down-mouse-3 nil) (mouse-3 nil) (C-down-mouse-3 nil) (double-mouse-3 nil)))
    (let ((last-input-event ev) (this-command #'mouse-save-then-kill))
      (neomoon-wisp--right-press)
      (should (eq this-command #'neomoon-wisp-right-click))))
  (let ((last-input-event '(down-mouse-1 nil)) (this-command #'mouse-drag-region))
    (neomoon-wisp--right-press)
    (should (eq this-command #'mouse-drag-region))))

(ert-deftest neomoon-wisp-hit-follows-drawn-position ()
  "A wisp mid-flight is hit where it is drawn, not at its target."
  (let* ((neomoon-wisp--origin (- (float-time) 100.0)) (neomoon-gpu-fx--lead 0.0)
         (w (list :slot 0 :from '(0 . 0) :to '(400 . 0) :mv 0 :hop (- (neomoon-wisp--now) 0.2)))
         (at (neomoon-wisp--path-at w (neomoon-wisp--now))))
    (should (> (car at) 40.0))
    (should (< (car at) 360.0))
    (should (neomoon-wisp--hits-p w (cons (car at) (cdr at))))
    (should-not (neomoon-wisp--hits-p w '(400 . 0)))
    (should-not (neomoon-wisp--hits-p (plist-put (copy-sequence w) :fade 1) at))))

(ert-deftest neomoon-wisp-pointer-on-wisp-does-not-push ()
  "Within the catch radius the pointer does not push; farther it does."
  (let* ((neomoon-wisp--origin (- (float-time) 100.0)) (neomoon-gpu-fx--lead 0.0)
         (w (list :slot 0 :from '(200 . 200) :to '(200 . 200) :mv 0 :hop 0.0 :id "x"))
         (moved nil))
    (cl-letf (((symbol-function 'neomoon-wisp--move) (lambda (&rest _) (setq moved t)))
              ((symbol-function 'neomoon-wisp--retarget-from) (lambda (_) '(200 . 200))))
      (neomoon-wisp--push-away w '(220 . 200) (neomoon-wisp--now))
      (should-not moved)
      (neomoon-wisp--push-away w '(250 . 200) (neomoon-wisp--now) 100.0)
      (should-not moved)
      (neomoon-wisp--push-away w '(250 . 200) (neomoon-wisp--now) 900.0)
      (should moved))))

(ert-deftest neomoon-wisp-pack-carries-movement-and-stays-exact ()
  (let* ((w (list :rgb [1.0 1.0 1.0] :mode 3 :mv 4))
         (packed (neomoon-wisp--pack w)))
    (should (= (floor (/ packed 2097152)) 4))
    (should (< packed 16777216))                 ; exact in a float
    (should (= (mod (floor (/ packed 262144)) 4) 3))))

;;; Every agent is a wisp

(defmacro neomoon-wisp-test--agents (&rest body)
  "Run BODY with agents' events: no timers, no board, a file shown only at /tmp/seen.el."
  (declare (indent 0))
  `(neomoon-wisp-test--with calls
     (let ((neomoon-wisp--agents nil))
       (cl-letf (((symbol-function 'neomoon-sched-after-idle) #'ignore)
                 ((symbol-function 'neomoon-sched-cancel) #'ignore)
                 ((symbol-function 'neomoon-wisp--board-spot) (lambda (_) nil))
                 ((symbol-function 'neomoon-wisp--file-spot)
                  (lambda (file _) (and (equal file "/tmp/seen.el") '(300 . 200))))
                 ((symbol-function 'neomoon-wisp--eye-spot) (lambda (_) '(10 . 10)))
                 ((symbol-function 'neomoon-wisp--anchor) (lambda (_) '(100 . 100))))
         ,@body))))

(defun neomoon-wisp-test--agent (kind id &optional data)
  (neomoon-wisp-event (list :src "hook" :kind kind :key id :data data)))

(defun neomoon-wisp-test--w (id) (neomoon-wisp--find id))

(ert-deftest neomoon-wisp-subagent-comes-out-works-and-dives-green ()
  (neomoon-wisp-test--agents
    (neomoon-wisp-test--agent "agent.start" "a1" '(:agent_type "implementer"))
    (let ((w (neomoon-wisp-test--w "a1")))
      (should (plist-get w :agent))
      (should (= (plist-get w :mv) 2))                    ; flies out on a mission
      (should (= (aref (cdr (assq (intern (format "b%d" (plist-get w :slot))) calls)) 2)
                 (- -2.0 (plist-get w :born))))            ; fades in: -2 - start
      (should (<= (- -2.0 (plist-get w :born)) -2.0))
      (neomoon-wisp-test--agent "tool.start" "a1" '(:agent "a1" :tool "Edit" :file "/tmp/seen.el" :main nil))
      (should (= (plist-get w :mv) 3))                    ; works over the file
      (should (equal (plist-get w :to) '(300 . 200)))
      (should (plist-get w :pulse))                       ; a pulse per call
      (neomoon-wisp-test--agent "tool.start" "a1" '(:agent "a1" :tool "Bash" :file "" :main nil))
      (should (= (plist-get w :mv) 4))                    ; no window: circles instead
      (neomoon-wisp-test--agent "agent.end" "a1" '(:status "done"))
      (should (plist-get w :fade))
      (should (equal (plist-get w :rgb) (neomoon-wisp--colour 'neomoon-wisp-done)))
      (should-not (assoc "a1" neomoon-wisp--agents)))))

(ert-deftest neomoon-wisp-failed-subagent-fizzles-grey ()
  (neomoon-wisp-test--agents
    (neomoon-wisp-test--agent "agent.start" "a1")
    (neomoon-wisp-test--agent "agent.end" "a1" '(:status "failed"))
    (should (= (plist-get (neomoon-wisp-test--w "a1") :mode) 2))))

(ert-deftest neomoon-wisp-three-slots-most-active-win ()
  (neomoon-wisp-test--agents
    (dolist (id '("a1" "a2" "a3" "a4"))
      (neomoon-wisp-test--agent "agent.start" id))
    (should (= (length neomoon-wisp--wisps) 3))
    (should (null (neomoon-wisp-test--w "a4")))
    ;; the oldest, quiet agent gives way to a4's call
    (plist-put (neomoon-wisp-test--w "a1") :seen (- (float-time) 60))
    (neomoon-wisp-test--agent "tool.start" "a4" '(:agent "a4" :tool "Bash" :file "" :main nil))
    (should (plist-get (neomoon-wisp-test--w "a1") :fade))
    (let ((sweep-now (+ (neomoon-wisp--now) 100)))
      (cl-letf (((symbol-function 'neomoon-wisp--now) (lambda () sweep-now)))
        (neomoon-wisp--sweep)))
    (should (neomoon-wisp-test--w "a4"))
    (should (null (neomoon-wisp-test--w "a1")))))

(ert-deftest neomoon-wisp-role-session-is-a-wisp-but-the-manager-is-not-an-agent ()
  (neomoon-wisp-test--agents
    (cl-letf (((symbol-function 'claude-main-session-id) (lambda () "mgr")))
      (neomoon-wisp-test--agent "tool.start" "bolt-session" '(:agent "bolt-session" :tool "Read" :file "" :main t))
      (neomoon-wisp-test--agent "tool.start" "mgr" '(:agent "mgr" :tool "Read" :file "" :main t))
      (should (neomoon-wisp-test--w "bolt-session"))
      (should (plist-get (cdr (assoc "bolt-session" neomoon-wisp--agents)) :role))
      (should-not (assoc "mgr" neomoon-wisp--agents)))))

(defvar claude-board-role-dirs)

(defmacro neomoon-wisp-test--roles (&rest body)
  "Run BODY with agents' events and one role session, mechanic's \"bolt-sid\", in coral."
  (declare (indent 0))
  `(neomoon-wisp-test--agents
     (let ((neomoon-wisp--roles nil)
           (claude-board-role-dirs '((manager . "/m/") (mechanic . "/b/"))))
       (cl-letf (((symbol-function 'claude-board--role-file)
                  (lambda (role _) (if (eq role 'mechanic) "/b/p/bolt-sid.jsonl" "/m/mgr.jsonl")))
                 ((symbol-function 'neomoon-tools-role-colour)
                  (lambda (key) (and (equal key "mechanic") "#ff7f50")))
                 ((symbol-function 'color-name-to-rgb)
                  (lambda (c &rest _) (and (equal c "#ff7f50") '(1.0 0.5 0.3))))
                 ((symbol-function 'claude-main-session-id) (lambda () "mgr")))
         ,@body))))

(ert-deftest neomoon-wisp-role-session-without-main-gets-its-role-colour-and-stays ()
  (neomoon-wisp-test--roles
    ;; an older image: no :main, no :line
    (neomoon-wisp-test--agent "tool.start" "bolt-sid" '(:agent "bolt-sid" :tool "Bash" :file ""))
    (let ((w (neomoon-wisp-test--w "bolt-sid")))
      (should (equal (plist-get w :role) "mechanic"))
      (should (equal (plist-get w :rgb) [1.0 0.5 0.3]))
      (should-not (assoc "mgr" neomoon-wisp--agents))
      ;; it never gives way to an agent, however quiet
      (plist-put w :seen (- (float-time) 60))
      (dolist (id '("a1" "a2" "a3")) (neomoon-wisp-test--agent "agent.start" id))
      (neomoon-wisp-test--agent "tool.start" "a3" '(:agent "a3" :tool "Bash" :file "" :main :false))
      (should-not (plist-get w :fade))
      ;; quiet past the role idle: it rests, it does not fade
      (plist-put w :seen (- (float-time) (* 2 neomoon-wisp--idle)))
      (neomoon-wisp--sweep)
      (should-not (plist-get w :fade))
      (should (plist-get w :resting))
      (should (equal (plist-get w :to) '(100 . 100)))      ; glides to its board row
      ;; its session ends (primary false reads as :false): it leaves, not the manager's
      (neomoon-wisp-event (list :src "hook" :kind "session.end" :key "bolt-sid"
                                :data '(:role "mechanic" :primary :false :code 0)))
      (should (plist-get w :fade)))))

(ert-deftest neomoon-wisp-role-subagent-is-small-tinted-and-sparks-from-its-role ()
  (neomoon-wisp-test--roles
    (neomoon-wisp-test--agent "agent.start" "sub1" '(:agent_type "general-purpose" :session "bolt-sid"))
    (let ((bolt (neomoon-wisp-test--w "bolt-sid"))
          (sub (neomoon-wisp-test--w "sub1")))
      (should bolt)                                         ; the parent comes out with it
      (should (plist-get sub :small))
      (should-not (plist-get sub :role))
      (should (equal (plist-get sub :rgb) (neomoon-wisp--tint (plist-get bolt :rgb))))
      (should (equal (plist-get bolt :to) (plist-get sub :to))) ; the spark flies to the newcomer
      (should (plist-get bolt :pulse))
      ;; the small bit rides on the packed colour of slots 0 to 2
      (should (= (% (floor (neomoon-wisp--pack sub) 1048576) 2) 1))
      (should (= (% (floor (neomoon-wisp--pack bolt) 1048576) 2) 0))
      ;; by default a faint thread runs to the parent's own slot, never just the nearest
      (should (plist-get sub :thread))
      (let ((code (% (floor (neomoon-wisp--pack sub) 65536) 4)))
        (should (= (nth (1- code) (remq (plist-get sub :slot) (list 0 1 2 3))) (plist-get bolt :slot))))
      (should (= (% (floor (neomoon-wisp--pack bolt) 65536) 4) 0)))))

(ert-deftest neomoon-wisp-role-sets-its-subagents-look ()
  "A role's `subagents' entry names them, sizes them and cuts or keeps the thread."
  (neomoon-wisp-test--roles
    (cl-letf (((symbol-function 'neomoon-tools-role-subagents)
               (lambda (key)
                 (pcase key
                   ("manager" '((name . "sparks")))
                   ("mechanic" '((size . "normal") (thread . :json-false)))))))
      (neomoon-wisp-test--agent "agent.start" "sub1" '(:agent_type "general-purpose" :session "bolt-sid"))
      (neomoon-wisp-test--agent "agent.start" "sub2" '(:agent_type "general-purpose" :session "mgr"))
      (let ((a (neomoon-wisp-test--w "sub1")) (b (neomoon-wisp-test--w "sub2")))
        (should-not (plist-get a :small))
        (should-not (plist-get a :thread))
        (should (plist-get b :small))                     ; the neutral defaults
        (should (plist-get b :thread))
        (should (equal (plist-get b :sub-name) "sparks"))
        (should (equal (plist-get b :rgb)
                       (neomoon-wisp--tint (neomoon-wisp--colour 'neomoon-wisp-manager))))))))

(ert-deftest neomoon-wisp-main-false-is-no-role-session ()
  (neomoon-wisp-test--roles
    (neomoon-wisp-test--agent "tool.start" "a1" '(:agent "a1" :tool "Bash" :file "" :main :false))
    (should-not (plist-get (cdr (assoc "a1" neomoon-wisp--agents)) :role))
    (should-not (neomoon-wisp--manager-turn-p
                 (list :kind "tool.start" :key "a1" :data '(:agent "a1" :main :false))))
    ;; the manager's call without :main (an older image) is still the manager's
    (should (neomoon-wisp--manager-turn-p (list :kind "tool.start" :key "mgr" :data '(:agent "mgr"))))))

(ert-deftest neomoon-wisp-manager-speaks-beside-the-message-while-text-arrives ()
  (neomoon-wisp-test--rest
    (let ((neomoon-wisps t) (neomoon-wisp-manager t) (neomoon-wisp--spoken 0) (neomoon-wisp--grown 0)
          (neomoon-wisp-whimsy nil)
          (after nil) (glow nil) (buf (generate-new-buffer " wisp-write")))
      (unwind-protect
          (with-current-buffer buf
            (insert "Hello there, this is a reply")
            (cl-letf (((symbol-function 'neomoon-wisp--gpu-p) (lambda () t))
                      ((symbol-function 'neomoon-wisp--windows) (lambda () '(win)))
                      ((symbol-function 'window-buffer) (lambda (_) buf))
                      ((symbol-function 'neomoon-wisp--at) (lambda (_ _) '(900 . 300)))
                      ((symbol-function 'neomoon-wisp--roam-start) #'ignore)
                      ((symbol-function 'neomoon-wisp--set-all) #'ignore)
                      ((symbol-function 'neomoon-wisp--manager-cancel) #'ignore)
                      ((symbol-function 'neomoon-wisp--trail-show)
                       (lambda (b &rest _) (push (with-current-buffer b neomoon-wisp--trail-region) glow)))
                      ((symbol-function 'neomoon-sched-after-idle) (lambda (&rest a) (push a after))))
              (neomoon-wisp--speak 'streaming "Hel")
              (should (= neomoon-wisp--grown 3))
              (should (neomoon-wisp-touch buf (point-max) 20))
              (should (equal (plist-get w :to) '(900 . 300)))      ; at the end of the text
              (should (plist-get w :speaking))
              (should (equal (car glow) '(20 . 29)))                ; the new text glows
              (should (= (length (seq-filter (lambda (a) (string-prefix-p "wisp-quill" (format "%s" (nth 2 a)))) after)) 1))
              (let ((pulse (plist-get w :pulse)))
                (should-not (neomoon-wisp-touch buf (point-max) 20)) ; too soon
                (should (equal pulse (plist-get w :pulse)))
                (should (neomoon-wisp-touch buf (point-max)))       ; a tool row: a hop, not limited
                (setq after nil)
                (plist-put w :touched (- (float-time) 1.0))
                (should (neomoon-wisp-touch buf (point-max) 20)))
              (neomoon-wisp--speak 'done "Hello there")
              (should (seq-find (lambda (a) (eq (nth 2 a) 'wisp-manager-home)) after))))
        (kill-buffer buf)))))

(require 'claude-transcript-stream)
(ert-deftest neomoon-wisp-thinking-row-brings-the-wisp ()
  (neomoon-wisp-test--rest
    (let ((neomoon-wisps t) (neomoon-wisp-manager t) (touched nil)
          (claude-transcript-stream--state 'streaming) (claude-transcript-stream--tool "")
          (buf (generate-new-buffer " wisp-think")))
      (unwind-protect
          (with-current-buffer buf
            (insert "text\n" (propertize " \n" 'claude-transcript-thinking t))
            (cl-letf (((symbol-function 'claude-transcript--main-buffer-p) #'always)
                      ((symbol-function 'neomoon-wisp-touch)
                       (lambda (_b pos &rest _) (push pos touched))))
              (neomoon-wisp--stream-drawn)
              (should (equal touched (list (1- (point-max)))))
              (cl-letf (((symbol-function 'neomoon-wisp--gpu-p) #'ignore))
                (should-not (neomoon-wisp--thinking-p)))))
        (kill-buffer buf)))))

(ert-deftest neomoon-wisp-reads-a-sent-message-until-the-reply-streams ()
  (neomoon-wisp-test--rest
    (let ((neomoon-wisps t) (neomoon-wisp-manager t) (moves nil) (sched nil)
          (neomoon-wisp--spoken 0) (neomoon-wisp--grown 0)
          (buf (generate-new-buffer " wisp-read")))
      (unwind-protect
          (with-current-buffer buf
            (insert (make-string 100 ?a))
            (cl-letf (((symbol-function 'claude-transcript--main-buffer-p) (lambda () t))
                      ((symbol-function 'neomoon-wisp--gpu-p) (lambda () t))
                      ((symbol-function 'neomoon-wisp--windows) (lambda () '(win)))
                      ((symbol-function 'window-buffer) (lambda (_) buf))
                      ((symbol-function 'neomoon-wisp--at) (lambda (_ _) '(900 . 300)))
                      ((symbol-function 'neomoon-wisp--roam-start) #'ignore)
                      ((symbol-function 'neomoon-wisp--manager-cancel) #'ignore)
                      ((symbol-function 'neomoon-wisp--manager-roam) #'ignore)
                      ((symbol-function 'neomoon-wisp--move)
                       (lambda (_w to &rest _) (push to moves)))
                      ((symbol-function 'neomoon-sched-after-idle)
                       (lambda (_s _f name &rest _) (push name sched))))
              (neomoon-wisp--read '((1 . 101)))
              (let ((w (neomoon-wisp--find neomoon-wisp--manager-id)))
                (should (plist-get w :reading))
                (should (equal moves '((900 . 290))))
                (should (memq 'wisp-read-step sched))
                (should (memq 'wisp-read-limit sched))
                (neomoon-wisp--speak 'streaming "Hi")
                (should-not (plist-get w :reading)))
              ;; with reduced motion nothing reads
              (setq moves nil)
              (let ((neomoon-neomacs-fx nil))
                (cl-letf (((symbol-function 'neomoon-wisp--gpu-p) (lambda () nil)))
                  (neomoon-wisp--read '((1 . 101)))
                  (should-not moves)))))
        (kill-buffer buf)))))

(ert-deftest neomoon-wisp-whole-reply-sweeps-and-streamed-one-does-not ()
  (let ((touches nil) (neomoon-wisps t) (neomoon-wisp--wrote-at 0.0)
        (buf (generate-new-buffer " wisp-sweep")))
    (unwind-protect
        (with-current-buffer buf
          (insert (make-string 100 ?a))
          (cl-letf (((symbol-function 'claude-transcript--main-buffer-p) (lambda () t))
                    ((symbol-function 'neomoon-sched-after-idle) (lambda (_s f &rest _) (funcall f)))
                    ((symbol-function 'neomoon-wisp-touch)
                     (lambda (_b pos beg &rest _) (push (cons beg pos) touches) t)))
            (neomoon-wisp--entered '((1 . 101)))
            (should (= (length touches) neomoon-wisp--reply-steps))
            (should (equal (car (last touches)) '(1 . 21)))   ; first step runs first
            (should (equal (car touches) '(81 . 101)))        ; ends at the text's end
            (setq touches nil neomoon-wisp--wrote-at (float-time))
            (neomoon-wisp--entered '((1 . 101)))
            (should-not touches)))
      (kill-buffer buf))))

(ert-deftest neomoon-wisp-ink-segments-are-gpu-glows-lit-in-turn ()
  (let ((buf (generate-new-buffer " wisp-ink")) (added nil))
    (unwind-protect
        (with-current-buffer buf
          (insert (make-string 300 ?a))
          (cl-letf (((symbol-function 'get-buffer-window-list) (lambda (&rest _) '(win)))
                    ((symbol-function 'neomoon-region-fx-available-p) (lambda () t))
                    ((symbol-function 'neomoon-region-fx-rect) (lambda (_w a b _tight) (list a 0 (- b a) 10)))
                    ((symbol-function 'neomoon-region-fx-add) (lambda (&rest a) (push a added) t))
                    ((symbol-function 'neomoon-wisp--trail-blend) (lambda (&rest _) "#445566"))
                    ((symbol-function 'neomoon-sched-after-idle) #'ignore))
            (neomoon-wisp--ink-start buf 1 301 (vector 0.9 0.4 0.6))
            (should (= (length added) 4))
            (let ((delays (mapcar (lambda (a) (plist-get (cdddr a) :delay)) (reverse added))))
              (should (equal delays (list 0.0 (* 1 neomoon-wisp--ink-step) (* 2 neomoon-wisp--ink-step)
                                          (* 3 neomoon-wisp--ink-step)))))
            (should neomoon-wisp--ink-gpu)
            ;; the overlays stay but paint no faces
            (neomoon-wisp--ink-step buf (vector 0.9 0.4 0.6) 2 4)
            (should-not (overlay-get (car neomoon-wisp--ink-overlays) 'face))
            (neomoon-wisp--ink-step buf (vector 0.9 0.4 0.6) 7 4)
            (should-not neomoon-wisp--ink-gpu)))
      (kill-buffer buf))))

(ert-deftest neomoon-wisp-ink-sweeps-without-moving-text-and-cleans-up ()
  (let ((buf (generate-new-buffer " wisp-ink")) (queued nil))
    (unwind-protect
        (with-current-buffer buf
          (insert (make-string 300 ?a))
          (cl-letf (((symbol-function 'get-buffer-window-list) (lambda (&rest _) '(win)))
                    ((symbol-function 'neomoon-wisp--trail-blend) (lambda (&rest _) "#445566"))
                    ((symbol-function 'neomoon-sched-after-idle) (lambda (&rest a) (push a queued))))
            (neomoon-wisp--ink-start buf 1 301 (vector 0.9 0.4 0.6))
            (should (= (length neomoon-wisp--ink-overlays) 4)) ; four segments, nothing inline
            (should (= (overlay-start (car neomoon-wisp--ink-overlays)) 141)) ; only the last 160 chars
            (should (overlay-get (car neomoon-wisp--ink-overlays) 'face))
            (should-not (overlay-get (nth 3 neomoon-wisp--ink-overlays) 'face)) ; not yet wet
            (dotimes (i 3) (neomoon-wisp--ink-step buf (vector 0.9 0.4 0.6) (1+ i) 4))
            (should (overlay-get (nth 3 neomoon-wisp--ink-overlays) 'face))
            (should-not (seq-some (lambda (o) (or (overlay-get o 'after-string) (overlay-get o 'display)))
                                  neomoon-wisp--ink-overlays))
            (neomoon-wisp--ink-step buf (vector 0.9 0.4 0.6) 7 4)
            (should-not neomoon-wisp--ink-overlays)))      ; zero left when done
      (kill-buffer buf))))

(ert-deftest neomoon-wisp-pulses-with-its-board-row ()
  (neomoon-wisp-test--agents
    (neomoon-wisp-test--agent "agent.start" "a1" '(:agent_type "implementer"))
    (let ((w (neomoon-wisp-test--w "a1")))
      (plist-put w :pulse nil)
      (neomoon-wisp-row-pulse '(:id "agent-a2"))
      (should-not (plist-get w :pulse))
      (neomoon-wisp-row-pulse '(:id "agent-a1"))
      (should (plist-get w :pulse)))))

(ert-deftest neomoon-wisp-edit-trail-glows-changed-lines-and-fades ()
  (let ((file (make-temp-file "wisp-trail" nil ".el" "a\nb\nc\nd\n"))
        (neomoon-wisps t) (neomoon-wisp-edit-trails t) (neomoon-wisp--wisps nil)
        (timers nil))
    (cl-letf (((symbol-function 'neomoon-sched-after-idle)
               (lambda (_s fn name &rest _) (push (cons name fn) timers)))
              ((symbol-function 'neomoon-sched-cancel) #'ignore))
      (let ((buf (find-file-noselect file)))
        (unwind-protect
            (save-window-excursion
              (set-window-buffer (selected-window) buf)
              (neomoon-wisp-event (list :kind "tool.start" :key "a1"
                                        :data (list :agent "a1" :tool "Edit" :file file)))
              (should (memq 'neomoon-wisp--trail-change (buffer-local-value 'after-change-functions buf)))
              (with-current-buffer buf
                (goto-char (point-min)) (forward-line 1) (insert "x"))
              (neomoon-wisp--trail-show buf)
              (with-current-buffer buf
                (should (= (length neomoon-wisp--trail-overlays) 1))
                (should (= (overlay-start (car neomoon-wisp--trail-overlays)) 3)))
              ;; each step repaints, the last removes the glow
              (dotimes (_ (1+ (length neomoon-wisp--trail-alphas)))
                (funcall (cdr (assoc (format "wisp-trail-%s" (buffer-name buf)) timers))))
              (with-current-buffer buf (should-not neomoon-wisp--trail-overlays)))
          (with-current-buffer buf (set-buffer-modified-p nil))
          (kill-buffer buf) (delete-file file))))))

(ert-deftest neomoon-wisp-edit-trail-is-a-gpu-region-effect-when-one-can-be-drawn ()
  (let ((file (make-temp-file "wisp-trail" nil ".el" "a\nb\nc\nd\n"))
        (neomoon-wisps t) (neomoon-wisp--wisps nil) (added nil))
    (cl-letf (((symbol-function 'neomoon-sched-after-idle) #'ignore)
              ((symbol-function 'neomoon-sched-cancel) #'ignore)
              ((symbol-function 'neomoon-region-fx-rect)
               (lambda (_win beg end) (list 0 (* 10 beg) 80 (* 10 (- end beg -1)))))
              ((symbol-function 'neomoon-region-fx-add)
               (lambda (&rest args) (push args added) t)))
      (let ((buf (find-file-noselect file)))
        (unwind-protect
            (save-window-excursion
              (set-window-buffer (selected-window) buf)
              (with-current-buffer buf
                (setq neomoon-wisp--trail-rgb [1.0 0.0 0.0] neomoon-wisp--trail-region '(3 . 6)))
              (neomoon-wisp--trail-show buf)
              (should (= (length added) 1))
              (pcase-let ((`(,kind ,rect ,rgb . ,props) (car added)))
                (should (eq kind 'glow))
                (should (equal rect '(0 30 80 30)))     ; from b to the last character of the change
                (should (equal rgb [1.0 0.0 0.0]))
                (should (= (plist-get props :strength) (car neomoon-wisp--trail-alphas)))
                (should (= (plist-get props :duration) (length neomoon-wisp--trail-alphas))))
              (with-current-buffer buf (should-not neomoon-wisp--trail-overlays)))
          (kill-buffer buf) (delete-file file))))))

(ert-deftest neomoon-wisp-edit-trail-off-or-other-tool-arms-nothing ()
  (let ((file (make-temp-file "wisp-trail" nil ".el" "a\n")) (neomoon-wisps t))
    (let ((buf (find-file-noselect file)))
      (unwind-protect
          (save-window-excursion
            (set-window-buffer (selected-window) buf)
            (let ((neomoon-wisp-edit-trails nil))
              (neomoon-wisp--trail-arm (list :data (list :tool "Edit" :file file))))
            (neomoon-wisp--trail-arm (list :data (list :tool "Read" :file file)))
            (should-not (memq 'neomoon-wisp--trail-change
                              (buffer-local-value 'after-change-functions buf))))
        (kill-buffer buf) (delete-file file)))))

(ert-deftest neomoon-wisp-handoff-spark-arcs-to-the-new-agents-wisp ()
  (dolist (on '(t nil))
    (neomoon-wisp-test--agents
      (let ((neomoon-wisp-manager t) (neomoon-wisp-handoff-sparks on)
            (neomoon-wisp--frame (selected-frame)))
        (neomoon-wisp-event (neomoon-wisp-test--tool "tool.start"))
        (let ((m (neomoon-wisp--find neomoon-wisp--manager-id)))
          (cl-letf (((symbol-function 'neomoon-sched-next-time) #'ignore))
            (neomoon-wisp-event (list :kind "agent.start" :key "a1" :data '(:agent "a1"))))
          (if on
              (progn (should (equal (plist-get m :to) '(100 . 100)))   ; the agent's anchor
                     (should (plist-get m :pulse)))
            (should-not (equal (plist-get m :to) '(100 . 100)))))))))

(defvar claude-approve--pending)
(defvar claude-approve--waiting)

(ert-deftest neomoon-wisp-asker-hovers-at-the-cursor-until-answered ()
  (neomoon-wisp-test--with calls
    (setq neomoon-wisp-manager t)
    (let ((neomoon-wisp-ask-at-cursor t) (claude-approve--pending '(((id . "r1") (tool . "Bash"))))
          (claude-approve--waiting nil) (neomoon-wisp--asker nil) (timers nil))
      (cl-letf (((symbol-function 'neomoon-sched-after-idle) #'ignore)
                ((symbol-function 'neomoon-sched-every)
                 (lambda (_s fn name &rest _) (push (cons name fn) timers)))
                ((symbol-function 'neomoon-sched-next-time) (lambda (n) (assq n timers)))
                ((symbol-function 'neomoon-sched-cancel)
                 (lambda (n) (setq timers (assq-delete-all n timers))))
                ((symbol-function 'neomoon-wisp--roam-start) #'ignore)
                ((symbol-function 'neomoon-wisp--ask-spot) (lambda () '(240 . 120))))
        (neomoon-wisp--ask-sync)
        (let ((w (neomoon-wisp--find neomoon-wisp--manager-id)))
          (should (plist-get w :ask))
          (should (equal (plist-get w :to) '(240 . 120)))
          (should (plist-get w :pulse))
          (should (assq 'wisp-ask timers))
          (setq claude-approve--pending nil)
          (neomoon-wisp--ask-sync)
          (should-not (plist-get w :ask))
          (should-not (assq 'wisp-ask timers)))))))

;; A frame the wisps remembered is deleted: the wander tick must not signal.
(ert-deftest neomoon-wisp-wander-survives-a-dead-frame ()
  (neomoon-wisp-test--with calls
    (let* ((dead (make-symbol "dead-frame"))
           (live (selected-frame))
           (neomoon-wisp--frame dead)
           (w (list :id "a" :mode 0)))
      (cl-letf (((symbol-function 'frame-live-p) (lambda (f) (eq f live)))
                ((symbol-function 'neomoon-wisp--graphic-frame) (lambda () live))
                ((symbol-function 'neomoon-wisp--find) (lambda (_) w))
                ((symbol-function 'neomoon-wisp--push) #'ignore)
                ((symbol-function 'neomoon-wisp--now) (lambda () 0))
                ((symbol-function 'neomoon-wisp--at) (lambda (&rest _) '(10 . 10))))
        (neomoon-wisp--agent-wander "a")
        (should (eq neomoon-wisp--frame live))))))

(ert-deftest neomoon-wisp-hop-response-anticipates-overshoots-and-settles ()
  (dotimes (slot 4)
    (should (< (abs (neomoon-wisp--hop-fraction slot 0.0)) 1e-9))
    (should (< (neomoon-wisp--hop-fraction slot 0.015) 0.0)) ; anticipation: a step back first
    (should (> (apply #'max (cl-loop for s from 0.0 to 0.9 by 0.01
                                     collect (neomoon-wisp--hop-fraction slot s)))
               1.02))                                        ; a little overshoot
    (should (< (abs (- 1.0 (neomoon-wisp--hop-fraction slot 1.6))) 0.02))))

(ert-deftest neomoon-wisp-retarget-starts-where-the-wisp-is ()
  (let ((w (list :id "x" :slot 0 :to '(200 . 100) :from '(100 . 100) :hop 10.0 :mv 0)))
    (cl-letf (((symbol-function 'neomoon-wisp--now) (lambda () 10.3)))
      (should-not (equal (neomoon-wisp--retarget-from w) '(200 . 100))))
    ;; settled, the hop is at its target plus the small drift
    (cl-letf (((symbol-function 'neomoon-wisp--now) (lambda () 12.0)))
      (let ((p (neomoon-wisp--retarget-from w)))
        (should (< (abs (- (car p) 200)) 6.0))
        (should (< (abs (- (cdr p) 100)) 6.0))))))

(ert-deftest neomoon-wisp-stays-inside-the-frame ()
  "An anchor at the frame's edge: no movement's meander, detour or overshoot takes the
wisp off screen, and a move's target outside the frame lands at its edge."
  (cl-letf (((symbol-function 'neomoon-wisp--frame-size) (lambda () '(800 . 600)))
            ((symbol-function 'neomoon-wisp--push) #'ignore))
    (dolist (mv '(0 1 2 3 4 5 6))
      (let ((w (list :id "x" :slot 1 :to '(790 . 590) :from '(10 . 10) :hop 0.0 :mv mv :mode 1)))
        (cl-loop for tm from 0.0 to 60.0 by 0.25
                 do (let ((p (neomoon-wisp--path-at w tm)))
                      (should (<= 16.0 (car p) 784.0))
                      (should (<= 16.0 (cdr p) 584.0))))))
    (let ((w (list :id "x" :slot 1 :to '(400 . 300) :hop 0 :mv 0 :mode 1)))
      (cl-letf (((symbol-function 'neomoon-wisp--now) (lambda () 5.0)))
        (neomoon-wisp--move w '(2000 . -40))
        (should (equal (plist-get w :to) '(784 . 16)))))))

(defun neomoon-wisp-test--dist (a b)
  (sqrt (+ (expt (- (car a) (car b)) 2) (expt (- (cdr a) (cdr b)) 2))))

(ert-deftest neomoon-wisp-new-flight-starts-at-the-shaders-position ()
  "Whatever the wisp was doing, the next move's path begins where the last one had it."
  (dolist (mv '(0 1 2 3 4 5 6))
    (dolist (slot '(0 3))
      (dolist (dt '(0.05 0.3 1.0 2.5 7.0 40.0))
        (let* ((now 100.0)
               (w (list :id "x" :slot slot :to '(400 . 300) :from '(120 . 80) :hop now :mv mv :mode 1)))
          (cl-letf (((symbol-function 'neomoon-wisp--now) (lambda () (+ now dt)))
                    ((symbol-function 'neomoon-wisp--push) #'ignore))
            (let ((here (neomoon-wisp--path-at w (+ now dt))))
              (neomoon-wisp--move w '(50 . 500) 6)
              (should (< (neomoon-wisp-test--dist (plist-get w :from) here) 1e-6))
              ;; the new path at its first instant is that same place
              (should (< (neomoon-wisp-test--dist (neomoon-wisp--path-at w (+ now dt)) here) 1e-6)))))))))

(ert-deftest neomoon-wisp-paths-move-continuously ()
  "No movement jumps: a 10 ms step moves the wisp at most 40 px (a 500 px flight peaks near 3000 px/s)."
  (dolist (mv '(0 2 3 4 5 6))
    (let ((w (list :id "x" :slot 1 :to '(600 . 200) :from '(100 . 100) :hop 50.0 :mv mv :mode 1)))
      (cl-loop for tm from 50.0 to 90.0 by 0.01
               do (should (< (neomoon-wisp-test--dist (neomoon-wisp--path-at w tm)
                                                      (neomoon-wisp--path-at w (+ tm 0.01)))
                             40.0))))))

(ert-deftest neomoon-wisp-a-move-never-leaves-movement-1 ()
  "Movement 1 starts at its anchor, so a move turns it into the glide (6)."
  (let ((w (list :id "x" :slot 0 :to '(10 . 10) :hop 1.0 :mv 1)))
    (cl-letf (((symbol-function 'neomoon-wisp--now) (lambda () 2.0))
              ((symbol-function 'neomoon-wisp--push) #'ignore))
      (neomoon-wisp--move w '(200 . 200))
      (should (eql (plist-get w :mv) 6)))))

(ert-deftest neomoon-wisp-a-move-stamps-its-cause-in-a-ring-of-ten ()
  (let ((w (list :id "x" :slot 0 :to '(10 . 10) :hop 1.0 :mv 0)))
    (cl-letf (((symbol-function 'neomoon-wisp--now) (lambda () 2.0))
              ((symbol-function 'neomoon-wisp--push) #'ignore))
      (neomoon-wisp--because 'work "editing foo.el:120" (neomoon-wisp--move w '(200 . 200)))
      (should (equal (plist-get w :cause) '(work . "editing foo.el:120")))
      ;; a move nobody explained still says something; a repeat only counts up
      (neomoon-wisp--move w '(1 . 1))
      (should (eq (car (plist-get w :cause)) 'move))
      (neomoon-wisp--move w '(2 . 2))
      (should (= (plist-get (car (plist-get w :causes)) :n) 2))
      (dotimes (i 15) (neomoon-wisp-cause w 'x (format "n%d" i)))
      (should (= (length (plist-get w :causes)) neomoon-wisp-cause-ring-size))
      (should (equal (plist-get (car (plist-get w :causes)) :text) "n14")))))

(ert-deftest neomoon-wisp-causes-are-appended-to-the-log-once-each ()
  (let ((file (make-temp-file "wisp-why")) (w (list :id "x" :slot 0 :to '(1 . 1) :mv 3)))
    (unwind-protect
        (let ((neomoon-wisp-cause-log-file file))
          (neomoon-wisp-cause w 'speak "streaming reply")
          (neomoon-wisp-cause w 'speak "streaming reply")
          (neomoon-wisp-cause w 'pointer "push away")
          (let ((lines (split-string (with-temp-buffer (insert-file-contents file) (buffer-string)) "\n" t)))
            (should (= (length lines) 2))
            (should (equal (gethash "cause" (json-parse-string (car lines))) "speak"))
            (should (equal (gethash "text" (json-parse-string (cadr lines))) "push away"))))
      (delete-file file))))

(ert-deftest neomoon-wisp-shader-edges-are-ascending ()
  "WGSL's smoothstep needs edge0 < edge1; a reversed pair is a shader error."
  (let ((case-fold-search nil) (pos 0))
    (while (string-match "smoothstep(\\([-0-9.]+\\), \\([-0-9.]+\\)," neomoon-wisp--shader pos)
      (should (< (string-to-number (match-string 1 neomoon-wisp--shader))
                 (string-to-number (match-string 2 neomoon-wisp--shader))))
      (setq pos (match-end 0)))))

(ert-deftest neomoon-wisp-exit-kind-maps-codes ()
  (should (eq (neomoon-wisp--exit-kind 0) 'clean))
  (should (eq (neomoon-wisp--exit-kind "75") 'clean))
  (should (eq (neomoon-wisp--exit-kind 1) 'error))
  (dolist (c '(143 137 15 9)) (should (eq (neomoon-wisp--exit-kind c) 'snuff)))
  (should (eq (neomoon-wisp--exit-kind nil) 'unknown))
  (should (eq (neomoon-wisp--exit-kind "x") 'unknown)))

(ert-deftest neomoon-wisp-session-end-shows-the-exit ()
  (neomoon-wisp-test--agents
    (dolist (c '(("a1" 0) ("a2" 2) ("a3" 143)))
      (neomoon-wisp-test--agent "agent.start" (car c)))
    (neomoon-wisp-test--agent "session.end" "a1" '(:code 0))
    (neomoon-wisp-test--agent "session.end" "a2" '(:code 2))
    (neomoon-wisp-test--agent "session.end" "a3" '(:code 143))
    (let ((ok (neomoon-wisp-test--w "a1")) (bad (neomoon-wisp-test--w "a2"))
          (kill (neomoon-wisp-test--w "a3")))
      (should (equal (plist-get ok :rgb) (neomoon-wisp--colour 'neomoon-wisp-done)))
      (should (plist-get ok :pulse))
      (should (= (plist-get bad :mode) 2))
      (should (equal (plist-get bad :rgb) (neomoon-wisp--colour 'neomoon-wisp-exit-error)))
      (should (= (plist-get kill :mode) 1))
      (should (< (plist-get kill :fade) (neomoon-wisp--now))))))   ; already burning down: quick

(ert-deftest neomoon-wisp-unknown-exit-and-cancelled-task ()
  (neomoon-wisp-test--agents
    (neomoon-wisp-test--agent "agent.start" "a1")
    (neomoon-wisp-test--agent "agent.start" "a2")
    (neomoon-wisp-test--agent "session.end" "a1" nil)
    (should (= (plist-get (neomoon-wisp-test--w "a1") :mode) 1))
    (should-not (plist-get (neomoon-wisp-test--w "a1") :pulse))
    (neomoon-wisp-test--agent "task.end" "agent-a2" '(:kind "agent" :state "failed" :result (:cancelled t)))
    (should (= (plist-get (neomoon-wisp-test--w "a2") :mode) 1))))

(ert-deftest neomoon-wisp-resize-pushes-and-bounces ()
  (let ((moves nil) (neomoon-wisp--held nil)
        (neomoon-wisp--wisps (list (list :id "a" :slot 0 :to '(970 . 100))
                                   (list :id "b" :slot 1 :to '(200 . 100))
                                   (list :id "c" :slot 2 :to '(500 . 100) :fade 1.0)))
        (neomoon-wisp--size-before '(1000 . 800)))
    (cl-letf (((symbol-function 'neomoon-wisp--frame-size) (lambda () '(600 . 800)))
              ((symbol-function 'neomoon-wisp--retarget-from) (lambda (w) (plist-get w :to)))
              ((symbol-function 'neomoon-wisp--move)
               (lambda (w to &rest _) (push (cons (plist-get w :id) to) moves))))
      (neomoon-wisp--resized)
      (should (= (length moves) 2))        ; one move each, the fading one is left
      (should-not neomoon-wisp--size-before)
      ;; the wisp past the new wall bounces back in, off the wall
      (should (<= (car (alist-get "a" moves nil nil #'equal)) 584))
      ;; the one far from the wall only gets the air wobble (at most 60 px)
      (should (< (abs (- (car (alist-get "b" moves nil nil #'equal)) 200)) 61)))))

(ert-deftest neomoon-wisp-resize-hop-is-the-niri-spring ()
  (let ((neomoon-wisp-resize-damping 0.8) (neomoon-wisp-resize-stiffness 600))
    (should (< (abs (- (car (neomoon-wisp--resize-spring)) 24.4949)) 1e-3))
    (should (= (cdr (neomoon-wisp--resize-spring)) 0.8))
    ;; from rest, no anticipation, settles within 0.4 s, slot-independent
    (should (>= (neomoon-wisp--hop-fraction 0 0.01 t) 0.0))
    (should (< (abs (- 1.0 (neomoon-wisp--hop-fraction 3 0.4 t))) 0.02))
    (should (= (neomoon-wisp--hop-fraction 0 0.1 t) (neomoon-wisp--hop-fraction 3 0.1 t))))
  (let ((neomoon-wisp-resize-stiffness 100))
    (should (= (car (neomoon-wisp--resize-spring)) 10.0))))

(ert-deftest neomoon-wisp-resize-moves-with-the-spring-only-for-hops ()
  (let (moves (neomoon-wisp--held nil)
        (neomoon-wisp--wisps (list (list :id "h" :slot 0 :to '(100 . 100))
                                   (list :id "w" :slot 1 :to '(100 . 100) :mv 6)))
        (neomoon-wisp--size-before '(1000 . 800)))
    (cl-letf (((symbol-function 'neomoon-wisp--frame-size) (lambda () '(900 . 800)))
              ((symbol-function 'neomoon-wisp--retarget-from) (lambda (w) (plist-get w :to)))
              ((symbol-function 'neomoon-wisp--move)
               (lambda (w _to &optional mv) (push (cons (plist-get w :id) mv) moves))))
      (neomoon-wisp--resized)
      (should (eq (alist-get "h" moves nil nil #'equal) 7))
      (should-not (alist-get "w" moves nil nil #'equal)))))

(ert-deftest neomoon-wisp-resize-hop-ends-with-the-move ()
  (let ((w (list :id "h" :slot 0 :to '(1 . 1) :mv 7)))
    (cl-letf (((symbol-function 'neomoon-wisp--push) #'ignore)
              ((symbol-function 'neomoon-wisp--now) (lambda () 0)))
      (neomoon-wisp--move w '(5 . 5))
      (should (= (plist-get w :mv) 0)))))

(ert-deftest neomoon-wisp-resize-same-size-does-nothing ()
  (let ((moved nil) (neomoon-wisp--wisps (list (list :id "a" :slot 0 :to '(10 . 10))))
        (neomoon-wisp--size-before '(600 . 800)))
    (cl-letf (((symbol-function 'neomoon-wisp--frame-size) (lambda () '(600 . 800)))
              ((symbol-function 'neomoon-wisp--move) (lambda (&rest _) (setq moved t))))
      (neomoon-wisp--resized)
      (should-not moved))))

;;; The pointer's push

(defmacro neomoon-wisp-test--framed (&rest body)
  `(cl-letf (((symbol-function 'neomoon-wisp--frame-size) (lambda () '(1000 . 800))))
     ,@body))

(ert-deftest neomoon-wisp-kick-code-roundtrips ()
  (dolist (c '(0 1 2))
    (let* ((z (neomoon-wisp--kick-code c 4.0)) (d (neomoon-wisp--kick-decode z)))
      (should (and (> z -1.0) (< z 0.0)))
      (should (= (car d) c))
      (should (< (abs (- (nth 3 d) 4.0)) 1e-6)))))

(ert-deftest neomoon-wisp-impulse-direction-per-mood ()
  (neomoon-wisp-test--framed
   (let ((pos '(400 . 400)) (ptr '(350 . 400)))
     ;; wisp is right of the pointer: away is +x, toward is -x
     (should (> (car (car (neomoon-wisp--impulse-plan 'shy pos ptr 1))) 400))
     (should (< (car (car (neomoon-wisp--impulse-plan 'curious pos ptr 1))) 400))
     (let ((to (car (neomoon-wisp--impulse-plan 'playful pos ptr 1))))
       (should (< (abs (- (car to) 400)) 2))
       (should (> (abs (- (cdr to) 400)) 50)))
     (let ((to (car (neomoon-wisp--impulse-plan 'neutral pos ptr 1))))
       (should (> (car to) 400))
       (should (> (abs (- (cdr to) 400)) 10)))
     ;; the sleepy one drifts away, heavy and slow
     (let ((p (neomoon-wisp--impulse-plan 'calm pos ptr 1)))
       (should (> (car (car p)) 400))
       (should (= (nth 1 p) 1))
       (should (< (nth 2 p) (nth 2 (neomoon-wisp--impulse-plan 'shy pos ptr 1))))))))

(ert-deftest neomoon-wisp-mood-from-recipe ()
  (should (eq (neomoon-wisp--mood '(:last-recipe "shy")) 'shy))
  (should (eq (neomoon-wisp--mood '(:last-recipe "sleepy")) 'calm))
  (should (eq (neomoon-wisp--mood '(:last-recipe "other")) 'neutral))
  (should (eq (neomoon-wisp--mood nil) 'neutral)))

(ert-deftest neomoon-wisp-kick-starts-where-the-wisp-is-and-cools-down ()
  (neomoon-wisp-test--framed
   (let* ((w (list :slot 1 :to '(400 . 400) :hop 0 :mv 0 :last-recipe "shy"))
          (moves nil))
     (cl-letf (((symbol-function 'neomoon-wisp--retarget-from) (lambda (_) '(407.5 . 399.25)))
               ((symbol-function 'neomoon-wisp--move)
                (lambda (w to mv kick) (push (list to mv kick) moves) (plist-put w :to to))))
       (neomoon-wisp--push-away w '(350 . 400) 10.0)
       (should (= (length moves) 1))
       (should (eql (nth 1 (car moves)) 7))
       (should (> (car (car (car moves))) 407))        ; shy: away from the pointer
       ;; the same wisp inside the cooldown is left alone, and later it is pushed again
       (neomoon-wisp--push-away w '(350 . 400) 11.0)
       (should (= (length moves) 1))
       (neomoon-wisp--push-away w '(350 . 400) 19.0 100.0)       ; too slow a pointer
       (should (= (length moves) 1))
       (neomoon-wisp--push-away w '(350 . 400) 19.0 900.0)
       (should (= (length moves) 2))
       ;; a pointer outside the radius does nothing
       (neomoon-wisp--push-away w '(100 . 100) 30.0)
       (should (= (length moves) 2))))))

(ert-deftest neomoon-wisp-kick-path-is-continuous-and-bound-to-velocity ()
  (let* ((z (neomoon-wisp--kick-code 0 4.0))
         (w (list :slot 1 :to '(500 . 400) :from '(400 . 400) :hop 0.0 :mv 7 :kick z :mode 1))
         (p0 (neomoon-wisp--path-at w 0.0))
         (p1 (neomoon-wisp--path-at w 0.01)))
    (should (< (abs (- (car p0) 400.0)) 6.0))           ; starts at the true position (plus drift)
    ;; start speed is v0 times the hop's length, 4 * 100 px/s, not rest
    (should (> (/ (- (car p1) (car p0)) 0.01) 300.0))
    (let ((end (neomoon-wisp--path-at w 8.0)))
      (should (< (abs (- (car end) 500.0)) 6.0)))))

(defun neomoon-wisp-test--retarget-gap (mv to2)
  "Position and speed jump when a hop in movement MV is retargeted to TO2 mid-flight.
Returns (POSITION-PX . SPEED-DIFF-FRACTION), measured across the retarget."
  (let* ((t0 100.0) (now 100.25)
         (w (list :slot 1 :to '(600 . 300) :from '(100 . 300) :hop t0 :mv mv :mode 1 :rgb [1 1 1]))
         (h 0.0002) (tm now))
    (cl-letf (((symbol-function 'neomoon-wisp--now) (lambda () tm))
              ((symbol-function 'neomoon-wisp--set) #'ignore))
      (let* ((p-before (neomoon-wisp--path-at w now))
             (v-before (cl-flet ((at (x) (neomoon-wisp--path-at w x)))
                         (cons (/ (- (car (at (+ now h))) (car (at (- now h)))) (* 2 h))
                               (/ (- (cdr (at (+ now h))) (cdr (at (- now h)))) (* 2 h))))))
        (neomoon-wisp--move w to2 mv)
        (let* ((p-after (neomoon-wisp--path-at w now))
               (v-after (cl-flet ((at (x) (neomoon-wisp--path-at w x)))
                          ;; one-sided (the new hop starts at NOW), second order
                          (cons (/ (+ (* -3 (car (at now))) (* 4 (car (at (+ now h)))) (- (car (at (+ now h h))))) (* 2 h))
                                (/ (+ (* -3 (cdr (at now))) (* 4 (cdr (at (+ now h)))) (- (cdr (at (+ now h h))))) (* 2 h)))))
               (speed (sqrt (+ (expt (car v-before) 2) (expt (cdr v-before) 2)))))
          (should (> speed 100.0))
          (cons (sqrt (+ (expt (- (car p-after) (car p-before)) 2)
                         (expt (- (cdr p-after) (cdr p-before)) 2)))
                (/ (sqrt (+ (expt (- (car v-after) (car v-before)) 2)
                            (expt (- (cdr v-after) (cdr v-before)) 2)))
                   speed)))))))

(ert-deftest neomoon-wisp-retarget-keeps-position-and-speed ()
  (dolist (mv '(0 7))
    (dolist (to2 '((600 . 300) (700 . 320) (500 . 150) (300 . 450)))
      (let ((g (neomoon-wisp-test--retarget-gap mv to2)))
        (should (< (car g) 1.0))
        (should (< (cdr g) 0.05))))))

(ert-deftest neomoon-wisp-retarget-from-rest-has-no-carried-speed ()
  (cl-letf (((symbol-function 'neomoon-wisp--now) (lambda () 100.0))
            ((symbol-function 'neomoon-wisp--set) #'ignore))
    (let ((w (list :slot 1 :to '(100 . 300) :hop 0 :mv 0 :mode 1 :rgb [1 1 1])))
      (neomoon-wisp--move w '(300 . 300))
      (should-not (plist-get w :kick)))))

(ert-deftest neomoon-wisp-resume-after-push-settles ()
  (neomoon-wisp-test--framed
   (let* ((w (list :slot 1 :to '(400 . 400) :hop 5.0 :mv 7 :kick -0.8 :kick-prev 6))
          (neomoon-wisp--wisps (list w)) (moves nil))
     (cl-letf (((symbol-function 'neomoon-wisp--move)
                (lambda (w to &optional mv _k) (push (list to mv) moves) (plist-put w :kick nil))))
       ;; moved again since the push: left alone
       (neomoon-wisp--resume w 4.0)
       (should-not moves)
       ;; settled: the previous movement goes on from the settled place
       (neomoon-wisp--resume w 5.0)
       (should (equal moves '(((400 . 400) 6))))
       ;; nothing to resume after a fixer hop
       (plist-put w :kick -0.8) (plist-put w :kick-prev 0)
       (neomoon-wisp--resume w 5.0)
       (should (= (length moves) 1))))))

(ert-deftest neomoon-wisp-push-remembers-the-movement ()
  (neomoon-wisp-test--framed
   (let ((w (list :slot 1 :to '(400 . 400) :hop 0 :mv 6)) (timers nil))
     (cl-letf (((symbol-function 'neomoon-wisp--retarget-from) (lambda (_) '(400.0 . 400.0)))
               ((symbol-function 'run-at-time) (lambda (&rest a) (push a timers)))
               ((symbol-function 'neomoon-wisp--move)
                (lambda (w _to mv kick) (plist-put w :mv mv) (plist-put w :kick kick))))
       (neomoon-wisp--push-away w '(350 . 400) 10.0)
       (should (eql (plist-get w :kick-prev) 6))
       (should (= (length timers) 1))))))

(ert-deftest neomoon-wisp-end-drops-the-kick-before-fading ()
  (neomoon-wisp-test--with calls
    (let ((w (list :slot 1 :to '(500 . 400) :from '(400 . 400) :hop 0.0 :mv 7 :mode 1
                   :kick (neomoon-wisp--kick-code 0 4.0) :rgb [1 1 1])))
      (neomoon-wisp--end w 'quiet)
      (should-not (plist-get w :kick))
      (should (plist-get w :fade)))))

(ert-deftest neomoon-wisp-mouse-moved-respects-switch-and-reduced-motion ()
  (let ((pushed 0) (neomoon-wisp--wisps (list (list :slot 1))) (neomoon-wisps t)
        (neomoon-wisp--react-last 0.0) (neomoon-wisp--held nil) (last-input-event nil))
    (cl-letf (((symbol-function 'neomoon-wisp--pointer) (lambda () '(1 . 1)))
              ((symbol-function 'neomoon-wisp--push-away) (lambda (&rest _) (cl-incf pushed))))
      (let ((neomoon-wisp-pointer-reaction nil) (neomoon-neomacs-fx t)) (neomoon-wisp--mouse-moved))
      (let ((neomoon-wisp-pointer-reaction t) (neomoon-neomacs-fx nil)) (neomoon-wisp--mouse-moved))
      (should (= pushed 0))
      (let ((neomoon-wisp-pointer-reaction t) (neomoon-neomacs-fx t)) (neomoon-wisp--mouse-moved))
      (should (= pushed 1))
      ;; throttled: an immediate second event does nothing
      (let ((neomoon-wisp-pointer-reaction t) (neomoon-neomacs-fx t)) (neomoon-wisp--mouse-moved))
      (should (= pushed 1)))))

(defun neomoon-wisp-test--speed (w tm)
  "Speed of W's drawn path at TM, pixels a second."
  (/ (neomoon-wisp--gap (neomoon-wisp--path-at w (+ tm 0.005))
                        (neomoon-wisp--path-at w (- tm 0.005)))
     0.01))

(ert-deftest neomoon-wisp-retarget-keeps-the-drawn-point-and-bounds-the-jump-in-speed ()
  "A retarget mid-flight, for the manager (working) and an agent, does not jump."
  (dolist (slot '(3 1))
    (let* ((clock 100.0)
           (w (list :id "x" :slot slot :to '(600 . 300) :from '(100 . 100) :mv 0 :hop 100.0
                    :mode (if (= slot 3) 3 1))))
      (cl-letf (((symbol-function 'neomoon-wisp--now) (lambda () clock))
                ((symbol-function 'neomoon-wisp--push) #'ignore)
                ((symbol-function 'neomoon-wisp-cause) #'ignore))
        (dolist (step '(0.5 0.8 1.1))
          (setq clock (+ 100.0 step))
          (let ((before (neomoon-wisp--path-at w clock))
                (vb (neomoon-wisp-test--speed w clock)))
            (neomoon-wisp--move w (cons (+ 600 (* 4 step)) 300))
            (should (< (neomoon-wisp--gap before (neomoon-wisp--path-at w clock)) 1.0))
            ;; the shader's spring restarts at its recoil speed (-3 distances a second): a retarget
            ;; never speeds the wisp up, and for a writing-sized retarget it slows it a bounded amount
            (should (< (neomoon-wisp-test--speed w clock) (+ vb 100.0)))
            (should (< (- vb (neomoon-wisp-test--speed w clock)) 500.0))))
        ;; over the next second the path never jumps between 10 ms samples
        (let ((prev (neomoon-wisp--path-at w clock)))
          (cl-loop for tm from (+ clock 0.01) to (+ clock 1.0) by 0.01
                   do (let ((p (neomoon-wisp--path-at w tm)))
                        (should (< (neomoon-wisp--gap prev p) 12.0))
                        (setq prev p))))))))

(defconst neomoon-wisp-test--hop
  (list :slot 1 :to '(10 . 20) :hop 3.0 :mode 0 :rgb [1.0 0.5 0.2])
  "A wisp plist with a hop target.")

(ert-deftest neomoon-wisp-push-one-update-when-the-build-has-it ()
  (let ((updates nil) (singles nil) (w (copy-sequence neomoon-wisp-test--hop)))
    (cl-letf (((symbol-function 'neomacs-frame-shader-set-uniforms)
               (lambda (alist) (push (mapcar #'car alist) updates)))
              ((symbol-function 'neomacs-frame-shader-set-uniform)
               (lambda (name _v) (push name singles))))
      (neomoon-wisp--push w))
    (should (equal updates '((a1 b1))))
    (should-not singles)))

(ert-deftest neomoon-wisp-push-per-uniform-on-an-older-build ()
  (let ((singles nil) (w (copy-sequence neomoon-wisp-test--hop)))
    (cl-letf (((symbol-function 'neomacs-frame-shader-set-uniform)
               (lambda (name _v) (push name singles))))
      (fmakunbound 'neomacs-frame-shader-set-uniforms)
      (neomoon-wisp--push w))
    (should (equal (nreverse singles) '(a1 b1)))))

(ert-deftest neomoon-wisp-clock-follows-elapsed-time-not-ticks ()
  "The wisps' time is the clock's delta from the origin, however often it is read."
  (let ((clock 1000.0) (neomoon-gpu-fx--lead 0.0) (neomoon-wisp--origin 990.0) reads)
    (cl-letf (((symbol-function 'float-time) (lambda (&rest _) clock)))
      ;; a loaded session: 50 reads bunched at one instant, then a 0.8 s stall
      (dotimes (_ 50) (push (neomoon-wisp--now) reads))
      (should (equal (delete-dups reads) '(10.0)))
      (setq clock 1000.8)
      (should (< (abs (- (neomoon-wisp--now) 10.8)) 1e-9)))))

(ert-deftest neomoon-wisp-agent-end-pauses-while-its-shell-runs ()
  "An agent stopped on its own background work stays dimmed; a finished one leaves."
  (let ((left nil) (paused nil) (busy nil))
    (cl-letf (((symbol-function 'neomoon-wisp--gpu-p) (lambda () t))
              ((symbol-function 'neomoon-wisp--agent-busy-p) (lambda (_) busy))
              ((symbol-function 'neomoon-wisp--agent-pause) (lambda (id) (push id paused)))
              ((symbol-function 'neomoon-wisp--agent-leave) (lambda (id _) (push id left))))
      (let ((neomoon-wisps t) (event (list :kind "agent.end" :key "a1" :data nil)))
        (setq busy t)
        (neomoon-wisp--agent-event event)
        (should (equal '("a1") paused))
        (should-not left)
        (setq busy nil)
        (neomoon-wisp--agent-event event)
        (should (equal '("a1") left))))))

(ert-deftest neomoon-wisp-paused-agent-keeps-its-colour-and-wakes ()
  (let ((w (list :id "a1" :rgb [1.0 0.5 0.0] :mode 3)))
    (cl-letf (((symbol-function 'neomoon-wisp--find) (lambda (_) w))
              ((symbol-function 'neomoon-wisp--push-b) #'ignore)
              ((symbol-function 'neomoon-sched-cancel) #'ignore)
              ((symbol-function 'neomoon-sched-after-idle) #'ignore))
      (neomoon-wisp--agent-pause "a1")
      (should (plist-get w :paused))
      (should (equal [1.0 0.5 0.0] (plist-get w :rgb)))
      (neomoon-wisp--agent-wake "a1")
      (should (equal [1.0 0.5 0.0] (plist-get w :rgb)))
      (should-not (plist-get w :paused)))))

(ert-deftest neomoon-wisp-manager-recolours-after-a-face-change ()
  "The manager's wisp out takes its face's new colour."
  (neomoon-wisp-test--rest
   (cl-letf (((symbol-function 'neomoon-wisp--colour) (lambda (_) [0.3 0.5 1.0]))
             ((symbol-function 'neomoon-wisp--push-b) #'ignore))
     (neomoon-wisp--manager-recolour)
     (should (equal [0.3 0.5 1.0] (plist-get w :rgb))))))

(ert-deftest neomoon-wisp-board-agents-without-events-get-wisps ()
  "After a reload, the board's running and waiting subagents get wisps, most recent first."
  (neomoon-wisp-test--agents
    (cl-letf (((symbol-function 'claude-main-session-id) (lambda () "mgr"))
              ((symbol-function 'neomoon-wisp--role-of) (lambda (_) nil)))
      (let* ((now (float-time))
             (row (lambda (id active &rest more)
                    (append (list :kind 'subagent :running t :id id :active active
                                  :transcript (format "/p/proj/mgr/subagents/agent-%s.jsonl" id))
                            more)))
             (rows (list (funcall row "busy" (- now 5))
                         (funcall row "waits" (- now 900) :waiting t)
                         (funcall row "quiet" (- now 300))
                         (funcall row "oldest" (- now 2000))
                         (list :kind 'subagent :running nil :id "done" :active now)
                         (list :kind 'shell :running t :id "sh1" :active now))))
        (neomoon-wisp-board-sync rows)
        (should (= (length neomoon-wisp--wisps) 3))          ; the agent slots, most recent first
        (should-not (neomoon-wisp-test--w "oldest"))
        (should-not (neomoon-wisp-test--w "done"))
        (should-not (neomoon-wisp-test--w "sh1"))
        (should (assoc "oldest" neomoon-wisp--agents))       ; waits for a slot
        (let ((busy (neomoon-wisp-test--w "busy")) (waits (neomoon-wisp-test--w "waits")))
          (should-not (plist-get busy :paused))
          (should (plist-get waits :paused))                 ; still, breathing, at its row
          (should (plist-get waits :resting))
          (should (plist-get (neomoon-wisp-test--w "quiet") :paused))
          ;; the manager's subagents are in a tint of the manager's colour
          (should (equal (plist-get busy :rgb)
                         (neomoon-wisp--tint (neomoon-wisp--colour 'neomoon-wisp-manager))))
          (should (equal (plist-get waits :rgb) (plist-get busy :rgb))))   ; full colour
        (neomoon-wisp-board-sync rows)                       ; again: nothing new
        (should (= (length neomoon-wisp--wisps) 3))))))

(ert-deftest neomoon-wisp-agent-end-while-the-board-lists-it-pauses ()
  "agent.end for a subagent the board still lists as running or waiting pauses its wisp."
  (neomoon-wisp-test--agents
    (let ((rows (list (list :kind 'subagent :running t :waiting t :id "a1"))))
      (cl-letf (((symbol-function 'claude-board--tasks) (lambda () rows)))
        (neomoon-wisp-test--agent "agent.start" "a1")
        (neomoon-wisp-test--agent "agent.end" "a1" '(:status "done"))
        (let ((w (neomoon-wisp-test--w "a1")))
          (should (plist-get w :paused))
          (should-not (plist-get w :fade)))
        (setq rows (list (list :kind 'subagent :running nil :id "a1")))
        (neomoon-wisp-test--agent "agent.end" "a1" '(:status "done"))
        (should (plist-get (neomoon-wisp-test--w "a1") :fade))))))

;; A terminal frame measures 80x25: wisps placed in it all clamp into the top left corner.
(ert-deftest neomoon-wisp-never-homes-on-a-terminal-frame ()
  (let* ((tty (make-symbol "tty")) (gui (make-symbol "gui")) (gone (make-symbol "gone"))
         (neomoon-wisp--frame gone) (neomoon-wisp--last-size nil))
    (cl-letf (((symbol-function 'frame-live-p) (lambda (f) (memq f (list tty gui))))
              ((symbol-function 'display-graphic-p) (lambda (f) (eq f gui)))
              ((symbol-function 'frame-list) (lambda () (list tty gui)))
              ((symbol-function 'neomoon-wisp--graphic-frame) (lambda () gui))
              ((symbol-function 'frame-pixel-width) (lambda (f) (if (eq f gui) 2552 80)))
              ((symbol-function 'frame-pixel-height) (lambda (f) (if (eq f gui) 1432 25))))
      (neomoon-wisp--rehome gone)
      (should (eq neomoon-wisp--frame gui))
      ;; already stuck on the terminal frame: the next look moves them back
      (setq neomoon-wisp--frame tty)
      (should (equal (neomoon-wisp--frame-size) '(2552 . 1432)))
      (should (eq neomoon-wisp--frame gui)))))

(ert-deftest neomoon-wisp-family-links-bake-and-orbit ()
  "Each family link is a shader constant; an idle subagent circles its big parent in the mirror."
  (let ((neomoon-wisp-family '(tether orbit)))
    (should (equal (neomoon-wisp--bake-family "FAM_TETHER FAM_HOVER FAM_ORBIT FAM_SPARK")
                   "1.0 0.0 1.0 0.0")))
  (cl-letf (((symbol-function 'neomoon-wisp--frame-size) (lambda () '(1280 . 720))))
    (let* ((parent (list :id "bolt" :slot 1 :mode 1 :mv 1 :to '(600 . 300) :hop 0 :rgb [1 0 0]))
           (child (list :id "sub" :slot 0 :mode 1 :mv 6 :small t :thread t :parent-id "bolt"
                        :from '(100 . 100) :to '(100 . 100) :hop 10.0 :rgb [1 0.5 0.5]))
           (neomoon-wisp--wisps (list parent child)))
      (let ((neomoon-wisp-family '(orbit)))
        (should (eq (neomoon-wisp--orbit child) parent))
        ;; as its glide starts it is on its own path; 1.2 s on, on the ellipse round the parent
        (should (equal (neomoon-wisp--path-at child 10.0) '(100.0 . 100.0)))
        (let* ((q (neomoon-wisp--path-at parent 20.0)) (p (neomoon-wisp--path-at child 20.0))
               (dx (/ (- (car p) (car q)) 38.0)) (dy (/ (- (cdr p) (cdr q)) 26.0)))
          (should (< (abs (- (+ (* dx dx) (* dy dy)) 1.0)) 0.01)))
        ;; working, paused, or the role cut its links: its own path
        (should-not (neomoon-wisp--orbit (plist-put (copy-sequence child) :mv 3)))
        (should-not (neomoon-wisp--orbit (plist-put (copy-sequence child) :paused t)))
        (should-not (neomoon-wisp--orbit (plist-put (copy-sequence child) :thread nil))))
      (let ((neomoon-wisp-family '(tether)))
        (should-not (neomoon-wisp--orbit child))))))

(ert-deftest neomoon-wisp-flock-tethered-pull-grows-with-speed ()
  "A tethered pair pulls together, harder the faster they move; close, it pushes apart."
  (let ((src (car (neomoon-wisp--layer))))
    (should-not (string-match-p "\\_<F[TF]_[A-Z]+" src))
    (with-temp-file (expand-file-name "wisp-flock.wgsl" temporary-file-directory) (insert src)))
  (let* ((rest (neomoon-wisp--flock-one '(0 . 0) '(0 . 0) '(200 . 0) '(0 . 0) t))
         (fast (neomoon-wisp--flock-one '(0 . 0) '(300 . 0) '(200 . 0) '(300 . 0) t))
         (free (neomoon-wisp--flock-one '(0 . 0) '(300 . 0) '(200 . 0) '(300 . 0) nil))
         (close (neomoon-wisp--flock-one '(0 . 0) '(0 . 0) '(10 . 0) '(0 . 0) t)))
    (should (> (car rest) 0))                   ; toward the other, at +x
    (should (> (car fast) (car rest)))
    (should (= (car free) 0))                   ; free pairs: no cohesion beyond reach
    (should (< (car close) 0))                  ; within reach: apart
    ;; alignment leans toward the other's velocity
    (should (> (cdr (neomoon-wisp--flock-one '(0 . 0) '(0 . 0) '(200 . 0) '(0 . 100) t)) 0))))

;;; neomoon-wisp-test.el ends here
