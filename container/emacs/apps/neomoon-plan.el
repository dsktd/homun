;;; neomoon-plan.el --- Plan view: the plan document beside the transcript -*- lexical-binding: t -*-

;; `neomoon-plan-mode' puts the plan document (a `#+PLAN:' buffer, else the most recent
;; `neomoon-doc-mode' buffer) in the transcript slot and the
;; transcript on the stage, so you can chat beside the plan.  Turning it off swaps them back.  It is
;; a temporary view: the frame parameter `neomoon-layout-plan' keeps the buffers meanwhile, and the
;; layout does not save it (`neomoon-layout--temporary-p').  Compose stays under the transcript's
;; column, where it was.

;;; Code:

(require 'seq)
(require 'neomoon-layout)

(require 'neomoon-doc)
(require 'neomoon-sched)

(defun neomoon-plan--doc-p (buffer)
  "Non-nil when BUFFER is in `neomoon-doc-mode'."
  (and (buffer-local-boundp 'neomoon-doc-mode buffer)
       (buffer-local-value 'neomoon-doc-mode buffer)))

(defun neomoon-plan--doc (&optional frame)
  "The plan document to show, or nil.
A buffer with a `#+PLAN:' keyword wins (one shown in FRAME first); else
the most recently used buffer in `neomoon-doc-mode'."
  (let ((docs (seq-filter #'neomoon-plan--doc-p (buffer-list))))
    (or (seq-find (lambda (b) (and (neomoon-doc-plan-p b)
                                   (get-buffer-window b frame)))
                  docs)
        (seq-find #'neomoon-doc-plan-p docs)
        (car docs))))

(defun neomoon-plan--frame ()
  "The Emacs frame to act on: the selected one if it has a transcript window.
Otherwise the first live frame that has one, else the selected frame."
  (or (seq-find (lambda (f) (and (frame-live-p f)
                                 (neomoon-layout-window 'transcript f)))
                (cons (selected-frame) (frame-list)))
      (selected-frame)))

(defun neomoon-plan--enter (frame &optional quiet)
  "Swap the transcript and stage buffers of FRAME for the plan view.
Unless QUIET, select the plan window."
  (let* ((main (neomoon-layout-window 'transcript frame))
         (stage (neomoon-layout-window 'stage frame))
         (doc (neomoon-plan--doc frame)))
    (unless (and main stage) (user-error "Plan mode needs the transcript and stage windows"))
    (unless doc (user-error "No plan document is open (a buffer in neomoon-doc-mode)"))
    (set-frame-parameter frame 'neomoon-layout-plan
                         (cons (window-buffer main) (window-buffer stage)))
    (let ((neomoon-layout--busy t))
      (neomoon-layout-show (window-buffer main) stage)
      (neomoon-layout-show doc main))
    (unless quiet (select-window main))))

(defun neomoon-plan--leave (frame saved)
  "Put the SAVED (transcript . stage) buffers back in FRAME.
The plan document then shown is remembered, so it is not put back at once."
  (set-frame-parameter frame 'neomoon-plan-declined
                       (when-let* ((main (neomoon-layout-window 'transcript frame))
                                   ((neomoon-plan--doc-p (window-buffer main))))
                         (window-buffer main)))
  (set-frame-parameter frame 'neomoon-layout-plan nil)
  (let ((neomoon-layout--busy t))
    (pcase-dolist (`(,region . ,buffer) `((transcript . ,(car saved)) (stage . ,(cdr saved))))
      (when-let* ((window (neomoon-layout-window region frame))
                  ((buffer-live-p buffer)))
        (neomoon-layout-show buffer window)))))

;;;###autoload
(define-minor-mode neomoon-plan-mode
  "Plan view of the transcript's frame.
The plan document takes the transcript's place and the transcript the
stage's, so you can chat beside the plan.  Turning it off swaps them back.
It is a temporary view: the layout is not saved meanwhile."
  :global t :lighter nil :group 'claude
  (let* ((frame (neomoon-plan--frame))
         (saved (frame-parameter frame 'neomoon-layout-plan)))
    (cond
     ((and neomoon-plan-mode (not saved))
      (condition-case err (neomoon-plan--enter frame)
        (user-error (setq neomoon-plan-mode nil) (signal (car err) (cdr err)))))
     ((and (not neomoon-plan-mode) saved) (neomoon-plan--leave frame saved))
     (t (setq neomoon-plan-mode (and saved t))))))

(defun neomoon-plan--shown-plan (frame)
  "A `#+PLAN:' document shown in a window of FRAME, or nil."
  (seq-some (lambda (w) (let ((b (window-buffer w)))
                          (and (neomoon-plan--doc-p b) (neomoon-doc-plan-p b) b)))
            (window-list frame 'no-minibuf)))

(defun neomoon-plan--sync-frame (frame)
  "Turn the plan view on or off in FRAME by what it shows.
On when a `#+PLAN:' document is shown; off when the transcript slot no
longer holds a document."
  (when-let* ((main (neomoon-layout-window 'transcript frame)))
    (let ((saved (frame-parameter frame 'neomoon-layout-plan))
          (shown (neomoon-plan--shown-plan frame)))
      (cond
       ((and saved (not (neomoon-plan--doc-p (window-buffer main))))
        (neomoon-plan--leave frame saved))
       ((and (not saved) shown (not (eq shown (frame-parameter
                                               frame 'neomoon-plan-declined))))
        (condition-case nil (neomoon-plan--enter frame t) (user-error nil)))
       ((not shown) (set-frame-parameter frame 'neomoon-plan-declined nil))))))

(defun neomoon-plan--sync (&rest _)
  "Sync the plan view of every frame and the global mode variable."
  (dolist (frame (frame-list))
    (when (frame-live-p frame) (neomoon-plan--sync-frame frame)))
  (setq neomoon-plan-mode
        (and (seq-some (lambda (f) (frame-parameter f 'neomoon-layout-plan))
                       (frame-list))
             t)))

(defun neomoon-plan--on-change (&rest _)
  "Queue a `neomoon-plan--sync' once windows show other buffers."
  (unless neomoon-layout--busy
    (neomoon-sched-defer #'neomoon-plan--sync :name 'neomoon-plan-sync)))

(add-hook 'window-buffer-change-functions #'neomoon-plan--on-change)

;;;###autoload
(defun neomoon-plan-toggle ()
  "Toggle `neomoon-plan-mode' in the transcript's frame."
  (interactive)
  (neomoon-plan-mode (if (frame-parameter (neomoon-plan--frame) 'neomoon-layout-plan) -1 1)))

(provide 'neomoon-plan)
;;; neomoon-plan.el ends here
