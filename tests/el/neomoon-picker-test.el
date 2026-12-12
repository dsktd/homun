;;; neomoon-picker-test.el --- ERT for the per-window view picker -*- lexical-binding: t -*-

(require 'ert)
(require 'neomoon-picker)

(defmacro neomoon-picker-test--with (&rest body)
  "BODY in the wide layout with the picker on and two scene-like stage pages."
  `(let ((neomoon-view-picker t) (neomoon-layout-phone nil)
         (neomoon-layout-narrow-width 1) (neomoon-layout-orientation 'wide)
         (neomoon-layout-compose-lines 4)
         (neomoon-layout--state nil)
         (a (with-current-buffer (get-buffer-create "*picker a*") (setq-local neomoon-stage-tab "alpha") (current-buffer)))
         (b (with-current-buffer (get-buffer-create "*picker b*") (setq-local neomoon-stage-tab "beta") (current-buffer)))
         (config (current-window-configuration)))
     (unwind-protect
         (progn (neomoon-layout--build) ,@body)
       (let ((ignore-window-parameters t) (neomoon-layout-lock nil))
         (neomoon-layout-lock-apply)
         (set-window-configuration config))
       (kill-buffer a) (kill-buffer b))))

(defun neomoon-picker-test--icon-event (window)
  "A mouse-1 on the icon of WINDOW's header line, and its binding."
  (let* ((line (with-selected-window window (neomoon-picker-header)))
         (at (text-property-any 0 (length line) 'neomoon-picker t line))
         (event `(mouse-1 (,window header-line (0 . 0) 0 (,line . ,at) nil nil nil nil nil))))
    (cons event (lookup-key (get-text-property at 'keymap line) [header-line mouse-1]))))

(ert-deftest neomoon-picker-region-has-the-icon-and-no-tab-line ()
  (neomoon-picker-test--with
    (dolist (region '(transcript stage board))
      (let ((w (neomoon-layout-window region)))
        (should (equal '(:eval (neomoon-picker-header)) (window-parameter w 'header-line-format)))
        (should-not (window-parameter w 'tab-line-format))))
    (should-not (window-parameter (neomoon-layout-window 'compose) 'header-line-format))
    ;; The press on the icon is the picker's, never the global header drag
    (let* ((line (with-selected-window (neomoon-layout-window 'stage) (neomoon-picker-header)))
           (map (get-text-property 1 'keymap line)))
      (should (eq #'ignore (lookup-key map [header-line down-mouse-1]))))))

(ert-deftest neomoon-picker-click-opens-the-menu-and-pick-switches ()
  (neomoon-picker-test--with
    (let* ((stage (neomoon-layout-window 'stage)) offered
           (neomoon-picker-popup-function (lambda (w entries) (setq offered (cons w entries))))
           (click (neomoon-picker-test--icon-event stage)))
      (select-window (neomoon-layout-window 'transcript))
      (funcall (cdr click) (car click))
      (should (eq stage (car offered)))
      (should (assoc "Talk" (cdr offered)))
      (should (assoc "work" (cdr offered)))
      (should (assoc "beta" (cdr offered)))
      (neomoon-picker-choose stage (assoc "beta" (cdr offered)))
      (should (eq b (window-buffer stage)))
      (should (equal "beta" (window-parameter stage 'neomoon-view))))))

(ert-deftest neomoon-picker-view-round-trips-through-the-layout ()
  (neomoon-picker-test--with
    (let ((stage (neomoon-layout-window 'stage)))
      (neomoon-picker-choose stage (assoc "alpha" (neomoon-picker--entries)))
      (let ((state (window-state-get (frame-root-window) t)))
        (neomoon-layout-show b stage)
        (set-window-parameter stage 'neomoon-view nil)
        (let ((neomoon-layout--state state))
          (neomoon-layout-restore))
        (let ((stage (neomoon-layout-window 'stage)))
          (should (equal "alpha" (window-parameter stage 'neomoon-view)))
          (should (eq a (window-buffer stage)))
          ;; A window whose buffer did not come back shows its view again
          (neomoon-layout-show b stage)
          (neomoon-picker-restore)
          (should (eq a (window-buffer stage))))))))

(ert-deftest neomoon-picker-restore-maps-old-view-names ()
  "A layout saved before a rename names the view by its old name."
  (neomoon-picker-test--with
    (let ((stage (neomoon-layout-window 'stage)) chosen)
      (cl-letf (((symbol-function 'neomoon-picker--entries)
                 (lambda () (list (list "Next" "N" #'ignore #'ignore "Views")
                                  (list "Yours" "Y" #'ignore #'ignore "Views"))))
                ((symbol-function 'neomoon-picker-choose)
                 (lambda (_window entry) (push (car entry) chosen))))
        (dolist (old '("Backlog" "Queues"))
          (set-window-parameter stage 'neomoon-view old)
          (neomoon-picker-restore))
        (should (equal '("Yours" "Next") chosen))))))

(ert-deftest neomoon-picker-popup-reads-and-picks ()
  "The popup is a completing-read of icon and name; the pick is shown, no split."
  (neomoon-picker-test--with
    (let* ((stage (neomoon-layout-window 'stage))
           (windows (length (window-list)))
           (asked nil))
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (&rest args) (setq asked args) "🎬 alpha")))
        (neomoon-picker--popup stage (neomoon-picker--entries)))
      (should asked)
      (should (equal "alpha" (window-parameter stage 'neomoon-view)))
      (should (= windows (length (window-list)))))))
