;;; neomoon-layout-sides-test.el --- ERT for the side-window rules of neomoon-layout.el -*- lexical-binding: t -*-

(require 'ert)
(require 'neomoon-layout)
(require 'claude-attn)

(defmacro neomoon-layout-sides-test--wide (&rest body)
  "Run BODY in a built wide layout (nothing filled), the windows restored after."
  (declare (indent 0))
  `(let ((neomoon-layout-lock t) (neomoon-layout-narrow-width 1)
         (neomoon-layout-orientation 'wide) (neomoon-layout-compose-lines 4)
         (config (current-window-configuration)))
     (unwind-protect
         (progn (neomoon-layout--install) (neomoon-layout--build) ,@body)
       (let ((ignore-window-parameters t) (neomoon-layout-lock nil))
         (neomoon-layout-lock-apply)
         (set-window-configuration config)))))

(defun neomoon-layout-sides-test--lands (name side slot)
  "Display buffer NAME and check it is in the SIDE window of SLOT, of the region
the layout gives it."
  (let* ((buffer (get-buffer-create name))
         (window (display-buffer buffer)))
    (should (window-live-p window))
    (should (eq buffer (window-buffer window)))
    (should (eq side (window-parameter window 'window-side)))
    (should (= slot (window-parameter window 'window-slot)))
    (should (eq window (neomoon-layout-window (neomoon-layout-region buffer))))
    (kill-buffer buffer)))

(ert-deftest neomoon-layout-sides-board-lands-in-the-left-column ()
  (neomoon-layout-sides-test--wide
    (neomoon-layout-sides-test--lands "*claude-board*" 'left 0)))

(ert-deftest neomoon-layout-sides-stage-buffers-land-in-the-right-column-slot-0 ()
  (neomoon-layout-sides-test--wide
    (dolist (name '("*homun: activity*" "*stage test*" "some-file.txt"))
      (neomoon-layout-sides-test--lands name 'right 0))))

(ert-deftest neomoon-layout-sides-transcript-and-compose-stay-the-main-window ()
  (neomoon-layout-sides-test--wide
    (dolist (region '(transcript compose))
      (should-not (window-parameter (neomoon-layout-window region) 'window-side)))
    (should (eq (window-main-window) (window-parent (neomoon-layout-window 'transcript))))
    (should (= (window-left-column (neomoon-layout-window 'transcript))
               (window-left-column (neomoon-layout-window 'compose))))
    (should (< (window-top-line (neomoon-layout-window 'transcript))
               (window-top-line (neomoon-layout-window 'compose))))))

(ert-deftest neomoon-layout-sides-survive-delete-other-windows ()
  (neomoon-layout-sides-test--wide
    (let ((stage (neomoon-layout-window 'stage)) (board (neomoon-layout-window 'board)))
      (dolist (region '(transcript compose))
        (select-window (neomoon-layout-window region))
        (delete-other-windows)
        (should (window-live-p stage))
        (should (window-live-p board))
        (should (eq stage (neomoon-layout-window 'stage)))))))

(ert-deftest neomoon-layout-sides-survive-popups ()
  (neomoon-layout-sides-test--wide
    (let ((windows (mapcar #'cdr (neomoon-layout--windows))))
      (dolist (name '("*Help*" "*Completions*" "*Messages*" "*scratch-popup*"))
        (display-buffer (get-buffer-create name)))
      (dolist (w windows) (should (window-live-p w)))
      (should (equal (sort (mapcar #'car (neomoon-layout--windows)) #'string<)
                     '(board compose stage transcript))))))

(ert-deftest neomoon-layout-sides-slots-are-set-before-a-state-is-put ()
  (neomoon-layout-sides-test--wide
    (let ((state (window-state-get (frame-root-window) t)))
      (setq window-sides-slots '(nil nil nil nil))
      (neomoon-layout--state-put state)
      (should (equal neomoon-layout-sides-slots window-sides-slots))
      (should (eq 'left (window-parameter (neomoon-layout-window 'board) 'window-side)))
      (should (= 0(window-parameter (neomoon-layout-window 'board) 'window-slot))))))

(ert-deftest neomoon-layout-sides-narrow-keeps-its-tree ()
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

(ert-deftest neomoon-layout-sides-quit-window-keeps-a-region-window ()
  (neomoon-layout-sides-test--wide
    (let ((stage (neomoon-layout-window 'stage))
          (first (get-buffer-create "*stage test*")))
      (dolist (kill '(nil t))
        (let ((alerts (get-buffer-create claude-attn-alert-buffer)))
          (neomoon-layout-show first stage)
          (neomoon-layout-show alerts stage)
          (with-selected-window stage (quit-window kill))
          (should (window-live-p stage))
          (should (eq stage (neomoon-layout-window 'stage)))
          (should (eq 'right (window-parameter stage 'window-side)))
          (should-not (eq alerts (window-buffer stage)))
          (when kill (should-not (buffer-live-p alerts)))))
      (let ((alerts (get-buffer-create claude-attn-alert-buffer)))
        (neomoon-layout-show alerts stage)
        (kill-buffer alerts)
        (should (window-live-p stage))
        (should (buffer-live-p (window-buffer stage)))))))

(ert-deftest neomoon-layout-sides-quit-and-dismiss-unlocked-keep-the-window ()
  (neomoon-layout-sides-test--wide
    (neomoon-layout-lock-apply 'off)
    (let* ((stage (neomoon-layout-window 'stage))
           (alerts (get-buffer-create claude-attn-alert-buffer)))
      (neomoon-layout-show alerts stage)
      (set-window-parameter stage 'quit-restore
                            (list 'window 'window (get-buffer-create "*prev*") alerts))
      (with-selected-window stage (quit-window))
      (should (window-live-p stage))
      (neomoon-layout-show alerts stage)
      (let ((claude-attn-alerts nil))
        (claude-attn--alert-draw))
      (should (window-live-p stage))
      (should-not (eq alerts (window-buffer stage))))))

(provide 'neomoon-layout-sides-test)
;;; neomoon-layout-sides-test.el ends here
