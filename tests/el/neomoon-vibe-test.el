;;; neomoon-vibe-test.el --- ERT for Vibe -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)
(require 'neomoon-vibe)
(require 'neomoon-wisp)

(defmacro neomoon-vibe-test--with (&rest body)
  `(let ((neomoon-vibe--on nil) (neomoon-vibe--dimmed nil) (neomoon-vibe--gpu nil)
         (neomoon-vibe--now-playing nil)
         (neomoon-vibe--process nil) (plays nil))
     (cl-letf (((symbol-function 'neomoon-wisp-play) (lambda (on) (push on plays)))
               ((symbol-function 'claude-agent-view-leave) #'ignore)
               ((symbol-function 'claude-agent-view-pinned-p) #'ignore)
               ((symbol-function 'claude-transcript-buffer-p) #'ignore)
               ((symbol-function 'neomoon-vibe--poll) #'ignore)
               ((symbol-function 'neomoon-vibe--redraw) #'ignore))
       (unwind-protect (progn ,@body)
         (neomoon-sched-cancel 'vibe-poll)))))

(ert-deftest neomoon-vibe-row-hidden-unless-set ()
  (neomoon-vibe-test--with
   (should-not (let ((neomoon-vibe-show nil)) (neomoon-vibe-board-row)))
   (should (let ((neomoon-vibe-show t)) (neomoon-vibe-board-row)))))

(ert-deftest neomoon-vibe-row-is-an-action-row ()
  (neomoon-vibe-test--with
   (let* ((neomoon-vibe-show t)
          (row (neomoon-vibe-board-row)))
     (should (equal (plist-get row :desc) "Vibe"))
     (should (eq (plist-get row :action) #'neomoon-vibe-on)))
   (setq neomoon-vibe--on t neomoon-vibe--now-playing "A - B")
   (should (equal (plist-get (neomoon-vibe-board-row) :desc) "Vibe  ♪ A - B"))))

(ert-deftest neomoon-vibe-on-and-off-are-reversible ()
  (neomoon-vibe-test--with
   (let ((buf (generate-new-buffer " vibe-panel")))
     (unwind-protect
         (save-window-excursion
           (set-window-buffer (selected-window) buf)
           (neomoon-vibe-on)
           (should neomoon-vibe--on)
           (should (equal plays '(t)))
           (should (neomoon-sched-next-time 'vibe-poll))
           (neomoon-vibe-off)
           (should-not neomoon-vibe--on)
           (should (equal plays '(nil t)))
           (should-not neomoon-vibe--dimmed)
           (should-not (neomoon-sched-next-time 'vibe-poll))
           (with-current-buffer buf (should-not face-remapping-alist)))
       (kill-buffer buf)))))

(ert-deftest neomoon-vibe-dims-on-the-gpu-and-releases ()
  (neomoon-vibe-test--with
   (let ((added nil) (released nil) (buf (generate-new-buffer " vibe-panel")))
     (cl-letf (((symbol-function 'neomoon-region-fx-add)
                (lambda (&rest args) (push args added) (list :slot (length added))))
               ((symbol-function 'neomoon-region-fx-release) (lambda (h) (push h released))))
       (unwind-protect
           (save-window-excursion
             (set-window-buffer (selected-window) buf)
             (neomoon-vibe-on)
             (should (= (length added) 1))
             (should (eq (car (car added)) 'hold))
             (should (= (plist-get (cddr (cdr (car added))) :strength) neomoon-vibe-dim))
             (should-not neomoon-vibe--dimmed)  ; no face remap
             (neomoon-vibe--dim)                ; same rect: no second effect
             (should (= (length added) 1))
             (neomoon-vibe-off)
             (should (= (length released) 1))
             (should-not neomoon-vibe--gpu))
         (kill-buffer buf))))))

(ert-deftest neomoon-vibe-off-when-another-row-takes-the-focus ()
  (neomoon-vibe-test--with
   (neomoon-vibe-on)
   (run-hook-with-args 'claude-agent-view-focus-functions nil)
   (should-not neomoon-vibe--on)))

(ert-deftest neomoon-vibe-on-off-times-out ()
  (neomoon-vibe-test--with
   (let ((neomoon-vibe-timeout 5))
     (neomoon-vibe-on)
     (should neomoon-vibe--on)
     (should (neomoon-sched-next-time 'vibe-timeout))
     (neomoon-vibe-off)
     (should-not neomoon-vibe--on)
     (should-not (neomoon-sched-next-time 'vibe-timeout)))
   (let ((neomoon-vibe-timeout nil))
     (neomoon-vibe-on)
     (should-not (neomoon-sched-next-time 'vibe-timeout))
     (neomoon-vibe-off))))

(ert-deftest neomoon-vibe-never-polls-without-mpc ()
  (let ((neomoon-vibe--on t) (neomoon-vibe-mpc "no-such-mpc-here") (neomoon-vibe--process nil))
    (neomoon-vibe--poll)
    (should-not neomoon-vibe--process)))

(ert-deftest neomoon-wisp-play-flag-and-movement ()
  (let ((neomoon-wisp--play nil) (neomoon-wisp--wisps nil))
    (neomoon-wisp-play nil)             ; off while off does nothing
    (should-not neomoon-wisp--play)
    (should (= 5 neomoon-wisp--play-mv))
    (should (string-search "mv > 4.5" neomoon-wisp--shader))))

(provide 'neomoon-vibe-test)
;;; neomoon-vibe-test.el ends here
