;;; neomoon-role-tabs-test.el --- ERT for neomoon-role-tabs -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -l tests/el/neomoon-role-tabs-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'neomoon-role-tabs)

(defmacro neomoon-role-tabs-test--with (rows &rest body)
  "Run BODY with the role tabs reading ROWS, (ROLE STATE UNREAD) each, and \"coach\" current."
  (declare (indent 1))
  `(let ((neomoon-role-tabs--cache
          (mapcar (lambda (r) (list (nth 0 r) (upcase (nth 0 r)) (nth 1 r) (nth 2 r))) ,rows)))
     (cl-letf (((symbol-function 'neomoon-role-current) (lambda () "coach")))
       ,@body)))

(defun neomoon-role-tabs-test--face (item)
  (get-text-property 0 'face (nth 2 item)))

(ert-deftest neomoon-role-tabs-one-item-per-role-current-marked ()
  (neomoon-role-tabs-test--with '(("manager" nil 0) ("coach" nil 0))
    (let ((items (neomoon-role-tabs-format)))
      (should (equal '("MANAGER" "COACH") (mapcar (lambda (i) (string-trim (nth 2 i))) items)))
      (should (memq 'tab-bar-tab (neomoon-role-tabs-test--face (nth 1 items))))
      (should (memq 'tab-bar-tab-inactive (neomoon-role-tabs-test--face (nth 0 items)))))))

(ert-deftest neomoon-role-tabs-unread-count-and-attention ()
  (neomoon-role-tabs-test--with '(("manager" nil 3) ("coach" nil 2) ("voice" waiting 0) ("mechanic" working 0))
    (let ((items (neomoon-role-tabs-format)))
      (should (equal "MANAGER 3" (string-trim (nth 2 (nth 0 items)))))
      (should (memq 'neomoon-role-tab-attention (neomoon-role-tabs-test--face (nth 0 items))))
      ;; the role shown has nothing to catch up on
      (should-not (memq 'neomoon-role-tab-attention (neomoon-role-tabs-test--face (nth 1 items))))
      (should (memq 'neomoon-role-tab-attention (neomoon-role-tabs-test--face (nth 2 items))))
      (should (string-match-p "!" (nth 2 (nth 2 items))))
      (should-not (memq 'neomoon-role-tab-attention (neomoon-role-tabs-test--face (nth 3 items))))
      (should (string-match-p "…" (nth 2 (nth 3 items)))))))

(ert-deftest neomoon-role-tabs-click-goes-to-the-role ()
  (neomoon-role-tabs-test--with '(("manager" nil 0) ("coach" nil 0))
    (let (went)
      (cl-letf (((symbol-function 'neomoon-role--go) (lambda (role) (setq went role))))
        (call-interactively (nth 3 (nth 0 (neomoon-role-tabs-format))))
        (should (equal "manager" went))))))

(ert-deftest neomoon-role-tabs-click-raises-the-frame-showing-the-role ()
  (neomoon-role-tabs-test--with '(("manager" nil 0) ("coach" nil 0))
    (let (went focused)
      (cl-letf (((symbol-function 'neomoon-role-frame) (lambda (role) (and (equal role "manager") 'other)))
                ((symbol-function 'select-frame-set-input-focus) (lambda (f) (setq focused f)))
                ((symbol-function 'neomoon-role--show) (lambda (role) (setq went role))))
        (call-interactively (nth 3 (nth 0 (neomoon-role-tabs-format))))
        (should (eq 'other focused))
        (should-not went)
        (call-interactively (nth 3 (nth 1 (neomoon-role-tabs-format))))
        (should (equal "coach" went))))))

(ert-deftest neomoon-role-tabs-elsewhere-mark ()
  (neomoon-role-tabs-test--with '(("manager" nil 0) ("coach" nil 0))
    (cl-letf (((symbol-function 'neomoon-role-frame) (lambda (role) (and (equal role "manager") 'other))))
      (let ((items (neomoon-role-tabs-format)))
        (should (string-match-p "⧉" (nth 2 (nth 0 items))))
        (should-not (string-match-p "⧉" (nth 2 (nth 1 items))))))))

(ert-deftest neomoon-role-tab-detach-picks-the-role-and-moves-home ()
  (let (shown made)
    (cl-letf (((symbol-function 'neomoon-role-current) (lambda () "coach"))
              ((symbol-function 'neomoon-role-list) (lambda () '("coach" "manager")))
              ((symbol-function 'neomoon-role-frame) (lambda (_) nil))
              ((symbol-function 'neomoon-role--phone-p) #'ignore)
              ((symbol-function 'claude-role-name) #'identity)
              ((symbol-function 'display-graphic-p) (lambda (&rest _) t))
              ((symbol-function 'make-frame) (lambda (&rest _) (setq made (selected-frame))))
              ((symbol-function 'neomoon-layout-apply) #'ignore)
              ((symbol-function 'select-frame-set-input-focus) #'ignore)
              ((symbol-function 'neomoon-role--show) (lambda (role) (push role shown))))
      (let ((noninteractive nil))
        (neomoon-role-tab-detach "coach"))
      (should made)
      ;; home left to the other role first, then the new frame shows the detached one
      (should (equal '("manager" "coach") (reverse shown))))))

(ert-deftest neomoon-role-tab-detach-noop-in-batch ()
  (let (made)
    (cl-letf (((symbol-function 'make-frame) (lambda (&rest _) (setq made t))))
      (neomoon-role-tab-detach "coach")
      (should-not made))))

(ert-deftest neomoon-role-tab-detach-focuses-existing-frame ()
  (let (focused made)
    (cl-letf (((symbol-function 'neomoon-role-frame) (lambda (_) 'other))
              ((symbol-function 'neomoon-role--phone-p) #'ignore)
              ((symbol-function 'display-graphic-p) (lambda (&rest _) t))
              ((symbol-function 'select-frame-set-input-focus) (lambda (f) (setq focused f)))
              ((symbol-function 'make-frame) (lambda (&rest _) (setq made t))))
      (let ((noninteractive nil))
        (neomoon-role-tab-detach "coach"))
      (should (eq 'other focused))
      (should-not made))))

(ert-deftest neomoon-role-tabs-change-forgets-the-rows ()
  (let ((neomoon-role-tabs--cache '(old)))
    (neomoon-role-tabs-changed)
    (should (eq 'none neomoon-role-tabs--cache))))

(provide 'neomoon-role-tabs-test)
;;; neomoon-role-tabs-test.el ends here

(ert-deftest neomoon-role-frame-reads-other-frames-without-selecting-them ()
  "The lookup runs on every tab bar redraw: it asks each frame by argument and
never selects one (selecting frames in redisplay moves focus and point)."
  (let ((buf (generate-new-buffer " t")) (asked nil))
    (unwind-protect
        (cl-letf (((symbol-function 'neomoon-role--phone-p) #'ignore)
                  ((symbol-function 'frame-list) (lambda () (list (selected-frame) 'f2)))
                  ((symbol-function 'window-list) (lambda (&rest _) (list 'w2)))
                  ((symbol-function 'window-buffer) (lambda (_) buf))
                  ((symbol-function 'claude-transcript-buffer-p) (lambda () t))
                  ((symbol-function 'select-frame) (lambda (&rest _) (error "selected a frame")))
                  ((symbol-function 'neomoon-role-current)
                   (lambda (&optional frame) (push frame asked) (if (eq frame 'f2) "mechanic" "manager"))))
          (should (eq 'f2 (neomoon-role-frame "mechanic")))
          (should (memq 'f2 asked)))
      (kill-buffer buf))))
