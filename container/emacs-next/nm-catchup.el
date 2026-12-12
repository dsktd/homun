;;; nm-catchup.el --- The unread replies of a session, one a screen -*- lexical-binding: t -*-

;; An app that every client can load (name it in `nm-apps'; a remote client
;; does), kept beside core because a device is served this directory only.
;; The read marker is state (P1): the document ui/read maps a role to the id
;; of the newest reply read, kept in a file across a restart.  A reply is a
;; text block of the session itself (not of a subagent).  With no marker yet
;; the newest reply becomes it, so nothing old is unread; a marker older than
;; the blocks held makes all of them unread.  While replies are unread the
;; strip has an "N new" pill; it pins the view `catchup' to the main region,
;; which draws the reply the document ui/catchup points at, as the transcript
;; draws it, between Prev, Next and Done; Done moves the marker to the newest
;; reply, drops ui/catchup and the pin, and the transcript is back.  On a
;; touch screen a swipe left is Next (Done past the last), right is Prev
;; (`nm-catchup-swipe', which nm-phone-touch calls).

;;; Code:

(require 'cl-lib)
(require 'nm-paths)
(require 'nm-state)
(require 'nm-view)
(require 'nm-region)
(require 'nm-theme)
(require 'nm-widget)
(require 'nm-transcript)
(require 'nm-board)
(require 'nm-apps)

(defun nm-catchup--replies (role)
  "The reply blocks of ROLE's session, oldest first."
  (seq-filter (lambda (b) (and (equal (alist-get 'type b) "text") (not (alist-get 'agent b))))
              (nm-get (concat "session/" role) 'blocks)))

(defun nm-catchup--marker (role)
  "The id of the newest reply of ROLE that was read, or nil."
  (alist-get role (nm-get "ui/read") nil nil #'equal))

(defun nm-catchup--mark (role)
  "Make the newest reply of ROLE the read marker."
  (let ((last (car (last (nm-catchup--replies role)))))
    (when last
      (nm-ui-set "read" (cons (cons role (alist-get 'id last))
                              (assoc-delete-all role (copy-alist (nm-get "ui/read"))))))))

(defun nm-catchup-unread (role)
  "The unread replies of ROLE, oldest first; none while there is no marker."
  (let ((marker (nm-catchup--marker role)) (all (nm-catchup--replies role)))
    (when marker
      (let ((tail (seq-drop-while (lambda (b) (not (equal (alist-get 'id b) marker))) all)))
        (if tail (cdr tail) all)))))

(defun nm-catchup-count (role)
  "How many replies of ROLE are unread."
  (length (nm-catchup-unread role)))

(defun nm-catchup-open (role)
  "Start reading the unread replies of ROLE from the first, in the main region."
  (nm-ui-set "catchup" `((role . ,role) (index . 0)
                         (ids . ,(mapcar (lambda (b) (alist-get 'id b)) (nm-catchup-unread role)))))
  (nm-region-pin 'main 'catchup role)
  (nm-region-show 'main))

(defun nm-catchup-step (delta)
  "Show the reply DELTA places on; say so at either end."
  (let* ((doc (nm-get "ui/catchup")) (j (+ (alist-get 'index doc) delta)))
    (cond ((< j 0) (message "This is the first one"))
          ((>= j (length (alist-get 'ids doc))) (message "That is the last one"))
          (t (nm-ui-set "catchup" (cons (cons 'index j) (assq-delete-all 'index (copy-alist doc))))))))

(defun nm-catchup-done ()
  "Mark everything read up to the newest reply and give the main region back."
  (let ((role (nm-get "ui/catchup" 'role)))
    (when role (nm-catchup--mark role))
    (nm-ui-set "catchup" nil)
    (nm-region-pin 'main nil)))

(defun nm-catchup-swipe (direction)
  "Step for a swipe DIRECTION, `left' or `right'.
Left past the last reply is Done."
  (let ((doc (nm-get "ui/catchup")))
    (cond ((null doc))
          ((eq direction 'right) (nm-catchup-step -1))
          ((>= (1+ (alist-get 'index doc)) (length (alist-get 'ids doc)))
           (nm-catchup-done))
          (t (nm-catchup-step 1)))))

(defun nm-catchup--nodes (role)
  "The controls, the reply being read, the controls again."
  (let* ((doc (nm-get "ui/catchup")) (ids (alist-get 'ids doc)) (i (or (alist-get 'index doc) 0))
         (block (seq-find (lambda (b) (equal (alist-get 'id b) (nth i ids)))
                          (nm-get (concat "session/" role) 'blocks))))
    (if (null ids) (list (cons "none" '(none)))
      (list (cons "top" (list 'bar i (length ids)))
            (cons "reply" (list 'reply block))
            (cons "bottom" (list 'bar i (length ids)))))))

(defun nm-catchup--draw (data role)
  "The text of the node DATA of ROLE's catch-up."
  (pcase data
    ('(none) (concat (propertize "Nothing new to catch up on.\n\n" 'face 'nm-time)
                     (nm-widget-button "Back" 'primary #'nm-catchup-done) "\n"))
    (`(bar ,i ,n)
     (let ((more (< (1+ i) n)))
       (concat (nm-widget-button "Prev" 'secondary (lambda () (nm-catchup-step -1)))
               (propertize (format "  %d of %d  " (1+ i) n) 'face 'nm-title)
               (nm-widget-button "Next" (if more 'primary 'secondary) (lambda () (nm-catchup-step 1)))
               "  " (nm-widget-button "Done" (if more 'secondary 'primary) #'nm-catchup-done) "\n\n")))
    (`(reply ,block)
     (if block (nm-transcript--draw (list 'text block nil nil nil) role)
       (propertize "This reply is no longer held.\n\n" 'face 'nm-time)))))

(nm-defview catchup
  :reads (lambda (role) (list (list "ui/catchup") (list (concat "session/" role))))
  :nodes #'nm-catchup--nodes
  :draw #'nm-catchup--draw)

(defun nm-catchup-pill ()
  "\"N new\" for the first role with unread replies, unless they are being read."
  (let ((role (seq-find (lambda (r) (> (nm-catchup-count r) 0)) nm-board-roles)))
    (and role (not (nm-get "ui/catchup"))
         (nm-region-tap (format " %d new " (nm-catchup-count role))
                        (lambda () (nm-catchup-open role)) 'nm-button-on))))

(defun nm-catchup-start ()
  "Keep the read marker of every role of the board, and the pill on the strip.
The marker is loaded from its file; the first reply that comes sets one."
  (nm-state-persist "ui/read" (nm-ui-file "read"))
  (dolist (role nm-board-roles)
    (nm-subscribe (list (concat "session/" role))
                  (lambda (_) (unless (nm-catchup--marker role) (nm-catchup--mark role)))))
  (nm-region-strip-add #'nm-catchup-pill))

(nm-app catchup :points ((nm-start-hook . nm-catchup-start)))

(provide 'nm-catchup)
;;; nm-catchup.el ends here
