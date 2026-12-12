;;; neomoon-stage-governor.el --- Stage scene: the budget governor at a glance -*- lexical-binding: t -*-

;; `M-x neomoon-stage-governor-show' (SPC o g) draws the stage-feed topics stage.budget.* and
;; stage.usage.* as one picture of widgetry scene kinds (shader surfaces in Neomacs): the 7d
;; used as a gauge with the governor's target as its tick, the 5h used as an arc, a dot per
;; agent slot (lit running), the 7d peak of each recent day as an area; the verdict above,
;; the last advice below.  A number moves its node in place: only a new verdict or advice
;; shows the scene again.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'neomoon-stage)
(require 'neomoon-stage-store)
(require 'neomoon-stage-bind)
(require 'neomoon-stage-kit-scene)

(defvar neomoon-stage-governor-id "governor" "The scene id of the governor panel.")
(defvar neomoon-stage-governor--pending nil "Non-nil while a redraw is queued.")
(defconst neomoon-stage-governor-slots 24 "The most agent slots drawn, a constant width.")
(defconst neomoon-stage-governor-days 8 "The days of the daily trend, a constant width.")

(defun neomoon-stage-governor--get (key)
  (let ((v (gethash (concat "stage." key) neomoon-stage-bindings))) (and (numberp v) v)))

(defun neomoon-stage-governor--share (x)
  "X as a share from 0.0 to 1.0, nil as 0.0."
  (max 0.0 (min 1.0 (float (or x 0)))))

(defun neomoon-stage-governor--slots (running slots)
  "A sample per slot, 1 for RUNNING ones and 0 for the free of SLOTS, at most
`neomoon-stage-governor-slots'."
  (let* ((running (round (or running 0)))
         (n (min neomoon-stage-governor-slots (max 1 (round (or slots 0)) running))))
    (cl-loop for i below n collect (if (< i running) 1 0))))

(defun neomoon-stage-governor--days (days)
  "The last `neomoon-stage-governor-days' of DAYS as shares, zero filled in front."
  (let ((l (mapcar #'neomoon-stage-governor--share
                   (last (seq-filter #'numberp (append days nil)) neomoon-stage-governor-days))))
    (append (make-list (- neomoon-stage-governor-days (length l)) 0.0) l)))

(defun neomoon-stage-governor--d7 (actual target)
  "The 7d gauge of ACTUAL and TARGET (shares of the limit, nil unknown), as a
plist :value :target (shares of the scale) :label :colour.  The scale ends where
the larger of the two sits at 80%, so their gap shows; warn when ahead."
  (let* ((a (or actual 0.0)) (end (/ (max a (or target 0.0) 0.001) 0.8))
         (ahead (and actual target (> actual target))))
    (list :value (min 1.0 (/ a end)) :target (and target (min 1.0 (/ target end)))
          :colour (if ahead 'warn 'ok)
          :label (format "7d %5.1f%% %-6s %+5.1f · to %5.1f%%" (* 100 a)
                         (if ahead "ahead" "behind")
                         (if (and actual target) (* 100 (- actual target)) 0.0)
                         (* 100 end)))))

(defun neomoon-stage-governor--d7-move (actual target)
  "Move the 7d gauge in place to ACTUAL and TARGET."
  (let ((g (neomoon-stage-governor--d7 actual target)))
    (widgetry-scene-publish "governor.d7" (plist-get g :value))
    (widgetry-scene-adjust "governor.d7" :target (plist-get g :target)
                           :colour (plist-get g :colour) :label (plist-get g :label))))

(defun neomoon-stage-governor--scene ()
  "The widgetry scene source of the gauges, at the values last published."
  (let ((g (neomoon-stage-governor--d7 (neomoon-stage-governor--get "budget.actual")
                                       (neomoon-stage-governor--get "budget.target"))))
    (concat
     (format "(scene (gauge :id d7 :label %S :bind \"governor.d7\" :value %S %s:colour %s :rows 3 :width 10)"
             (plist-get g :label) (plist-get g :value)
             (if (plist-get g :target) (format ":target %S " (plist-get g :target)) "")
             (plist-get g :colour))
     (neomoon-stage-governor--rest))))

(defun neomoon-stage-governor--rest ()
  "The scene nodes after the 7d gauge, closing the scene."
  (format "
 %s(slots :id agents :label \"Agents\" :bind \"governor.slots\" :values %S :width %d :colour ok)
 (area :id days :label \"7d/day\" :bind \"stage.usage.7d_days\" :values %S :width %d :rows 2))"
          (if-let* ((h5 (neomoon-stage-governor--get "usage.5h")))  ; only while the 5h window is live
              (format "(arc :id h5 :label \"5h\" :bind \"stage.usage.5h\" :value %S :rows 2 :width 6)\n " (neomoon-stage-governor--share h5)) "")
          (neomoon-stage-governor--slots (neomoon-stage-governor--get "budget.agents")
                                         (neomoon-stage-governor--get "budget.slots"))
          (cdr (widgetry-scene--limit :width))
          (neomoon-stage-governor--days (gethash "stage.usage.7d_days" neomoon-stage-bindings))
          neomoon-stage-governor-days))

(defun neomoon-stage-governor--ontrack ()
  "The top line: the verdict, the projection, when it runs out.
Nil until stage-feed has published stage.budget.ontrack."
  (let* ((v (gethash "stage.budget.ontrack" neomoon-stage-bindings))
         (verdict (and (listp v) (alist-get 'verdict v)))
         (proj (and verdict (alist-get 'projected v)))
         (by (and verdict (alist-get 'by v)))
         (out (and verdict (alist-get 'runs_out v))))
    (when (and (stringp verdict) (numberp proj) (stringp by))
      `((type . "text") (face . ,(if (equal verdict "on track") "ok" "warn"))
        (text . ,(format "%s  → %3d%% by %s%s" (upcase verdict) proj by
                         (if (stringp out) (format " · runs out %s" out) "")))))))

(defun neomoon-stage-governor-spec ()
  "The scene of the governor's state as last published."
  (let ((advice (gethash "stage.budget.advice" neomoon-stage-bindings)))
    `((type . "col")
      (children
       ((type . "text") (text . "Governor") (face . "title"))
       ,@(let ((l (neomoon-stage-governor--ontrack))) (and l (list l)))
       ((type . "scene") (id . "gauges") (source . ,(neomoon-stage-governor--scene)))
       ((type . "text") (text . ,(if (stringp advice) advice "no advice yet")) (face . "dim"))))))

(defun neomoon-stage-governor--show-now ()
  (setq neomoon-stage-governor--pending nil)
  (neomoon-stage-show "manager" neomoon-stage-governor-id "Governor"
                      (neomoon-stage-governor-spec) "pinned"))

(defun neomoon-stage-governor--on-publish (topic value)
  "Move the gauges of TOPIC to VALUE in place; show the scene again only for a
new verdict or advice.  Runs before VALUE is stored, so other topics read as
they were."
  (pcase topic
    ("stage.budget.actual"
     (neomoon-stage-governor--d7-move (and (numberp value) value) (neomoon-stage-governor--get "budget.target")))
    ("stage.budget.target"
     (neomoon-stage-governor--d7-move (neomoon-stage-governor--get "budget.actual") (and (numberp value) value)))
    ("stage.usage.7d_days" (widgetry-scene-adjust topic :values (neomoon-stage-governor--days value)))
    ((or "stage.budget.agents" "stage.budget.slots")
     (let ((agents (if (equal topic "stage.budget.agents") value (neomoon-stage-governor--get "budget.agents")))
           (slots (if (equal topic "stage.budget.slots") value (neomoon-stage-governor--get "budget.slots"))))
       (widgetry-scene-adjust "governor.slots"
                              :values (neomoon-stage-governor--slots (and (numberp agents) agents)
                                                                     (and (numberp slots) slots)))))
    ((or "stage.budget.ontrack" "stage.budget.advice")
     (when (and (gethash neomoon-stage-governor-id neomoon-stage-scenes)
                (not neomoon-stage-governor--pending))
       (setq neomoon-stage-governor--pending t)
       (run-at-time 0 nil #'neomoon-stage-governor--show-now)))))

(add-hook 'neomoon-stage-publish-functions #'neomoon-stage-governor--on-publish)

;;;###autoload
(defun neomoon-stage-governor-show ()
  "Show the budget governor panel, kept live by the stage-feed topics."
  (interactive)
  (neomoon-stage-governor--show-now)
  (unless noninteractive (neomoon-stage-display neomoon-stage-governor-id)))

(provide 'neomoon-stage-governor)
;;; neomoon-stage-governor.el ends here
