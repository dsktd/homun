;;; neomoon-usage-test.el --- ERT for neomoon-usage -*- lexical-binding: t -*-
(require 'ert)
(require 'neomoon-usage)

(defconst neomoon-usage-test--now 1000000.0)

(defun neomoon-usage-test--data (&rest over)
  (append over (list :five 42 :five-reset (+ neomoon-usage-test--now 4800)
                     :seven 66 :seven-reset (+ neomoon-usage-test--now (* 3.2 86400)))))

(ert-deftest neomoon-usage-format-compact-text ()
  (should (equal (substring-no-properties
                  (neomoon-usage-format-string (neomoon-usage-test--data) 'compact neomoon-usage-test--now))
                 "5h 42% ↻1:20 · 7d 66% ↻3d")))

(ert-deftest neomoon-usage-format-full-has-bars ()
  (let ((s (substring-no-properties
            (neomoon-usage-format-string (neomoon-usage-test--data) 'full neomoon-usage-test--now))))
    (should (string-match-p "5h [█░]+ 42%" s))
    (should (string-match-p "7d [█░]+ 66%" s))))

(ert-deftest neomoon-usage-no-data ()
  (should (equal (substring-no-properties (neomoon-usage-format-string nil 'full)) "usage ?"))
  (should (equal (substring-no-properties (neomoon-usage-format-string '(:five nil) 'compact)) "usage ?")))

(ert-deftest neomoon-usage-no-5h-part-without-a-live-window ()
  (let ((s (neomoon-usage-format-string (list :seven 66 :seven-reset (+ neomoon-usage-test--now 86400))
                                        'compact neomoon-usage-test--now)))
    (should (equal (substring-no-properties s) "7d 66% ↻1d"))))

(ert-deftest neomoon-usage-thresholds-pick-faces ()
  (should (eq (neomoon-usage-face 10) 'neomoon-usage-normal))
  (should (eq (neomoon-usage-face 74.9) 'neomoon-usage-normal))
  (should (eq (neomoon-usage-face 75) 'neomoon-usage-warning))
  (should (eq (neomoon-usage-face 89) 'neomoon-usage-warning))
  (should (eq (neomoon-usage-face 90) 'neomoon-usage-error))
  (let ((s (neomoon-usage-format-string (neomoon-usage-test--data :five 91) 'compact neomoon-usage-test--now)))
    (should (eq (get-text-property 0 'face s) 'neomoon-usage-error))))

(ert-deftest neomoon-usage-reset-formatting ()
  (should (equal (neomoon-usage-reset-text 2520) "42m"))
  (should (equal (neomoon-usage-reset-text 4800) "1:20"))
  (should (equal (neomoon-usage-reset-text 3600) "1:00"))
  (should (equal (neomoon-usage-reset-text (* 3.2 86400)) "3d"))
  (should (equal (neomoon-usage-reset-text -5) "0m")))

(defmacro neomoon-usage-test--at-nine (&rest body)
  "BODY with `now' at local 09:00 of a fixed day."
  `(let ((now (float-time (encode-time 0 0 9 10 6 2026)))) ,@body))

(defun neomoon-usage-test--shown (data style now)
  (substring-no-properties (neomoon-usage-format-string data style now)))

(ert-deftest neomoon-usage-marker-today ()
  (neomoon-usage-test--at-nine
   (let ((data (list :five 80 :five-reset (+ now 7200) :five-exhausted (+ now 3600)
                     :seven 10 :seven-reset (+ now 86400))))
     (should (string-suffix-p "5h ⚠ out today 10:00" (neomoon-usage-test--shown data 'full now)))
     (should (string-suffix-p "5h⚠ 10:00" (neomoon-usage-test--shown data 'compact now))))))

(ert-deftest neomoon-usage-marker-tomorrow ()
  (neomoon-usage-test--at-nine
   (let ((data (list :five 10 :five-reset (+ now 7200) :seven 66 :seven-reset (+ now (* 2 86400))
                     :seven-exhausted (+ now (* 20 3600)))))
     (should (string-suffix-p "7d ⚠ out tomorrow 05:00" (neomoon-usage-test--shown data 'full now)))
     (should (string-suffix-p "7d⚠ tmrw 05:00" (neomoon-usage-test--shown data 'compact now))))))

(ert-deftest neomoon-usage-marker-weekday ()
  (neomoon-usage-test--at-nine
   (let* ((at (+ now (* 3 86400)))
          (data (list :five 10 :five-reset (+ now 7200) :seven 66 :seven-reset (+ at 86400)
                      :seven-exhausted at)))
     (should (string-suffix-p (format-time-string "7d ⚠ out %a 09:00" at)
                              (neomoon-usage-test--shown data 'full now))))))

(ert-deftest neomoon-usage-forecast-text ()
  (neomoon-usage-test--at-nine
   (let* ((reset (+ now (* 30 3600)))
          (data (list :five 10 :five-reset (+ now 7200) :seven 66 :seven-rate 1.7
                      :seven-reset reset :seven-exhausted (+ now (* 20 3600)))))
     (should (equal (neomoon-usage-forecast-text data now)
                    (format "At the last 24h pace (1.7%%/h), the 7-day limit runs out tomorrow 05:00, 10h before it resets at tomorrow 15:00."))))
   ;; exhausted only after the reset, or never: no forecast
   (should-not (neomoon-usage-forecast-text
                (neomoon-usage-test--data :five-exhausted (+ now 9000)) now))
   (should-not (neomoon-usage-forecast-text (neomoon-usage-test--data) now))))

(ert-deftest neomoon-usage-cache-reads-once-per-interval ()
  (let* ((neomoon-usage--cache nil) (neomoon-usage--timer nil) (reads 0)
        (neomoon-usage-read-function (lambda () (cl-incf reads) (list :five reads))))
    (should (equal (neomoon-usage-data) '(:five 1)))
    (should (equal (neomoon-usage-data) '(:five 1)))
    (should (= reads 1))
    ;; the timer's refresh replaces it
    (neomoon-usage-refresh)
    (should (equal (neomoon-usage-data) '(:five 2)))
    ;; with no timer a stale cache is read again; with one, never from a getter
    (setcar neomoon-usage--cache (- (float-time) 1000))
    (should (equal (neomoon-usage-data) '(:five 3)))
    (setq neomoon-usage--timer 'running)
    (setcar neomoon-usage--cache (- (float-time) 1000))
    (should (equal (neomoon-usage-data) '(:five 3)))
    (should (= reads 3))))

(ert-deftest neomoon-usage-reader-error-is-cached-as-no-data ()
  (let* ((neomoon-usage--cache nil) (neomoon-usage--timer nil) (reads 0)
        (neomoon-usage-read-function (lambda () (cl-incf reads) (error "no db"))))
    (should-not (neomoon-usage-data))
    (should-not (neomoon-usage-data))
    (should (= reads 1))))

(ert-deftest neomoon-usage-frame-position-follows-the-tab-bar ()
  "Position `frame': the tab bar where the frame has one, else the header lines."
  (let ((neomoon-usage-position 'frame) (neomoon-usage--segment "5h 40%") (tab-lines nil))
    (cl-letf (((symbol-function 'frame-parameter)
               (lambda (_f p) (and (eq p 'tab-bar-lines) tab-lines))))
      (setq tab-lines 1)
      (should (eq (neomoon-usage-frame-spot) 'tab-bar))
      (should-not (neomoon-usage-header-p))
      (setq tab-lines 0)
      (should (eq (neomoon-usage-frame-spot) 'header))
      (should (neomoon-usage-header-p))
      (with-temp-buffer (should (equal (neomoon-usage-header) "5h 40% ")))
      (let ((neomoon-usage-position 'mode-line)) (should-not (neomoon-usage-header-p))))))

(ert-deftest neomoon-usage-click-opens-the-forecast-dashboard ()
  (let (opened (neomoon-usage-action 'grafana) (neomoon-usage-url "http://x/forecast"))
    (cl-letf (((symbol-function 'browse-url) (lambda (u &rest _) (setq opened u))))
      (funcall (lookup-key (get-text-property 0 'keymap (neomoon-usage-format-string nil 'full))
                           [mode-line mouse-1])))
    (should (equal opened "http://x/forecast"))))

(defconst neomoon-usage-test--forecast
  "{\"now\": 1, \"five_hour\": {\"used\": 3, \"resets_at\": 9}, \"seven_day\": {\"used\": 4}, \"series\": [[1,2],[3,4]], \"burn\": {}}")

(ert-deftest neomoon-usage-forecast-skips-its-series ()
  (with-temp-buffer
    (insert neomoon-usage-test--forecast)
    (let ((alist (neomoon-usage--parse-forecast)))
      (should (equal (alist-get 'used (alist-get 'five_hour alist)) 3))
      (should (equal (alist-get 'used (alist-get 'seven_day alist)) 4))
      (should-not (alist-get 'series alist))))
  (with-temp-buffer                     ; no series before the keys: the whole file
    (insert "{\"series\": [1], \"five_hour\": {\"used\": 5}}")
    (should (equal (alist-get 'used (alist-get 'five_hour (neomoon-usage--parse-forecast))) 5))))

(ert-deftest neomoon-usage-forecast-is-not-reparsed-when-unchanged ()
  (let* ((file (make-temp-file "forecast")) (neomoon-usage-forecast-file file)
         (neomoon-store--registry (make-hash-table :test #'equal)) (parses 0))
    (unwind-protect
        (progn
          (write-region neomoon-usage-test--forecast nil file nil 'quiet)
          (cl-letf (((symbol-function 'neomoon-usage--parse-forecast)
                     (lambda () (cl-incf parses) nil))
                    ((symbol-function 'claude-agent--select) (lambda (&rest _) nil)))
            (dotimes (_ 3) (neomoon-usage--read))
            (should (= parses 1))))
      (delete-file file))))
