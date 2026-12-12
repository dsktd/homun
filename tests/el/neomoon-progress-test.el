;;; neomoon-progress-test.el --- ERT for neomoon-progress.el -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -L container/emacs/widgetry -l tests/el/neomoon-progress-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'neomoon-progress)

(ert-deftest neomoon-progress-reflows-columns-by-width ()
  (should (= 3 (neomoon-progress-columns 2000)))
  (should (= 3 (neomoon-progress-columns 828)))
  (should (= 2 (neomoon-progress-columns 827)))
  (should (= 2 (neomoon-progress-columns 556)))
  (should (= 1 (neomoon-progress-columns 555)))
  (should (= 1 (neomoon-progress-columns 10))))

(ert-deftest neomoon-progress-sizes-boxes ()
  (let ((lay (neomoon-progress-layout 900 6 4 20)))
    (should (= 3 (plist-get lay :columns)))
    (should (= 2 (plist-get lay :rows)))
    (should (= 300 (plist-get lay :cell-w)))
    (should (= (+ 12 20 80) (plist-get lay :cell-h))))
  ;; Fewer boxes than columns: the boxes widen
  (should (= 450 (plist-get (neomoon-progress-layout 900 2 3 20) :cell-w)))
  (let ((lay (neomoon-progress-layout 400 5 3 20)))
    (should (= 1 (plist-get lay :columns)))
    (should (= 5 (plist-get lay :rows)))))

(ert-deftest neomoon-progress-tally-falls-back-to-text ()
  (let ((s (neomoon-progress-tally '((:state done) (:state doing) (:state todo) (:state todo)))))
    (should (string-match-p "\\`▰▰▰▰▰▰▱▱▱▱▱▱ 1 of 4 done\\'" s)))
  (should (equal (substring-no-properties (neomoon-progress-tally '((:state done))))
                 "▰▰▰▰▰▰▰▰▰▰▰▰ 1 of 1 done")))

(ert-deftest neomoon-progress-cards-in-neomacs ()
  (let ((widgetry-scene-backend 'gpu) (made nil)
        (ms '((:name "M1" :state doing :lines ("a" "b")) (:name "M2" :state done)
              (:name "M3" :state todo :lines ("c")))))
    (clrhash widgetry-scene--chips)
    (cl-letf (((symbol-function 'neomacs-surface-create) (lambda (&rest args) (push (plist-get args :animate) made) (length made)))
              ((symbol-function 'frame-char-width) (lambda (&rest _) 10)))
      (with-temp-buffer
        (neomoon-progress--insert (list ms 600))
        ;; two columns: M1 and M2 side by side, M3 below; the text stays text
        (should (string-match-p " M1 +.* M2" (buffer-string)))
        (should (string-match-p "Under way +Done" (buffer-string)))
        (goto-char (point-min))
        (search-forward "M3")
        (should (equal "M3" (plist-get (neomoon-progress-at (1- (point))) :name)))
        (should (plist-get (plist-get (cadr (get-text-property (1- (point)) 'face)) :box) :corner-radius))
        (should-not (cl-loop for p from (point-min) below (point-max)
                             thereis (imagep (get-text-property p 'display))))
        ;; the chips: one animated (under way) and the still ones
        (should (equal '(t) (seq-filter #'identity made)))))
    (clrhash widgetry-scene--chips)))

(ert-deftest neomoon-progress-reports-a-bad-file ()
  (should (stringp (neomoon-progress-read "/nonexistent/milestones.eld"))))
