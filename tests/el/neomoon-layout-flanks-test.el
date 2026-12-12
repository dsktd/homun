;;; neomoon-layout-flanks-test.el --- ERT for the flanks and areas of neomoon-layout.el -*- lexical-binding: t -*-

(require 'ert)
(require 'neomoon-layout)
(require 'claude-attn)

(defmacro neomoon-layout-flanks-test--wide (&rest body)
  "Run BODY in a built wide layout (nothing filled), the windows restored after."
  (declare (indent 0))
  `(let ((neomoon-layout-lock t) (neomoon-layout-narrow-width 1)
         (neomoon-layout-orientation 'wide) (neomoon-layout-compose-lines 4)
         (window-min-width 4) (window-min-height 2)
         (config (current-window-configuration)))
     (unwind-protect
         (progn (set-frame-size (selected-frame) 160 50)
                (neomoon-layout--install) (neomoon-layout--build) ,@body)
       (let ((ignore-window-parameters t) (neomoon-layout-lock nil))
         (neomoon-layout-lock-apply)
         (set-window-configuration config)))))

(defun neomoon-layout-flanks-test--lands (name edge)
  "Display buffer NAME: it is in its region's window, a full-height ordinary
window at EDGE (`left' or `right') of the frame."
  (let* ((buffer (get-buffer-create name))
         (window (display-buffer buffer))
         (root (frame-root-window)))
    (should (window-live-p window))
    (should (eq buffer (window-buffer window)))
    (should-not (window-parameter window 'window-side))
    (should (eq window (neomoon-layout-window (neomoon-layout-region buffer))))
    (should (= (window-total-height window) (window-total-height root)))
    (should (if (eq edge 'left)
                (= 0 (window-left-column window))
              (= (window-total-width root)
                 (+ (window-left-column window) (window-total-width window)))))
    (kill-buffer buffer)))

(ert-deftest neomoon-layout-flanks-board-lands-in-the-left-column ()
  (neomoon-layout-flanks-test--wide
    (neomoon-layout-flanks-test--lands "*claude-board*" 'left)))

(ert-deftest neomoon-layout-flanks-stage-buffers-land-in-the-right-column ()
  (neomoon-layout-flanks-test--wide
    (dolist (name '("*homun: activity*" "*stage test*" "some-file.txt"))
      (neomoon-layout-flanks-test--lands name 'right))))

(ert-deftest neomoon-layout-flanks-transcript-over-compose-between ()
  (neomoon-layout-flanks-test--wide
    (let ((transcript (neomoon-layout-window 'transcript))
          (compose (neomoon-layout-window 'compose)))
      (should (= (window-left-column transcript) (window-left-column compose)))
      (should (< (window-top-line transcript) (window-top-line compose)))
      (should (< (window-left-column (neomoon-layout-window 'board))
                 (window-left-column transcript)
                 (window-left-column (neomoon-layout-window 'stage)))))))

(ert-deftest neomoon-layout-flanks-survive-delete-other-windows ()
  (neomoon-layout-flanks-test--wide
    (let ((windows (mapcar #'cdr (neomoon-layout--windows))))
      (dolist (region '(transcript compose stage board))
        (select-window (neomoon-layout-window region))
        (delete-other-windows)
        (dolist (w windows) (should (window-live-p w)))))))

(ert-deftest neomoon-layout-flanks-survive-popups ()
  (neomoon-layout-flanks-test--wide
    (let ((windows (mapcar #'cdr (neomoon-layout--windows))))
      (dolist (name '("*Help*" "*Completions*" "*Messages*" "*scratch-popup*"))
        (display-buffer (get-buffer-create name)))
      (dolist (w windows) (should (window-live-p w)))
      (should (equal (sort (mapcar #'car (neomoon-layout--windows)) #'string<)
                     '(board compose stage transcript))))))

(ert-deftest neomoon-layout-flanks-every-region-splits-both-ways ()
  "A region splits right and below (C-x 3, C-x 2, SPC w v / s): the region keeps
its window and the new one is an area that takes any buffer and can be closed."
  (neomoon-layout-flanks-test--wide
    (dolist (region '(transcript compose stage board))
      (dolist (side '(right below))
        (let ((window (neomoon-layout-window region)))
          (with-selected-window window
            (let* ((this-command (if (eq side 'right) 'split-window-right 'split-window-below))
                   (new (funcall this-command)))
              (should (window-live-p new))
              (should (eq window (neomoon-layout-window region)))
              (should (window-parameter new 'neomoon-area))
              (should-not (window-parameter new 'neomoon-region))
              (should-not (window-dedicated-p new))
              (should (window-parameter new 'header-line-format))
              (should (neomoon-layout--plain-p))
              (set-window-buffer new (get-buffer-create "*area test*"))
              (delete-window new)
              (should-not (window-live-p new)))))))
    (dolist (w (neomoon-layout-areas)) (let ((ignore-window-parameters t)) (delete-window w)))))

(ert-deftest neomoon-layout-flanks-a-popup-split-is-no-area ()
  "A split outside the split commands (a `display-buffer' popup) is a plain window."
  (neomoon-layout-flanks-test--wide
    (let ((new (split-window (neomoon-layout-window 'transcript))))
      (should-not (window-parameter new 'neomoon-area))
      (should-not (window-parameter new 'neomoon-region))
      (should-not (neomoon-layout--plain-p)))))

(ert-deftest neomoon-layout-flanks-an-area-splits-again ()
  (neomoon-layout-flanks-test--wide
    (let* ((this-command 'split-window-below)
           (area (with-selected-window (neomoon-layout-window 'stage) (split-window-below)))
           (again (with-selected-window area (split-window-right))))
      (should (window-parameter again 'neomoon-area))
      (should (= 2 (length (neomoon-layout-areas)))))))

(ert-deftest neomoon-layout-flanks-areas-are-saved-and-put-back ()
  (neomoon-layout-flanks-test--wide
    (let ((area (with-selected-window (neomoon-layout-window 'transcript)
                  (let ((this-command 'split-window-right)) (split-window-right)))))
      (set-window-parameter area 'neomoon-view "Board")
      (let ((state (neomoon-layout--state-tidy (window-state-get (frame-root-window) t))))
        (neomoon-layout--state-put state)
        (mapc #'neomoon-layout--lock-window (neomoon-layout--marked))
        (let ((areas (neomoon-layout-areas)))
          (should (= 1 (length areas)))
          (should (equal "Board" (window-parameter (car areas) 'neomoon-view)))
          (should (eq #'neomoon-layout--split-area (window-parameter (car areas) 'split-window))))
        (should (neomoon-layout--sane-p))
        (should-not (neomoon-layout--differ-reason
                     'wide '(board compose stage transcript)))))))

(ert-deftest neomoon-layout-flanks-an-old-side-window-state-comes-back-splittable ()
  "A layout saved when the board and stage were side windows comes back as
ordinary windows in the same place."
  (neomoon-layout-flanks-test--wide
    (let* ((tag (lambda (state)
                  ;; the saved form of side windows: their parameters
                  (named-let walk ((node state))
                    (cond ((and (consp node) (eq (car node) 'leaf))
                           (let* ((params (alist-get 'parameters (cdr node)))
                                  (side (pcase (alist-get 'neomoon-region params)
                                          ('board 'left) ('stage 'right))))
                             (if side
                                 (cons 'leaf (mapcar (lambda (e)
                                                       (if (eq (car-safe e) 'parameters)
                                                           (append e `((window-side . ,side) (window-slot . 0)))
                                                         e))
                                                     (cdr node)))
                               node)))
                          ((and (consp node) (memq (car node) '(vc hc)))
                           (cons (car node) (mapcar (lambda (c) (walk c)) (cdr node))))
                          (t node)))))
           (state (window-state-get (frame-root-window) t))
           (old (cons (car state) (funcall tag (cdr state)))))
      (neomoon-layout--state-put (neomoon-layout--state-tidy old))
      (dolist (region '(board stage))
        (let ((w (neomoon-layout-window region)))
          (should w)
          (should-not (window-parameter w 'window-side))
          (should (window-live-p (let ((ignore-window-parameters t)) (split-window w nil 'below)))))))))

(ert-deftest neomoon-layout-flanks-narrow-keeps-its-tree ()
  (let ((neomoon-layout-narrow-width 99999) (neomoon-layout-orientation 'wide)
        (config (current-window-configuration)))
    (unwind-protect
        (progn (neomoon-layout--build)
               (should (eq 'narrow (neomoon-layout--shape)))
               (dolist (w (neomoon-layout--windows))
                 (should-not (window-parameter (cdr w) 'window-side))))
      (let ((ignore-window-parameters t) (neomoon-layout-lock nil))
        (neomoon-layout-lock-apply)
        (set-window-configuration config)))))

(ert-deftest neomoon-layout-flanks-quit-window-keeps-a-region-window ()
  (neomoon-layout-flanks-test--wide
    (let ((stage (neomoon-layout-window 'stage))
          (first (get-buffer-create "*stage test*")))
      (dolist (kill '(nil t))
        (let ((alerts (get-buffer-create claude-attn-alert-buffer)))
          (neomoon-layout-show first stage)
          (neomoon-layout-show alerts stage)
          (with-selected-window stage (quit-window kill))
          (should (window-live-p stage))
          (should (eq stage (neomoon-layout-window 'stage)))
          (should-not (eq alerts (window-buffer stage)))
          (when kill (should-not (buffer-live-p alerts)))))
      (let ((alerts (get-buffer-create claude-attn-alert-buffer)))
        (neomoon-layout-show alerts stage)
        (kill-buffer alerts)
        (should (window-live-p stage))
        (should (buffer-live-p (window-buffer stage)))))))

(ert-deftest neomoon-layout-flanks-quit-unlocked-keeps-the-window ()
  (neomoon-layout-flanks-test--wide
    (neomoon-layout-lock-apply 'off)
    (let* ((stage (neomoon-layout-window 'stage))
           (alerts (get-buffer-create claude-attn-alert-buffer)))
      (neomoon-layout-show alerts stage)
      (set-window-parameter stage 'quit-restore
                            (list 'window 'window (get-buffer-create "*prev*") alerts))
      (with-selected-window stage (quit-window))
      (should (window-live-p stage))
      (should-not (eq alerts (window-buffer stage))))))

(provide 'neomoon-layout-flanks-test)
;;; neomoon-layout-flanks-test.el ends here
