;;; neomoon-dock-test.el --- ERT for the stage dock -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -l tests/el/neomoon-dock-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'neomoon-layout)
(require 'neomoon-stage-store)
(require 'neomoon-dock)

(defmacro neomoon-dock-test--with (&rest body)
  "Run BODY in a wide layout with a dock; the stage shows page `a', which a
second page `b' and the tool list (alpha, beta) accompany."
  (declare (indent 0))
  `(let ((neomoon-layout-lock t) (neomoon-layout-narrow-width 1) (neomoon-layout-orientation 'wide)
         (neomoon-layout-compose-lines 4) (neomoon-stage-tools nil)
         (config (current-window-configuration))
         (a (generate-new-buffer "*stage test a*"))
         (b (generate-new-buffer "*stage test b*")))
     (unwind-protect
         (cl-letf (((symbol-function 'neomoon-stage-list) (lambda () nil)))
           (with-current-buffer a (setq neomoon-stage-tab "alpha") (insert "body a"))
           (with-current-buffer b (setq neomoon-stage-tab "beta") (insert "body b"))
           (neomoon-layout--build)
           (neomoon-layout-show a (neomoon-layout-window 'stage))
           (neomoon-dock-refresh)
           ,@body)
       (let ((ignore-window-parameters t) (neomoon-layout-lock nil))
         (neomoon-layout-lock-apply)
         (set-window-configuration config))
       (dolist (buf (list a b "*neomoon: dock*")) (when (get-buffer buf) (kill-buffer buf))))))

(defun neomoon-dock-test--press (label)
  "Press the dock's button LABEL as a mouse click."
  (with-current-buffer neomoon-dock-buffer-name
    (let* ((pos (string-search label (buffer-string)))
           (map (get-text-property (1+ pos) 'keymap)))
      (should map)
      (funcall (lookup-key map [mouse-1])))))

(ert-deftest neomoon-dock-is-the-tab-line-of-a-side-stage ()
  "The wide stage is a side window, which cannot be split: no dock window, the
dock row is its tab line (when the view picker is off)."
  (let ((neomoon-view-picker nil)) (neomoon-dock-test--with
    (let ((stage (neomoon-layout-window 'stage)))
      (should-not (neomoon-layout-window 'dock))
      (should (window-parameter stage 'window-side))
      (should (equal '(:eval (neomoon-dock-line)) (window-parameter stage 'tab-line-format)))
      (should (string-match-p "alpha" (neomoon-dock-line)))))))

(ert-deftest neomoon-dock-window-is-above-the-stage ()
  "The portrait layout has a one-line dock window right above the stage: dedicated,
no mode line, never reached by other-window."
  (neomoon-dock-test--with
    (let ((neomoon-layout--force-shape 'portrait))
      (neomoon-layout--build)
      (neomoon-layout-show a (neomoon-layout-window 'stage))
      (neomoon-dock-refresh))
    (let ((dock (neomoon-layout-window 'dock)) (stage (neomoon-layout-window 'stage)))
      (should (window-live-p dock))
      (should (= 1 (window-total-height dock)))
      (should (= (nth 0 (window-edges dock)) (nth 0 (window-edges stage))))
      (should (= (nth 3 (window-edges dock)) (nth 1 (window-edges stage))))
      (should (eq t (window-dedicated-p dock)))
      (should (eq 'none (window-parameter dock 'mode-line-format)))
      (should (window-parameter dock 'no-other-window))
      (should (equal "*neomoon: dock*" (buffer-name (window-buffer dock))))
      (should-not (window-parameter stage 'tab-line-format))
      (save-selected-window
        (select-window (neomoon-layout-window 'transcript))
        (dotimes (_ 8)
          (other-window 1)
          (should-not (eq dock (selected-window))))))))

(ert-deftest neomoon-dock-lists-the-views-with-the-active-one-highlighted ()
  "The dock names every view; the one the stage shows is the active pill."
  (neomoon-dock-test--with
    (with-current-buffer neomoon-dock-buffer-name
      (let ((text (buffer-string)))
        (should (string-match-p "alpha.*beta" text))
        (should (eq 'tab-active (get-text-property (string-search "alpha" text) 'neomoon-button-role text)))
        (should (eq 'tab (get-text-property (string-search "beta" text) 'neomoon-button-role text)))))))

(ert-deftest neomoon-dock-button-switches-the-stage ()
  "Pressing a pill shows that view in the stage window and moves the highlight."
  (neomoon-dock-test--with
    (neomoon-dock-test--press "beta")
    (should (eq b (window-buffer (neomoon-layout-window 'stage))))
    (with-current-buffer neomoon-dock-buffer-name
      (let ((text (buffer-string)))
        (should (eq 'tab-active (get-text-property (string-search "beta" text) 'neomoon-button-role text)))))))

(ert-deftest neomoon-dock-file-opens-a-pill-and-close-removes-it ()
  "A file opened in the stage window gets a pill with a close x; closing kills it."
  (neomoon-dock-test--with
    (let* ((file (make-temp-file "dock-file" nil ".txt"))
           (name (file-name-nondirectory file))
           (buffer (find-file-noselect file)))
      (unwind-protect
          (progn
            (neomoon-layout-show buffer (neomoon-layout-window 'stage))
            (neomoon-dock-refresh)
            (with-current-buffer neomoon-dock-buffer-name
              (should (string-search name (buffer-string)))
              (let ((pos (string-search "×" (buffer-string) (string-search name (buffer-string)))))
                (funcall (lookup-key (get-text-property (1+ pos) 'keymap) [mouse-1]))))
            (should-not (buffer-live-p buffer))
            (with-current-buffer neomoon-dock-buffer-name
              (should-not (string-search name (buffer-string)))))
        (when (buffer-live-p buffer) (kill-buffer buffer))
        (delete-file file)))))

(ert-deftest neomoon-dock-next-and-previous-follow-the-dock ()
  "gt and gT walk the dock's views and the dock shows the new one active."
  (neomoon-dock-test--with
    (neomoon-stage-tab-next)
    (should (eq b (window-buffer (neomoon-layout-window 'stage))))
    (neomoon-stage-tab-prev)
    (should (eq a (window-buffer (neomoon-layout-window 'stage))))
    (with-current-buffer neomoon-dock-buffer-name
      (should (eq 'tab-active (get-text-property (string-search "alpha" (buffer-string)) 'neomoon-button-role
                                                 (buffer-string)))))))

(ert-deftest neomoon-dock-overflow-pill-at-narrow-width ()
  "What does not fit goes behind one \"+N\" pill; the active view always shows."
  (neomoon-dock-test--with
    (let ((text (substring-no-properties (neomoon-dock--row (neomoon-dock--entries a) 14))))
      (should (string-match-p "alpha" text))
      (should (string-match-p "\\+1 ▾" text))
      (should-not (string-search "\n" text)))))

(ert-deftest neomoon-dock-narrow-layout-has-none ()
  "A shape without room (the narrow marquee) has no dock window, and the stage's
mode line names the view."
  (let ((neomoon-layout-narrow-width 600) (neomoon-layout-short-height 0)
        (neomoon-layout-orientation 'auto) (config (current-window-configuration)))
    (unwind-protect
        (cl-letf (((symbol-function 'frame-width) (lambda (&optional _) 40))
                  ((symbol-function 'frame-pixel-width) (lambda (&optional _) 400))
                  ((symbol-function 'frame-pixel-height) (lambda (&optional _) 900)))
          (neomoon-layout--build)
          (should (eq 'narrow (neomoon-layout--shape)))
          (should-not (neomoon-layout-window 'dock)))
      (let ((ignore-window-parameters t) (neomoon-layout-lock nil))
        (neomoon-layout-lock-apply)
        (set-window-configuration config)))))

(provide 'neomoon-dock-test)
;;; neomoon-dock-test.el ends here
