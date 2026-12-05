;;; neomoon-wisp-presets.el --- The wisp behaviour presets, as recipes (data) -*- lexical-binding: t -*-
;; SPDX-License-Identifier: Unlicense

;; Each preset is one recipe of the language in neomoon-wisp-recipe.el: a plist of plain data,
;; checked by its validator at load time (a test checks them all) and never evaluated.  A preset
;; with :when is a reflex once its name is in `neomoon-wisp-recipe-reflexes'; any preset can be
;; given to a wisp by name (API `wisp behave', or the persona's Haiku pick).

;;; Code:

(defconst neomoon-wisp-presets
  '((:name "firefly" :doc "Drifts, glows slowly, and drifts on, in warm light."
     :max 300
     :do (:move "seq"
          :steps ((:move "tint" :hue 35)
                  (:move "loop" :n 40
                   :do (:move "seq"
                        :steps ((:move "wander" :amp 70 :s 5)
                                (:move "pulse" :pattern "slow")
                                (:move "hover" :s 2.5 :bob 4)))))))
    (:name "will-o-the-wisp" :doc "Calm cold drift, now and then a sudden dart."
     :max 300
     :do (:move "seq"
          :steps ((:move "tint" :hue -45)
                  (:move "loop" :n 40
                   :do (:move "choose"
                        :options ((:w 5 :do (:move "wander" :amp 60 :s 8))
                                  (:w 1 :do (:move "seq"
                                             :steps ((:move "dart" :px 280)
                                                     (:move "pulse" :pattern "flicker"))))))))))
    (:name "sein" :doc "Follows the pointer closely, like a loyal light."
     :max 300 :when ((:on "pointer-far" :px 500))
     :do (:move "loop" :n 30
          :do (:move "seq"
               :steps ((:move "approach-pointer" :px 70 :s 10)
                       (:move "pulse" :pattern "heartbeat")))))
    (:name "curious-reader" :doc "Visits the windows in turn and peers at a line."
     :max 300
     :do (:move "loop" :n 20
          :do (:move "seq"
               :steps ((:move "peer" :at (:at "window" :n 0) :s 4)
                       (:move "peer" :at (:at "window" :n 1) :s 4)
                       (:move "peer" :at (:at "line" :n 20) :s 3)
                       (:move "pulse" :pattern "single")))))
    (:name "shy" :doc "Keeps away from the pointer."
     :max 120 :when ((:on "pointer-near" :px 90)) :for "any" :prio 2
     :do (:move "seq"
          :steps ((:move "flee-pointer" :px 220 :s 15)
                  (:move "hover" :s 4 :bob 2))))
    (:name "sleepy" :doc "Goes to a corner and rests."
     :max 400 :when ((:on "idle" :s 240)) :prio 0
     :do (:move "seq"
          :steps ((:move "fly-to" :to (:at "corner" :c "br") :style "glide")
                  (:move "sleep" :s 300))))
    (:name "busy-worker" :doc "Works briskly: circles, short hops, a pulse."
     :max 120 :when ((:on "tool-call")) :for "manager"
     :do (:move "loop" :n 20
          :do (:move "seq"
               :steps ((:move "orbit" :r 40 :s 3)
                       (:move "dart" :px 90)
                       (:move "pulse" :pattern "single")))))
    (:name "celebrator" :doc "A happy dance when an agent finishes."
     :max 10 :when ((:on "agent-end")) :prio 3
     :do (:move "seq"
          :steps ((:move "spring" :f 4 :zeta 0.35)
                  (:move "dart" :px 160)
                  (:move "pulse" :pattern "triple")
                  (:move "orbit" :r 45 :s 2)
                  (:move "pulse" :pattern "triple"))))
    (:name "worried" :doc "Flickers, darker and jittery, after an error."
     :max 14 :when ((:on "error")) :prio 4
     :do (:move "seq"
          :steps ((:move "spring" :f 6 :zeta 0.5)
                  (:move "tint" :hue -70)
                  (:move "pulse" :pattern "flicker")
                  (:move "wander" :amp 25 :s 4)
                  (:move "hover" :s 4 :bob 8))))
    (:name "soot-jitter" :doc "Twitchy little hops in place, like soot."
     :max 60
     :do (:move "loop" :n 100
          :do (:move "seq" :steps ((:move "dart" :px 25) (:move "wait" :s 0.4)))))
    (:name "playful-loop" :doc "Loops around, darts off, blinks twice."
     :max 200
     :do (:move "loop" :n 20
          :do (:move "seq"
               :steps ((:move "orbit" :r 120 :s 4)
                       (:move "dart" :px 200)
                       (:move "pulse" :pattern "double"))))))
  "The preset recipes, each a plist of the language of neomoon-wisp-recipe.el.")

(provide 'neomoon-wisp-presets)
;;; neomoon-wisp-presets.el ends here
