;;; claude-phone-catchup.el --- The phone's catch-up reader: unread replies, one a screen -*- lexical-binding: t; -*-

;; This is free and unencumbered software released into the public domain.

;;; Commentary:

;; The assistant's replies the user has not read yet, one per screen, drawn like the Talk
;; transcript.  The read marker is the uuid of the newest reply read, kept per device in one file
;; (`claude-phone-catchup-file'); the first time there is none, it starts at the newest reply, so
;; nothing old is unread.  Next and Previous (or a swipe) step through the replies, Done moves the
;; marker to the newest reply and leaves.  The pill "N new" of the strip opens it.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'neomoon-data)
(require 'neomoon-paths)
(require 'neomoon-button)

(defvar claude-phone-catchup-file nil "Where the read marker is kept, or nil for memory only.")
(defvar claude-phone-catchup-file-function (lambda () nil)
  "Returns the transcript file the replies are read from, or nil.")
(defvar claude-phone-catchup-leave-function #'ignore "Called to leave the reader.")
(defvar claude-phone-catchup-redraw-function #'ignore "Called to draw the reader again.")
(defconst claude-phone-catchup-turns 40 "How many turns back the unread replies are looked for.")

(defvar claude-phone-catchup--marker nil "Uuid of the newest reply read, or nil.")
(defvar claude-phone-catchup--loaded nil "Non-nil once the marker was read from the file.")
(defvar claude-phone-catchup--cache nil "((FILE SIZE MTIME) . NODES): the replies of the last read.")
(defvar claude-phone-catchup--list nil "The unread reply nodes being read, oldest first.")
(defvar claude-phone-catchup--index 0 "The reply shown, from 0.")

(declare-function claude-transcript--tail-read "claude-transcript-read")
(declare-function claude-transcript-model-create "claude-transcript-model")
(declare-function claude-transcript-model-ingest "claude-transcript-model")
(declare-function claude-transcript-model-node-list "claude-transcript-model")
(declare-function claude-transcript-node-kind "claude-transcript-model")
(declare-function claude-transcript-node-key "claude-transcript-model")
(declare-function claude-transcript-view--print "claude-transcript-view")

(defun claude-phone-catchup--marker ()
  "The read marker, read once from the file; a missing or damaged file is none."
  (unless claude-phone-catchup--loaded
    (setq claude-phone-catchup--loaded t
          claude-phone-catchup--marker
          (let ((data (and claude-phone-catchup-file (file-readable-p claude-phone-catchup-file)
                           (neomoon-data-read-eld claude-phone-catchup-file))))
            (and (stringp data) data))))
  claude-phone-catchup--marker)

(defun claude-phone-catchup--mark (uuid)
  "Remember UUID as the newest reply read."
  (setq claude-phone-catchup--marker uuid claude-phone-catchup--loaded t)
  (when claude-phone-catchup-file (neomoon-data-write-eld claude-phone-catchup-file uuid)))

(defun claude-phone-catchup--replies (file)
  "The reply nodes (kind text) of the last turns of FILE, oldest first.
Read again only when FILE changed."
  (let* ((attrs (file-attributes file))
         (stamp (list file (file-attribute-size attrs) (file-attribute-modification-time attrs))))
    (neomoon-memo claude-phone-catchup--cache stamp
      (require 'claude-transcript)
      (require 'claude-transcript-model)
      (let ((model (claude-transcript-model-create)))
        (claude-transcript-model-ingest model (car (claude-transcript--tail-read file claude-phone-catchup-turns)))
        (seq-filter (lambda (n) (eq (claude-transcript-node-kind n) 'text))
                    (claude-transcript-model-node-list model))))))

(defun claude-phone-catchup--uuid (node)
  "The identity of the reply NODE: its entry's uuid and its text block's index."
  (let ((key (claude-transcript-node-key node)))
    (format "%s/%s" (nth 1 key) (nth 2 key))))

(defun claude-phone-catchup-unread ()
  "The unread reply nodes of the streamed transcript, oldest first.
With no marker yet, the newest reply becomes it: none is unread."
  (when-let* ((file (funcall claude-phone-catchup-file-function))
              ((file-readable-p file))
              (all (claude-phone-catchup--replies file)))
    (if-let* ((marker (claude-phone-catchup--marker)))
        (let ((tail (seq-drop-while (lambda (n) (not (equal (claude-phone-catchup--uuid n) marker))) all)))
          ;; a marker older than what was read back: all of it is unread
          (if tail (cdr tail) all))
      (claude-phone-catchup--mark (claude-phone-catchup--uuid (car (last all))))
      nil)))

(defun claude-phone-catchup-count ()
  "The number of unread replies; 0 when the transcript cannot be read."
  (or (ignore-errors (length (claude-phone-catchup-unread))) 0))

(defun claude-phone-catchup-open ()
  "Start reading the unread replies from the first."
  (setq claude-phone-catchup--list (claude-phone-catchup-unread) claude-phone-catchup--index 0))

(defun claude-phone-catchup-step (delta)
  "Show the reply DELTA places on; say so at either end."
  (let ((j (+ claude-phone-catchup--index delta)))
    (cond ((< j 0) (message "This is the first one"))
          ((>= j (length claude-phone-catchup--list)) (message "That is the last one"))
          (t (setq claude-phone-catchup--index j)
             (funcall claude-phone-catchup-redraw-function)))))

(defun claude-phone-catchup-done ()
  "Mark everything read up to the newest reply and leave."
  (when-let* ((file (funcall claude-phone-catchup-file-function))
              (all (ignore-errors (claude-phone-catchup--replies file))))
    (claude-phone-catchup--mark (claude-phone-catchup--uuid (car (last all)))))
  (setq claude-phone-catchup--list nil claude-phone-catchup--index 0)
  (funcall claude-phone-catchup-leave-function))

(defun claude-phone-catchup--controls ()
  "Previous, the count, Next and Done as one row of pills."
  (let ((n (length claude-phone-catchup--list)) (i claude-phone-catchup--index))
    (neomoon-button-insert "Prev" 'secondary (lambda () (claude-phone-catchup-step -1)))
    (insert (propertize (format "  %d of %d  " (1+ i) n) 'face 'bold))
    (neomoon-button-insert "Next" (if (< (1+ i) n) 'primary 'secondary) (lambda () (claude-phone-catchup-step 1)))
    (insert "  ")
    (neomoon-button-insert "Done" (if (< (1+ i) n) 'secondary 'primary) #'claude-phone-catchup-done)
    (insert "\n")))

(defun claude-phone-catchup-insert ()
  "Draw the reply being read into the current buffer, full width, the way Talk
draws it, between two rows of pills."
  (if (null claude-phone-catchup--list)
      (progn (insert (propertize "Nothing new to catch up on.\n\n" 'face 'shadow))
             (neomoon-button-insert "Back" 'primary #'claude-phone-catchup-done)
             (insert "\n"))
    (require 'claude-transcript)
    (require 'claude-transcript-view)
    (claude-phone-catchup--controls)
    (insert "\n")
    (let ((node (nth claude-phone-catchup--index claude-phone-catchup--list)))
      (claude-transcript-view--print (list :node node :open t :pad nil)))
    (insert "\n")
    (claude-phone-catchup--controls)))

(provide 'claude-phone-catchup)
;;; claude-phone-catchup.el ends here
