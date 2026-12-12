;;; nm-countdown-test.el --- The countdown widget of the new tree -*- lexical-binding: t -*-

(require 'ert)
(require 'nm-inline)

(ert-deftest nm-countdown-draws-and-ticks-in-place ()
  "A countdown fence shows `Label · m:ss', counts down in its buffer and ends at `now'."
  (let* ((now 1000.0) (nm-countdown-time-function (lambda () now)))
    (cl-letf (((symbol-function 'nm-defer) #'ignore))
      (let ((s (nm-inline-fence "widgetry" "(countdown t1 \"Cache\" :until 1582)")))
        (should (equal (substring-no-properties s) "Cache · 9:42"))
        (with-temp-buffer
          (insert "x " s " y")
          (cl-letf (((symbol-function 'window-list) (lambda (&rest _) (list 'w)))
                    ((symbol-function 'window-buffer) (lambda (_) (current-buffer))))
            (setq now 1100.0)
            (nm-countdown--tick)
            (should (equal (buffer-substring-no-properties 1 (point-max)) "x Cache · 8:02 y"))
            (setq now 1600.0)
            (nm-countdown--tick)
            (should (equal (buffer-substring-no-properties 1 (point-max)) "x Cache · now y"))
            (should (eq (get-text-property 5 'face) 'success))))))))

(ert-deftest nm-countdown-needs-until ()
  "A countdown without a time is shown as source with the reason."
  (should (string-match-p "not drawn" (nm-inline-fence "widgetry" "(countdown t1 \"Cache\")"))))

;;; nm-countdown-test.el ends here
