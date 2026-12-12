;;; neomoon-neomacs-fx-test.el --- ERT for the Neomacs effects and the GPU spinner -*- lexical-binding: t; -*-

;; The test Emacs is GNU: every neomacs-* function is a stub.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'claude-transcript-stream)
(require 'neomoon-neomacs-fx)

(defmacro neomoon-neomacs-fx-tests--with-effects (calls &rest body)
  "BODY with `neomacs-effect-set' recording its arguments in CALLS."
  (declare (indent 1))
  `(let ((,calls nil))
     (cl-letf (((symbol-function 'neomacs-effect-set)
                (lambda (&rest args) (push args ,calls))))
       ,@body)))

(ert-deftest neomoon-neomacs-fx-sets-effects-and-keeps-scroll-off ()
  (neomoon-neomacs-fx-tests--with-effects calls
    (let ((neomoon-neomacs-fx t))
      (should (neomoon-neomacs-fx-apply))
      (let ((effects (mapcar #'car calls)))
        (dolist (e '(cursor-motion buffer-transition window-open window-close window-resize))
          (should (memq e effects))))
      (let ((scroll (seq-find (lambda (c) (eq (car c) 'scroll-transition)) calls)))
        (should scroll)
        (should-not (plist-get (cdr scroll) :enabled)))
      (should (eq 'crossfade (plist-get (cdr (assq 'buffer-transition calls)) :effect)))
      (should (= 0.0 (plist-get (cdr (assq 'cursor-motion calls)) :trail-size))))))

(ert-deftest neomoon-neomacs-fx-off-switches-ours-off ()
  (neomoon-neomacs-fx-tests--with-effects calls
    (let ((neomoon-neomacs-fx nil))
      (should-not (neomoon-neomacs-fx-apply))
      (should calls)
      (dolist (c calls) (should-not (plist-get (cdr c) :enabled))))))

(ert-deftest neomoon-neomacs-fx-gnu-is-a-no-op ()
  (should-not (fboundp 'neomacs-effect-set))
  (let ((neomoon-neomacs-fx t))
    (should-not (neomoon-neomacs-fx-apply))))

;;;; The spinner

(defmacro neomoon-neomacs-fx-tests--gpu (gpu &rest body)
  "BODY with surface stubs when GPU, recording creations in `created'."
  (declare (indent 1))
  `(let ((created nil) (claude-transcript-stream--surface nil)
         (neomoon-neomacs-fx t))
     (cl-letf (((symbol-function 'claude-transcript-stream--gpu-p)
                (lambda () (and ,gpu t)))
               ((symbol-function 'neomacs-surface-create)
                (lambda (&rest args) (push args created) (length created)))
               ((symbol-function 'neomacs-surface-destroy) #'ignore)
               ((symbol-function 'frame-char-height) (lambda (&rest _) 16)))
       ,@body)))

(ert-deftest neomoon-neomacs-fx-spinner-is-a-surface-when-available ()
  (neomoon-neomacs-fx-tests--gpu t
    (let ((text (claude-transcript-stream--spin-text (- (float-time) 3))))
      (should (eq 'surface (car (get-text-property 0 'display text))))
      (should (string-match-p " 3s" text))
      (should (plist-get (car created) :animate))
      (should (string-match-p "iTime" (plist-get (car created) :shader)))
      ;; the one surface is reused
      (claude-transcript-stream--spin-text (float-time))
      (should (= 1 (length created))))))

(ert-deftest neomoon-neomacs-fx-spinner-falls-back-to-text ()
  (neomoon-neomacs-fx-tests--gpu nil
    (let ((text (claude-transcript-stream--spin-text (- (float-time) 3))))
      (should-not (get-text-property 0 'display text))
      (should (string-match-p "^[⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏] 3s" text))
      (should-not created))))

(ert-deftest neomoon-neomacs-fx-timer-period ()
  (neomoon-neomacs-fx-tests--gpu t
    (should (= 1.0 (claude-transcript-stream--spin-period))))
  (neomoon-neomacs-fx-tests--gpu nil
    (should (= 0.125 (claude-transcript-stream--spin-period)))))

(defun neomoon-neomacs-fx-tests--updates (gpu)
  "Overlay display updates in one second of ticks at the timer period under GPU."
  (let ((now 1000.0) (updates nil))
    (neomoon-neomacs-fx-tests--gpu gpu
      (cl-letf (((symbol-function 'float-time) (lambda (&rest _) now))
                ((symbol-function 'neomoon-view-region)
                 (lambda (_) (cons (point-min) (point-max)))))
        (with-temp-buffer
          (insert (propertize "row" 'claude-transcript-live-spin 990.0))
          (setq claude-transcript-stream--display-updates 0)
          (let ((period (claude-transcript-stream--spin-period)))
            (while (< now 1001.0)
              (claude-transcript-stream--spin-buffer)
              (cl-incf now period)))
          (setq updates claude-transcript-stream--display-updates)
          (when gpu (should (= 1 (length created)))))))
    updates))

(ert-deftest neomoon-neomacs-fx-redraws-a-second ()
  "Text: one overlay display per tick, 8 a second.  Surface: the seconds only, once."
  (should (= 8 (neomoon-neomacs-fx-tests--updates nil)))
  (should (= 1 (neomoon-neomacs-fx-tests--updates t))))

(ert-deftest neomoon-neomacs-fx-surface-retired-when-the-timer-stops ()
  (neomoon-neomacs-fx-tests--gpu t
    (claude-transcript-stream--spin-text (float-time))
    (should claude-transcript-stream--surface)
    (claude-transcript-stream--spin-stop)
    (should-not claude-transcript-stream--surface)))

(provide 'neomoon-neomacs-fx-test)
;;; neomoon-neomacs-fx-test.el ends here
