;;; claude-phone-card-test.el --- the phone's status card -*- lexical-binding: t -*-
(require 'ert)
(require 'claude-phone-card)
(require 'neomoon-glance-disk)

(defconst claude-phone-card-test--glance
  (list :usage (list :five 12.4 :seven 40)
        :disk (list :free_gb 56 :used_pct 99)
        :trains "train a: 2 of 5"
        :tasks (vector (list :kind "agent" :title "alpha" :state "running")
                       (list :kind "agent" :title "beta" :state "done")
                       (list :kind "agent" :title "gamma" :state "running"))))

(ert-deftest claude-phone-card-collapsed-is-one-line ()
  (let ((text (claude-phone-card-text claude-phone-card-test--glance '(live) 0 5 nil)))
    (should-not (string-match-p "\n" text))
    (should (string-match-p "2 agents: alpha, gamma" text))
    (should (string-match-p "5h 12%" text))
    (should (string-match-p "56G free" text))
    (should (string-match-p "link ok" text))))

(ert-deftest claude-phone-card-expanded-adds-landing-and-week ()
  (let ((text (claude-phone-card-text claude-phone-card-test--glance
                                      '(offline . 2) 2 30 t)))
    (should (string-match-p "landing: train a" text))
    (should (string-match-p "week 40%" text))
    (should (string-match-p "link down, 2 queued" text))
    (should (string-match-p "glance 30s old" text))))

(ert-deftest claude-phone-card-missing-fields-degrade ()
  (let ((text (claude-phone-card-text (list :usage nil) '(live) 0 nil nil)))
    (should (string-match-p "no agents" text))
    (should (string-match-p "5h \\?" text))
    (should (string-match-p "disk \\?" text))))

(ert-deftest claude-phone-card-line-nil-without-glance ()
  (should-not (claude-phone-card-line nil '(live) 0 nil)))

(ert-deftest claude-phone-card-tap-toggles ()
  (let ((claude-phone-card--expanded nil))
    (claude-phone-card-toggle)
    (should claude-phone-card--expanded)))

(ert-deftest claude-glance-disk-is-additive-plist ()
  (let ((disk (plist-get (neomoon-glance-disk) :disk)))
    (should (or (eq disk :null) (numberp (plist-get disk :free_gb))))))
