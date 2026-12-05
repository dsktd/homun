;;; neomoon-layout-shapes-test.el --- ERT: every shape, flanks on and off, stays sane -*- lexical-binding: t -*-

(require 'ert)
(require 'neomoon-layout)
(require 'neomoon-stage-store)
(require 'neomoon-dock)
(load (expand-file-name "container/experiments/flanks/homun-flanks.el"
                        (locate-dominating-file (or load-file-name default-directory) "container"))
      nil t)

(defmacro neomoon-layout-shapes-test--with (shape flanks &rest body)
  "Build SHAPE with the flanks preset FLANKS (t or nil), run BODY, restore."
  (declare (indent 2))
  `(let ((neomoon-layout-lock t) (neomoon-layout--force-shape ,shape) (neomoon-layout-compose-lines 2)
         (neomoon-layout-flanks-mode nil) (neomoon-stage-tools nil)
         (neomoon-layout-saved-file (make-temp-file "layout-saved"))
         (config (current-window-configuration)))
     (unwind-protect
         (cl-letf (((symbol-function 'neomoon-layout--fill) #'ignore)
                   ((symbol-function 'neomoon-layout--save) #'ignore)
                   ((symbol-function 'neomoon-stage-list) (lambda () nil)))
           (delete-other-windows)
           (when ,flanks (neomoon-layout-flanks-mode 1))
           (neomoon-layout-apply t)
           ,@body)
       (when neomoon-layout-flanks-mode (neomoon-layout-flanks-mode -1))
       (let ((ignore-window-parameters t) (neomoon-layout-lock nil))
         (neomoon-layout-lock-apply)
         (delete-other-windows)
         (set-window-configuration config))
       (delete-file neomoon-layout-saved-file))))

(defconst neomoon-layout-shapes-test--regions
  '((wide board compose stage transcript)
    (portrait board compose dock foot stage transcript)
    (narrow compose foot stage transcript)
    (compact compose transcript)
    (compact-board board compose transcript)))

(ert-deftest neomoon-layout-shapes-every-shape-is-sane ()
  (dolist (flanks '(nil t))
    (dolist (spec neomoon-layout-shapes-test--regions)
      (neomoon-layout-shapes-test--with (car spec) flanks
        (should (eq (car spec) (neomoon-layout--shape)))
        (should (equal (cdr spec) (sort (mapcar #'car (neomoon-layout--windows)) #'string<)))
        (should (neomoon-layout--sane-p))
        (when (eq (car spec) 'wide)
          (should (eq 'left
                      (window-parameter (neomoon-layout-window 'board) 'window-side))))))))

(ert-deftest neomoon-layout-shapes-dock-tab-press-lands-in-the-stage ()
  (dolist (flanks '(nil t))
    (dolist (shape '(wide portrait narrow))
      (neomoon-layout-shapes-test--with shape flanks
        (let ((buffer (generate-new-buffer "*stage test tab*")))
          (unwind-protect
              (progn (neomoon-stage--tab-show buffer)
                     (should (eq (neomoon-layout-window 'stage) (get-buffer-window buffer)))
                     (display-buffer (get-buffer-create "*stage test other*"))
                     (should (eq (window-buffer (neomoon-layout-window 'stage))
                                 (get-buffer "*stage test other*"))))
            (kill-buffer buffer)
            (when (get-buffer "*stage test other*") (kill-buffer "*stage test other*"))))))))

(ert-deftest neomoon-layout-shapes-fix-lines-undoes-a-scaled-state ()
  "A narrow state put over a frame of another height keeps its fixed lines."
  (neomoon-layout-shapes-test--with 'narrow nil
    (let ((foot (neomoon-layout-window 'foot)))
      (let ((window-size-fixed nil)) (window-resize foot 6 nil t))
      (should (> (window-total-height foot) 4))
      (neomoon-layout--fix-lines)
      (should (<= (window-total-height foot) 2)))))

(ert-deftest neomoon-layout-shapes-insane-saved-state-is-refused ()
  "A saved arrangement whose transcript is not the largest window is not used."
  (neomoon-layout-shapes-test--with 'narrow nil
    (let ((stage (neomoon-layout-window 'stage)))
      (let ((window-size-fixed nil) (window-min-height 1) (window-safe-min-height 1))
        (adjust-window-trailing-edge
         stage (- (window-total-height (neomoon-layout-window 'transcript)) 1) nil))
      (should-not (neomoon-layout--sane-p)))))

(provide 'neomoon-layout-shapes-test)
