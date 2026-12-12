;;; neomoon-view-test.el --- the render core keeps unchanged nodes  -*- lexical-binding: t -*-

(require 'ert)
(require 'neomoon-view)
(require 'neomoon-stage-store)
(require 'widgetry-buttons)

(defun neomoon-view-test--draw (nodes)
  (neomoon-view-draw
   (mapcar (lambda (n) (list (car n) (cdr n) (cdr n))) nodes)
   (lambda (label)
     (if (string-prefix-p "btn:" label)
         (widget-create 'widgetry-buttons :buttons (list (list :label (substring label 4) :notify #'ignore)))
       (insert label))
     (insert "\n"))))

(defun neomoon-view-test--widget (key)
  (widget-at (car (neomoon-view-region key))))

(ert-deftest neomoon-view-refresh-keeps-unchanged-nodes ()
  (with-temp-buffer
    (neomoon-view-test--draw '((a . "one") (b . "btn:Allow") (c . "three")))
    (let ((w (neomoon-view-test--widget 'b)) (from (car (neomoon-view-region 'b))))
      (should w)
      (neomoon-view-test--draw '((new . "zero") (a . "ONE") (b . "btn:Allow") (c . "three")))
      (should (eq w (neomoon-view-test--widget 'b)))
      (should (> (car (neomoon-view-region 'b)) from))
      (should (eq 'b (neomoon-view-key-at (car (neomoon-view-region 'b)))))
      (should (equal (buffer-string) (concat "zero\nONE\n" (buffer-substring (car (neomoon-view-region 'b))
                                                                            (cdr (neomoon-view-region 'b)))
                                             "three\n")))
      (neomoon-view-test--draw '((b . "btn:Allow")))
      (should (eq w (neomoon-view-test--widget 'b)))
      (should (null (neomoon-view-region 'a))))))

(ert-deftest neomoon-view-click-survives-refresh-between-press-and-release ()
  (with-temp-buffer
    (neomoon-view-test--draw '((a . "one") (b . "btn:Allow")))
    (let* ((pressed (neomoon-view-test--widget 'b)))
      ;; a refresh lands while the button is down: a card arrives above, `a' changes
      (neomoon-view-test--draw '((x . "new card") (a . "two") (b . "btn:Allow")))
      (let ((released (widget-at (marker-position (widget-get pressed :from)))))
        (should (eq pressed released))
        (should (<= (widget-get pressed :from) (point-max)))))))

(ert-deftest neomoon-view-changed-node-under-a-press-waits ()
  (with-temp-buffer
    (neomoon-view-test--draw '((a . "btn:Allow")))
    (let* ((w (neomoon-view-test--widget 'a))
           (widgetry-mouse-down (float-time))
           (widgetry-mouse-down-at (copy-marker (car (neomoon-view-region 'a)))))
      (cl-letf (((symbol-function 'run-with-timer) #'ignore))
        (neomoon-view-test--draw '((a . "btn:Deny"))))
      (should (eq w (neomoon-view-test--widget 'a))))
    (let ((widgetry-mouse-down nil) (widgetry-active-gesture nil))
      (neomoon-view-test--draw '((a . "btn:Deny")))
      (should (string-match-p "Deny" (buffer-string))))))

(ert-deftest neomoon-view-stage-scene-redraw-keeps-the-allow-button ()
  (let* ((id "view-t")
         (root (lambda (n) `((type . "col")
                             (children ((type . "text") (id . "title") (text . ,(format "%d waiting" n)))
                                       ((type . "row") (id . "head-1")
                                        (children ((type . "widget") (kind . "button") (id . "approve-1-allow")
                                                   (label . "Allow"))))))))
         (s (neomoon-stage-scene--make :id id :root (funcall root 1))))
    (with-current-buffer (neomoon-stage-render s)
      (goto-char (point-min))
      (search-forward "Allow")
      (let ((w (widget-at (1- (point)))))
        (should w)
        (setf (neomoon-stage-scene-root s) (funcall root 2))
        (neomoon-stage-render s)
        (should (string-match-p "2 waiting" (buffer-string)))
        (should (eq w (widget-at (car (neomoon-view-region "head-1"))))))
      (kill-buffer))))

;; A press is known by its node and part: a release lands on the same (KEY . PART)
;; even after the node it pressed was drawn again (new widget, same place).
(ert-deftest neomoon-view-release-hits-the-pressed-node-and-part ()
  (with-temp-buffer
    (neomoon-view-test--draw '((a . "btn:Allow") (b . "btn:Deny")))
    (let* ((w (neomoon-view-test--widget 'a))
           (widgetry-press-target (widgetry-target-at (car (neomoon-view-region 'a)))))
      (should (equal widgetry-press-target '(a . 0)))
      (should-not (widgetry-on-target-p (car (neomoon-view-region 'b)) w))
      ;; the press's node is redrawn: the old widget is gone, the release still hits
      (neomoon-view-reset)
      (neomoon-view-test--draw '((x . "card") (a . "btn:Allow") (b . "btn:Deny")))
      (should (widgetry-on-target-p (car (neomoon-view-region 'a)) w))
      (should-not (widgetry-on-target-p (car (neomoon-view-region 'b)) w)))))

;; A widget pressed before its node was drawn again acts as the new one in its place.
(ert-deftest neomoon-view-live-widget-replaces-the-dead-one ()
  (with-temp-buffer
    (neomoon-view-test--draw '((a . "btn:Allow") (b . "btn:Deny")))
    (let* ((w (neomoon-view-test--widget 'a))
           (widgetry-mouse-down-at (copy-marker (car (neomoon-view-region 'a))))
           (widgetry-press-target (widgetry-target-at (car (neomoon-view-region 'a)))))
      (should (eq (widgetry-live w) w))
      (neomoon-view-reset)
      (neomoon-view-test--draw '((x . "card") (a . "btn:Allow") (b . "btn:Deny")))
      (let ((new (neomoon-view-test--widget 'a)))
        (should-not (eq new w))
        (should (eq (widgetry-live w) new))))))

;; A printer that leaves point inside what it inserted (as `make-vtable' does): two
;; redraws of a changed node still leave one copy.
(ert-deftest neomoon-view-printer-leaving-point-early-keeps-one-copy ()
  (with-temp-buffer
    (let ((draw (lambda (text)
                  (neomoon-view-draw (list (list 'top "t" "top") (list 'tab text text))
                                     (lambda (s) (let ((p (point))) (insert s "\n") (goto-char p)))))))
      (funcall draw "row1")
      (funcall draw "row2")
      (funcall draw "row3")
      (should (equal (buffer-string) "top\nrow3\n")))))

;; An animation frame updates one node and leaves the rest as they are.
(ert-deftest neomoon-view-update-redraws-only-its-node ()
  (with-temp-buffer
    (let ((printed nil))
      (neomoon-view-draw (list (list 'a "1" "a") (list 'b "1" "b"))
                         (lambda (s) (push s printed) (insert s "\n")))
      (setq printed nil)
      (neomoon-view-update (list 'b "2" "b2"))
      (should (equal printed '("b2")))
      (should (equal (buffer-string) "a\nb2\n")))))

(ert-deftest neomoon-view-test-tick-without-function-is-skipped ()
  "A shown page whose timer has no tick function stops once, never a timer error."
  (with-temp-buffer
    (neomoon-sched-every 3600 #'ignore (neomoon-view--ticker))
    (let ((buf (current-buffer)) (msgs 0))
      (cl-letf (((symbol-function 'get-buffer-window) (lambda (&rest _) t))
                ((symbol-function 'message) (lambda (&rest _) (cl-incf msgs))))
        (neomoon-view--tick-run buf)
        (should-not (neomoon-sched-next-time (neomoon-view--ticker)))
        (should (= msgs 1))
        (setq neomoon-view--tick 'neomoon-view-test--unbound-fn)
        (neomoon-view--tick-run buf)
        (should (= msgs 2))))))

(ert-deftest neomoon-view-test-tick-start-needs-a-tick ()
  (with-temp-buffer
    (neomoon-view--tick-start)
    (should-not (neomoon-sched-next-time (neomoon-view--ticker)))))

(provide 'neomoon-view-test)
