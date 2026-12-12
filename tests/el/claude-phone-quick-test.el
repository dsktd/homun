;;; claude-phone-quick-test.el --- quick replies of the phone's Talk tab -*- lexical-binding: t -*-
(require 'ert)
(require 'cl-lib)
(require 'claude-remote-home)
(require 'claude-remote-swipe)

(defmacro claude-phone-quick-test--with (last text &rest body)
  "Run BODY with a transcript buffer whose newest turn is LAST and a compose
buffer holding TEXT; `tr' and `co' are the buffers."
  (declare (indent 2))
  `(let ((tr (generate-new-buffer " tr")) (co (generate-new-buffer " co"))
         (claude-phone-quick--held nil))
     (unwind-protect
         (progn
           (with-current-buffer tr
             (setq-local claude-transcript-view--model
                         (claude-transcript-model-create))
             (setf (claude-transcript-model-last claude-transcript-view--model) ,last))
           (with-current-buffer co (insert ,text))
           ,@body)
       (kill-buffer tr) (kill-buffer co))))

(ert-deftest claude-phone-quick-shows-after-manager-reply ()
  (claude-phone-quick-test--with 'claude ""
    (should (claude-phone-quick-visible-p tr co))))

(ert-deftest claude-phone-quick-hidden-after-own-message ()
  (claude-phone-quick-test--with 'you ""
    (should-not (claude-phone-quick-visible-p tr co))))

(ert-deftest claude-phone-quick-hidden-while-composing ()
  (claude-phone-quick-test--with 'claude "ye"
    (should-not (claude-phone-quick-visible-p tr co))))

(ert-deftest claude-phone-quick-hidden-after-tap-until-arrival ()
  (claude-phone-quick-test--with 'claude ""
    (let ((claude-phone-quick-send-function #'ignore))
      (claude-phone-quick-send "yes")
      (should-not (claude-phone-quick-visible-p tr co))
      (claude-phone-quick-arrived)
      (should (claude-phone-quick-visible-p tr co)))))

(ert-deftest claude-phone-quick-line-has-a-chip-per-reply ()
  (let ((line (claude-phone-quick-line)))
    (dolist (text claude-phone-quick-replies)
      (should (string-match-p (regexp-quote text) line)))))

(ert-deftest claude-phone-quick-tap-uses-the-compose-path ()
  "A chip's text goes through the bus write the compose box's Send uses."
  (let (sent)
    (cl-letf (((symbol-function 'claude-bus-user-write)
               (lambda (role text) (push (cons role text) sent)))
              ((symbol-function 'claude-remote-home--compose-draw) #'ignore)
              ((symbol-function 'frame-toggle-on-screen-keyboard) #'ignore)
              ((symbol-function 'claude-remote-home-transcript) #'ignore))
      (let ((claude-remote-home-role "manager")
            (claude-remote-home-compose-buffer " co-test"))
        (claude-phone-quick-send "go")
        (with-current-buffer (get-buffer-create claude-remote-home-compose-buffer)
          (erase-buffer) (insert "go")
          (claude-remote-home-send))
        (kill-buffer claude-remote-home-compose-buffer)))
    (should (equal sent '(("manager" . "go") ("manager" . "go"))))))

(ert-deftest claude-phone-quick-idle-compose-is-a-big-target ()
  "The idle compose body is two lines or more and reaches the minimum."
  (should (= 2 (claude-remote-home--idle-lines 200)))
  (should (>= (* 50 (claude-remote-home--idle-lines 50))
              claude-remote-home-idle-min-pixels)))

(ert-deftest claude-phone-quick-shown-while-reading-back ()
  "The row applies in Talk whatever the transcript's scroll position."
  (let ((claude-phone-view 'talk))
    (cl-letf (((symbol-function 'neomoon-layout-window) (lambda (&rest _) 'w))
              ((symbol-function 'window-buffer) (lambda (&rest _) (current-buffer)))
              ((symbol-function 'claude-phone-quick-visible-p) (lambda (&rest _) t))
              ((symbol-function 'claude-transcript-following-p) (lambda (_) nil)))
      (should (claude-remote-home--quick-p))
      (let ((claude-phone-view 'work))
        (should-not (claude-remote-home--quick-p))))))

(ert-deftest claude-phone-quick-row-only-in-open-compose ()
  "Idle, the empty box is only the Write bar; open, it is one cut row of chips."
  (let ((claude-remote-home-compose-buffer " co-row"))
    (unwind-protect
        (save-window-excursion
          (let ((buf (claude-remote-home--compose-buffer)))
            (switch-to-buffer buf)
            (with-current-buffer buf
              (cl-letf (((symbol-function 'claude-remote-home--quick-p) (lambda () t)))
                (claude-remote-home--quick-refresh nil)
                (let ((s (overlay-get claude-remote-home--placeholder 'before-string)))
                  (should (string-match-p "Write" s))
                  (should-not (string-match-p "yes" s)))
                (should-not claude-remote-home--quick-shown)
                (claude-remote-home--quick-refresh t)
                (let ((s (overlay-get claude-remote-home--placeholder 'before-string)))
                  (should (string-match-p "yes" s))
                  (should-not (string-match-p "Write" s)))
                (should truncate-lines)
                (should-not visual-line-mode)
                (insert "x")
                (claude-remote-home--quick-refresh t)
                (should-not (overlay-get claude-remote-home--placeholder 'before-string))))))
      (when-let* ((b (get-buffer claude-remote-home-compose-buffer))) (kill-buffer b)))))

(ert-deftest claude-phone-quick-write-bar-opens-only-on-a-tap ()
  "A selection that is the start of a scroll gives the window back."
  (let ((claude-remote-home-compose-buffer " co-bar") (reselected nil))
    (unwind-protect
        (save-window-excursion
          (switch-to-buffer (claude-remote-home--compose-buffer))
          (cl-letf (((symbol-function 'neomoon-layout-window)
                     (lambda (&rest _) (selected-window)))
                    ((symbol-function 'select-window) (lambda (w &rest _) (setq reselected w)))
                    ((symbol-function 'claude-remote-home--compose-draw) #'ignore))
            (let ((claude-remote-tap--last (list (float-time) 10 10 t)))
              (claude-remote-home--selected)
              (should reselected))
            (setq reselected nil)
            (let ((claude-remote-tap--last (list (float-time) 10 10 nil)))
              (claude-remote-home--selected)
              (should-not reselected))))
      (when-let* ((b (get-buffer claude-remote-home-compose-buffer))) (kill-buffer b)))))

(ert-deftest claude-phone-quick-chips-are-wide ()
  (let ((line (substring-no-properties (claude-phone-quick-line 60))))
    (should (>= (string-width line) 50))))

(ert-deftest claude-phone-quick-drag-does-not-send ()
  "A touch that moved, or lasted, sends nothing; a tap sends."
  (let* ((sent nil)
         (claude-phone-quick-send-function (lambda (text) (push text sent)))
         (claude-phone-quick--held nil))
    (let ((chip (get-text-property 1 'keymap (claude-phone-quick-line 60))))
      (should chip)
      (let ((act (lookup-key chip [mouse-1])))
        (setq claude-remote-tap--last (list (float-time) 10 10 nil))
        (funcall act)
        (should (equal sent '("yes")))
        (setq claude-phone-quick--held nil sent nil)
        (setq claude-remote-tap--last (list (float-time) 10 10 t))
        (funcall act)
        (setq claude-remote-tap--last (list (- (float-time) 5) 10 10 nil))
        (funcall act)
        (should-not sent)
        (setq claude-remote-tap--last nil)))))

(ert-deftest claude-phone-quick-touch-events-mark-a-drag ()
  (let ((claude-remote-tap--last nil) (claude-remote-tap-distance 10))
    (cl-letf (((symbol-function 'claude-remote-swipe--xy) (lambda (p) p)))
      (claude-remote-tap--note '(touchscreen-begin (1 . (5 . 5))))
      (should (claude-remote-tap-p))
      (claude-remote-tap--note '(touchscreen-update ((1 . (5 . 40)))))
      (should-not (claude-remote-tap-p)))))

(ert-deftest claude-phone-quick-header-pieces-spaced ()
  "Dictate, Attach and Send are present and apart by three columns."
  (let ((claude-remote-connected t)
        (h (claude-remote-home--compose-header 100000)))
    (should (string-match-p "Attach.*Dictate" h))
    (should (string-match-p "   Dictate" (substring-no-properties h)))
    (should (string-match-p "Send\\|Queue" h))))

(ert-deftest claude-phone-quick-tap-in-body-opens-compose ()
  "Selecting the idle compose window (a tap) draws the action header."
  (let ((claude-remote-home-compose-buffer " co-tap"))
    (unwind-protect
        (save-window-excursion
          (let ((buf (claude-remote-home--compose-buffer)))
            (switch-to-buffer buf)
            (claude-remote-home--compose-draw)
            (should (equal (buffer-local-value 'header-line-format buf)
                           '(:eval (claude-remote-home--compose-header))))
            (with-current-buffer buf
              (claude-remote-home--placeholder-draw nil)
              (should (string-match-p
                       "\\`Write.*…\n\\'"
                       (overlay-get claude-remote-home--placeholder 'before-string))))))
      (when-let* ((b (get-buffer claude-remote-home-compose-buffer)))
        (kill-buffer b)))))
