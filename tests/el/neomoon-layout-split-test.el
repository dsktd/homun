;;; neomoon-layout-split-test.el --- ERT for the phone's width classes -*- lexical-binding: t -*-

(require 'ert)
(require 'neomoon-layout)

(defvar neomoon-layout-split-test--mode nil)

(defmacro neomoon-layout-split-test--at (dp current &rest body)
  "Run BODY with the frame DP wide (density 1, phone) and CURRENT the built shape."
  (declare (indent 2))
  `(let ((neomoon-layout-phone t) (neomoon-layout-density 1.0) (neomoon-layout-phone-mode (or (bound-and-true-p neomoon-layout-split-test--mode) 'auto)))
     (cl-letf (((symbol-function 'frame-pixel-width) (lambda (&optional _) ,dp)))
       (let ((shape (neomoon-layout--pick nil ,current))) ,@body))))

(ert-deftest neomoon-layout-split-width-classes ()
  (let ((neomoon-layout-density 1.0))
    (cl-letf (((symbol-function 'frame-pixel-width) (lambda (&optional _) 400)))
      (should (eq 'compact (neomoon-layout-width-class))))
    (cl-letf (((symbol-function 'frame-pixel-width) (lambda (&optional _) 700)))
      (should (eq 'medium (neomoon-layout-width-class))))
    (cl-letf (((symbol-function 'frame-pixel-width) (lambda (&optional _) 900)))
      (should (eq 'expanded (neomoon-layout-width-class))))))

(ert-deftest neomoon-layout-split-picks-with-hysteresis ()
  (neomoon-layout-split-test--at 400 nil (should (eq shape 'narrow)))
  (neomoon-layout-split-test--at 650 nil (should (eq shape 'split)))
  (neomoon-layout-split-test--at 2000 'narrow (should (eq shape 'split)))
  ;; just past the threshold a folded phone stays single, an unfolded one stays split
  (neomoon-layout-split-test--at 620 'narrow (should (eq shape 'narrow)))
  (neomoon-layout-split-test--at 580 'split (should (eq shape 'split)))
  (neomoon-layout-split-test--at 540 'split (should (eq shape 'narrow)))
  ;; the menu's override wins at any width
  (let ((neomoon-layout-split-test--mode 'split)) (neomoon-layout-split-test--at 300 nil (should (eq shape 'split))))
  (let ((neomoon-layout-split-test--mode 'single)) (neomoon-layout-split-test--at 2000 nil (should (eq shape 'narrow)))))

(ert-deftest neomoon-layout-split-builds-two-panes ()
  (let ((neomoon-layout-phone t) (neomoon-layout-compose-lines 2) (neomoon-layout-lock nil)
        (config (current-window-configuration)))
    (unwind-protect
        (progn
          (delete-other-windows)
          (let ((windows (neomoon-layout--build-split (frame-root-window))))
            (should (equal '(transcript compose stage) (mapcar #'car windows)))
            (should (< (window-left-column (alist-get 'transcript windows))
                       (window-left-column (alist-get 'stage windows))))
            (should (= (window-left-column (alist-get 'compose windows))
                       (window-left-column (alist-get 'transcript windows))))))
      (set-window-configuration config))))

(ert-deftest neomoon-layout-split-keeps-point-and-start ()
  (let ((buffer (generate-new-buffer " *split-keep*")))
    (unwind-protect
        (with-current-buffer buffer
          (dotimes (i 200) (insert (format "line %d\n" i)))
          (set-window-buffer nil buffer)
          (set-window-point nil 400)
          (set-window-start nil 300 t)
          (let ((views (list (list buffer 400 300))))
            (set-window-buffer nil (get-buffer-create "*scratch*"))
            (set-window-buffer nil buffer)
            (neomoon-layout--restore-views (selected-frame) views)
            (should (= 400 (window-point)))
            (should (= 300 (window-start)))))
      (kill-buffer buffer))))

(ert-deftest neomoon-layout-state-put-over-dedicated-windows ()
  "A saved state puts over windows dedicated to other buffers without an error."
  (require 'neomoon-layout)
  (save-window-excursion
    (delete-other-windows)
    (let* ((a (get-buffer-create " *sp-a*")) (b (get-buffer-create " *sp-b*"))
           (top (selected-window)) (bottom (split-window)))
      (set-window-buffer top a) (set-window-buffer bottom b)
      (let ((state (window-state-get (frame-root-window) t)))
        (set-window-buffer top b) (set-window-buffer bottom a)
        (set-window-dedicated-p top t) (set-window-dedicated-p bottom t)
        (neomoon-layout--state-put state)
        (should (eq a (window-buffer (frame-first-window))))))))

(ert-deftest neomoon-layout-state-put-refused-split ()
  "A split the saved state asks for that `split-window' refuses (the phone's
compose, one line of a face under the frame's line height) still leaves every
buffer in its own window, instead of an error that the window is dedicated."
  (require 'neomoon-layout)
  (save-window-excursion
    (delete-other-windows)
    (let* ((a (get-buffer-create " *sp-a*")) (b (get-buffer-create " *sp-b*"))
           (top (selected-window)) (bottom (split-window)) (refused nil))
      (set-window-buffer top a) (set-window-buffer bottom b)
      (set-window-dedicated-p top t) (set-window-dedicated-p bottom t)
      (let ((state (window-state-get (frame-root-window) t))
            (split (symbol-function 'split-window-no-error)))
        (cl-letf (((symbol-function 'split-window-no-error)
                   (lambda (&rest args)
                     (if refused (apply split args) (setq refused t) nil))))
          (neomoon-layout--state-put state))
        (should refused)
        (should (equal (list a b) (mapcar #'window-buffer (window-list nil 'never (frame-first-window)))))))))

(ert-deftest neomoon-layout-forget-drops-one-shape ()
  "A saved layout that fails is forgotten for its shape only."
  (require 'neomoon-layout)
  (let ((neomoon-layout-saved-file (make-temp-file "saved" nil ".eld")))
    (with-temp-file neomoon-layout-saved-file (prin1 '((split . a) (narrow . b)) (current-buffer)))
    (neomoon-layout--forget 'split)
    (should (equal '((narrow . b)) (neomoon-layout--saved)))
    (delete-file neomoon-layout-saved-file)))

(ert-deftest neomoon-layout-folded-phone-is-narrow ()
  "The folded Pixel Fold (1080 px at 408 dpi, mm-size as Android reports it in
hundredths of a mm) is about 420 dp wide and gets the single pane."
  (require 'neomoon-layout)
  (let ((system-type 'android) (neomoon-layout-density nil)
        (neomoon-layout-phone t) (neomoon-layout-phone-mode 'auto))
    (cl-letf (((symbol-function 'frame-monitor-attributes)
               (lambda (&rest _) '((geometry 0 0 1080 2092) (mm-size 6723 13024))))
              ((symbol-function 'frame-pixel-width) (lambda (&optional _) 1080)))
      (should (< 400 (neomoon-layout-width-dp) 440))
      (should (eq 'narrow (neomoon-layout--pick nil nil)))
      (should (eq 'narrow (neomoon-layout--pick nil 'split))))))
