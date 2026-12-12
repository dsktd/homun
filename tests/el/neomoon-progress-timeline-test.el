;;; neomoon-progress-timeline-test.el --- ERT for neomoon-progress-timeline.el -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -l tests/el/neomoon-progress-timeline-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'neomoon-progress-timeline)

(defconst neomoon-progress-timeline-test--fixture
  (expand-file-name "../fixtures/timeline/milestones.eld"
                    (file-name-directory (or load-file-name buffer-file-name))))

(ert-deftest neomoon-progress-timeline-test-day ()
  (should (= 1 (- (neomoon-progress-timeline-day "2026-12-01") (neomoon-progress-timeline-day "2026-11-30"))))
  (should (= 365 (- (neomoon-progress-timeline-day "2027-01-01") (neomoon-progress-timeline-day "2026-01-01"))))
  (should (= 366 (- (neomoon-progress-timeline-day "2025-01-01") (neomoon-progress-timeline-day "2024-01-01"))))
  (should (neomoon-progress-timeline-day "2026-11-30T10:00:00Z"))
  (should-not (neomoon-progress-timeline-day "soon"))
  (should-not (neomoon-progress-timeline-day nil)))

(ert-deftest neomoon-progress-timeline-test-x ()
  (should (= 100 (neomoon-progress-timeline-x 10 10 20 100 200)))
  (should (= 200 (neomoon-progress-timeline-x 20 10 20 100 200)))
  (should (= 150 (neomoon-progress-timeline-x 15 10 20 100 200)))
  ;; an empty range does not divide by zero
  (should (= 100 (neomoon-progress-timeline-x 5 5 5 100 200))))

(ert-deftest neomoon-progress-timeline-test-mondays ()
  (let* ((mon (neomoon-progress-timeline-day "2026-11-30"))
         (days (neomoon-progress-timeline-mondays (- mon 3) (+ mon 10))))
    (should (equal days (list mon (+ mon 7))))))

(ert-deftest neomoon-progress-timeline-test-range ()
  (let* ((ms (neomoon-progress-timeline-read neomoon-progress-timeline-test--fixture))
         (today (neomoon-progress-timeline-day "2026-11-29"))
         (r (neomoon-progress-timeline-range ms today)))
    (should (= 3 (length ms)))
    (should (= (car r) (- (neomoon-progress-timeline-day "2026-11-02") 2)))
    (should (= (cdr r) (+ today 2)))))

(ert-deftest neomoon-progress-timeline-test-svg ()
  (let* ((ms (neomoon-progress-timeline-read neomoon-progress-timeline-test--fixture))
         (drawn (neomoon-progress-timeline-svg ms 800 (neomoon-progress-timeline-day "2026-11-29"))))
    (should (= (dom-attr (car drawn) 'width) 800))
    (should (= 4 (/ (dom-attr (car drawn) 'height) (cdr drawn))))))

(ert-deftest neomoon-progress-timeline-test-row-uniforms ()
  (let* ((lo (neomoon-progress-timeline-day "2026-11-30")) (hi (+ lo 14)))
    (pcase-let ((`(,p ,q) (neomoon-progress-timeline-row-uniforms
                           '(:state doing :start "2026-11-30" :end "2026-12-07") lo hi (+ lo 7))))
      (should (equal p [0.0 0.5 0.5 0.0]))
      (should (equal q [0.0 0.5 1.0 0.0])))
    (should (= 2.0 (aref (car (neomoon-progress-timeline-row-uniforms '(:state todo) lo hi lo)) 3)))
    (should (= 3.0 (aref (car (neomoon-progress-timeline-row-uniforms nil lo hi lo)) 3)))))

(ert-deftest neomoon-progress-timeline-test-gpu-rows-are-surfaces ()
  (let ((neomoon-progress-timeline-file neomoon-progress-timeline-test--fixture)
        (widgetry-scene-backend 'gpu) (made 0))
    (cl-letf (((symbol-function 'neomacs-surface-create) (lambda (&rest _) (cl-incf made)))
              ((symbol-function 'neomacs-surface-destroy) #'ignore)
              ((symbol-function 'display-images-p) (lambda (&rest _) t))
              ((symbol-function 'get-buffer-window) (lambda (&rest _) (selected-window)))
              ((symbol-function 'window-body-width) (lambda (&rest _) 900)))
      (with-temp-buffer
        (neomoon-progress-timeline-refresh t)
        (should (= made 4))
        (let ((shown nil))
          (cl-loop for pos from (point-min) below (point-max)
                   for d = (get-text-property pos 'display)
                   when (eq (car-safe d) 'surface) do (cl-pushnew (plist-get (cdr d) :id) shown))
          (should (equal (sort shown #'<) '(1 2 3 4))))
        (should (string-match-p "Milestones" (buffer-string)))))))

;;; neomoon-progress-timeline-test.el ends here
