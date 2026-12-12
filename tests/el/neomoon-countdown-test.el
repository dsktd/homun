;;; neomoon-countdown-test.el --- ERT for the countdown widget -*- lexical-binding: t; -*-

(require 'ert)
(require 'claude-transcript-widgets)
(require 'neomoon-countdown)
(require 'neomoon-app-countdown)

(ert-deftest neomoon-countdown-counts-down-to-now ()
  "A countdown block is a row of one spec; its label ticks with the clock and ends `now' (done)."
  (let* ((now 1000.0) (neomoon-countdown-time-function (lambda () now))
         (spec (nth 1 (claude-transcript--block-row '(countdown t1 "Cache" :until 1582) "g")))
         (widget (list 'x :claude-spec spec)))
    (should (eq (plist-get spec :type) 'countdown))
    (should-not (claude-transcript--block-row '(countdown t1 "Cache") "g"))
    (should (equal (neomoon-countdown--label spec) " Cache · 9:42 "))
    (setq neomoon-countdown--widgets (list widget))
    (setq now 1582.0)
    (should-not (neomoon-countdown--tick))
    (should (equal (widget-get widget :value) " Cache · now "))
    (should (eq (widget-get widget :status) 'done))))

;;; neomoon-countdown-test.el ends here
