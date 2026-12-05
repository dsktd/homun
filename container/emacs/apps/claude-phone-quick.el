;;; claude-phone-quick.el --- One-tap quick replies for the phone's Talk tab -*- lexical-binding: t; -*-

;; This is free and unencumbered software released into the public domain.

;;; Commentary:

;; A row of chips ("yes", "go", ...) in the open, full-screen compose box,
;; shown while it is empty and the manager spoke last.  A real tap sends the
;; chip's text as the user's message through `claude-phone-quick-send-function',
;; which the phone sets to the function its compose box sends with, so the
;; outbox, the receipt and the retry are the same.  The row is one line that
;; the compose window cuts at its edge, never wraps.

;;; Code:

(require 'subr-x)
(require 'neomoon-button)

(defvar claude-transcript-view--model)
(declare-function claude-remote-tap-p "claude-remote-swipe")
(declare-function claude-transcript-model-last"claude-transcript-model")

(defcustom claude-phone-quick-replies '("yes" "go" "later" "show me" "status?")
  "The texts of the quick reply chips, in order; nil shows no row."
  :type '(repeat string) :group 'claude)

(defvar claude-phone-quick-send-function #'ignore
  "Called with a chip's text to send it as the user's message.")

(defvar claude-phone-quick--held nil
  "Non-nil after a tap until the transcript shows something new.")

(defun claude-phone-quick-manager-last-p (buffer)
  "Non-nil when the newest turn drawn in BUFFER is the manager's reply."
  (and (buffer-live-p buffer)
       (with-current-buffer buffer
         (and (bound-and-true-p claude-transcript-view--model)
              (eq (claude-transcript-model-last claude-transcript-view--model)
                  'claude)))))

(defun claude-phone-quick-visible-p (transcript compose)
  "Non-nil when the row shows.
TRANSCRIPT ends on a manager reply, COMPOSE is empty and no tap is
waiting for its message to arrive."
  (and claude-phone-quick-replies
       (not claude-phone-quick--held)
       (buffer-live-p compose)
       (zerop (buffer-size compose))
       (claude-phone-quick-manager-last-p transcript)))

(defun claude-phone-quick-send (text)
  "Send TEXT through `claude-phone-quick-send-function' and hide the row."
  (setq claude-phone-quick--held t)
  (funcall claude-phone-quick-send-function text))

(defun claude-phone-quick-tap-p ()
  "Non-nil unless the touch that reached a chip moved or lasted too long.
The widgetry buttons' tap guard does not cover these plain-text chips (it
advises `widgetry-button' only), so they ask `claude-remote-tap-p' themselves."
  (or (not (fboundp 'claude-remote-tap-p)) (claude-remote-tap-p)))

(defun claude-phone-quick-line(&optional width)
  "The row of chips as one line of text, wide targets filling WIDTH columns.
A chip is pressed by mouse-1 only, which a touch that scrolls never
produces, not by the touch's start as in a header line, so a drag over
the row scrolls instead of sending."
  (let* ((n (length claude-phone-quick-replies))
         (each (if (and width (> n 0)) (max 1 (/ (- width n -1) n)) 0)))
    (mapconcat (lambda (text)
                 (let* ((room (max 0 (- each 2 (string-width text))))
                        (left (/ room 2)))
                   (neomoon-button (concat (make-string left ?\s) text
                                           (make-string (- room left) ?\s))
                                   'chip
                                   (lambda ()
                                     (if (claude-phone-quick-tap-p)
                                         (claude-phone-quick-send text)
                                       (message "Not a tap")))
                                   t)))
               claude-phone-quick-replies " ")))

(defun claude-phone-quick-arrived (&rest _)
  "Something new reached the transcript: the row may return."
  (setq claude-phone-quick--held nil))

(provide 'claude-phone-quick)
;;; claude-phone-quick.el ends here
