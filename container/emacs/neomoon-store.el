;;; neomoon-store.el --- The one reader of files -*- coding: utf-8; lexical-binding: t -*-

;; SPDX-License-Identifier: Unlicense

;;; Commentary:

;; Views never open files: they ask a store.  A store follows one file and tracks its
;; offset, size, inode and mtime.
;;
;; KIND `lines': an append-only file of lines (JSON lines).  `neomoon-store-poll' reads
;; only the bytes appended since the last read, up to the last complete line, and parses
;; each line with PARSER (a function of the line, a nil result is skipped).  A smaller
;; size or another inode (rotation, truncation) drops the records and starts at 0.
;; KIND `json': a file read whole when its inode, size or mtime changed; PARSER runs in a
;; buffer holding it (default: JSON as alists); `neomoon-store-value' is the result.
;;
;; `neomoon-store-records' gives the records from an absolute index, so a reader keeps a
;; cursor (`neomoon-store-end') instead of a copy.  `neomoon-store-revision' counts the
;; changes.  `neomoon-store-subscribe' calls a function after a change, at idle only.
;; `neomoon-store-watch' polls on a file-notify event: no timer.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'filenotify)
(require 'neomoon-sched)

(cl-defstruct (neomoon-store (:constructor neomoon-store--make) (:conc-name neomoon-store--)
                             (:copier nil))
  kind path parser
  (offset 0) size inode mtime
  records tail (base 0) (count 0) limit
  (revision 0) value
  subscribers watch notify-pending
  ;; New slots go last: byte-compiled callers inline the accessors as slot
  ;; indexes, so a slot added in between shifts every later one under them
  name)

(defvar neomoon-store--registry (make-hash-table :test #'equal) "(KIND . PATH) to store.")

(defun neomoon-store--migrate (store)
  "STORE in the current slot layout: a live reload keeps the stores of the old one.
A store from before the name slot is shorter and gets it as nil; one from the
short-lived layout with name fourth has a non-number where offset is now."
  (let ((n (length (neomoon-store--make))))
    (cond ((< (length store) n)
           (let ((new (make-record 'neomoon-store (1- n) nil)))
             (dotimes (i (length store)) (aset new i (aref store i)))
             new))
          ((not (numberp (aref store 4)))
           (let ((new (copy-sequence store)))
             (dotimes (i (- n 5)) (aset new (+ 4 i) (aref store (+ 5 i))))
             (aset new (1- n) (aref store 4))
             new))
          (t store))))

(defun neomoon-store--rewatch (store)
  "Watch STORE again: a watch's callback holds the store it was made for, which a
migration replaced."
  (when-let* ((watch (neomoon-store--watch store)))
    (ignore-errors (file-notify-rm-watch watch))
    (setf (neomoon-store--watch store) nil)
    (neomoon-store-watch store)))

(defun neomoon-store--migrate-all ()
  "Every open store in the current layout, its watch calling the store itself."
  (let (watched)
    (maphash (lambda (key store)
               (let ((new (neomoon-store--migrate store)))
                 (unless (eq new store) (puthash key new neomoon-store--registry))
                 (push new watched)))
             neomoon-store--registry)
    (mapc #'neomoon-store--rewatch watched)))

(defvar neomoon-store-bytes-read 0 "Bytes the stores read from files since startup.")

(defun neomoon-store--json () (json-parse-buffer :object-type 'alist))

(defun neomoon-store-open (kind path &optional parser name)
  "The store of KIND (`lines' or `json') for PATH; the same one while it is open.
PARSER turns a line (`lines') or the buffer (`json') into a record.  A view that
needs its own records of a file others read with another parser gives a NAME:
the store of that name is its own, with its own offset."
  (let* ((path (expand-file-name path))
         (key (if name (list kind path name) (cons kind path)))
         (hit (gethash key neomoon-store--registry)))
    (unless (memq kind '(lines json)) (error "Unknown store kind %S" kind))
    (when (and hit parser) (setf (neomoon-store--parser hit) parser))
    (or hit
        (puthash key (neomoon-store--make
                      :kind kind :path path :name name
                      :parser (or parser (if (eq kind 'json) #'neomoon-store--json #'identity)))
                 neomoon-store--registry))))

(defun neomoon-store-limit (store n)
  "Keep only the newest N records of STORE; their indexes stay absolute."
  (setf (neomoon-store--limit store) n)
  store)

(defun neomoon-store--reset (store)
  (setf (neomoon-store--records store) nil (neomoon-store--tail store) nil
        (neomoon-store--base store) 0 (neomoon-store--count store) 0
        (neomoon-store--offset store) 0 (neomoon-store--value store) nil))

(defun neomoon-store--push (store record)
  (let ((cell (list record)))
    (if (neomoon-store--tail store)
        (setcdr (neomoon-store--tail store) cell)
      (setf (neomoon-store--records store) cell))
    (setf (neomoon-store--tail store) cell)
    (cl-incf (neomoon-store--count store))
    (when-let* ((n (neomoon-store--limit store))
                ((> (neomoon-store--count store) n)))
      (setf (neomoon-store--records store) (cdr (neomoon-store--records store)))
      (cl-incf (neomoon-store--base store))
      (cl-decf (neomoon-store--count store)))))

(defun neomoon-store--stat (store)
  "(SIZE INODE MTIME) of the file of STORE, or nil when it is gone."
  (when-let* ((attrs (file-attributes (neomoon-store--path store))))
    (list (or (file-attribute-size attrs) 0) (file-attribute-inode-number attrs)
          (file-attribute-modification-time attrs))))

(defun neomoon-store--poll-lines (store size)
  "Parse the complete lines of STORE between its offset and SIZE; non-nil when
records came."
  (let* ((from (neomoon-store--offset store))
         (chunk (with-temp-buffer
                  (set-buffer-multibyte nil)
                  (insert-file-contents-literally (neomoon-store--path store) nil from size)
                  (cl-incf neomoon-store-bytes-read (- size from))
                  (buffer-string)))
         (end (let ((i (length chunk)))
                (while (and (> i 0) (/= (aref chunk (1- i)) ?\n)) (setq i (1- i)))
                i))
         added)
    (setf (neomoon-store--offset store) (+ from end))
    (dolist (line (split-string (decode-coding-string (substring chunk 0 end) 'utf-8) "\n" t))
      (when-let* ((record (funcall (neomoon-store--parser store) line)))
        (neomoon-store--push store record)
        (setq added t)))
    added))

(defun neomoon-store--poll-json (store size)
  "Read the file of STORE whole; non-nil when it parsed."
  (with-temp-buffer
    (insert-file-contents (neomoon-store--path store))
    (cl-incf neomoon-store-bytes-read size)
    (goto-char (point-min))
    (condition-case nil
        (progn (setf (neomoon-store--value store) (funcall (neomoon-store--parser store))) t)
      (error (setf (neomoon-store--value store) nil)))))

(defun neomoon-store--read-new (store stat)
  "Read what changed in STORE per STAT; non-nil when its records changed.
Remembers STAT, except for a `json' file that did not parse (read again next
time)."
  (pcase-let* ((`(,size ,inode ,mtime) stat)
               (same (and stat (equal inode (neomoon-store--inode store))))
               (changed nil))
    (if (eq (neomoon-store--kind store) 'json)
        (progn
          (setq changed t)
          (if (and stat (neomoon-store--poll-json store size))
              (setf (neomoon-store--size store) size (neomoon-store--inode store) inode
                    (neomoon-store--mtime store) mtime)
            (setf (neomoon-store--value store) nil (neomoon-store--size store) nil
                  (neomoon-store--inode store) nil (neomoon-store--mtime store) nil)))
      (when (or (null stat) (not same) (< size (neomoon-store--offset store)))
        (when (> (neomoon-store--offset store) 0) (setq changed t))
        (neomoon-store--reset store))
      (when (and stat (> size (neomoon-store--offset store))
                 (neomoon-store--poll-lines store size))
        (setq changed t))
      (setf (neomoon-store--size store) (car stat) (neomoon-store--inode store) inode
            (neomoon-store--mtime store) mtime))
    changed))

(defun neomoon-store-poll (store)
  "Read what is new in the file of STORE; non-nil when its records changed.
It costs a stat when nothing happened."
  (let* ((stat (neomoon-store--stat store))
         (still (and stat (equal stat (list (neomoon-store--size store)
                                            (neomoon-store--inode store)
                                            (neomoon-store--mtime store))))))
    (when (and (not still)
               (or (neomoon-store--stat store) (neomoon-store--size store))
               (neomoon-store--read-new store stat))
      (cl-incf (neomoon-store--revision store))
      (neomoon-store--notify store)
      t)))

(defun neomoon-store-seek (store pos)
  "Start reading STORE at byte POS (negative: from the end), forgetting the past.
A line cut by POS fails to parse and is skipped."
  (neomoon-store--reset store)
  (let* ((stat (neomoon-store--stat store))
         (size (or (car stat) 0)))
    (setf (neomoon-store--offset store) (min size (if (< pos 0) (max 0 (+ size pos)) pos))
          (neomoon-store--inode store) (nth 1 stat)
          (neomoon-store--size store) nil))
  (cl-incf (neomoon-store--revision store))
  store)

(defun neomoon-store-records (store &optional from)
  "The records of STORE with an absolute index from FROM (default 0), oldest first."
  (nthcdr (max 0 (- (or from 0) (neomoon-store--base store))) (neomoon-store--records store)))

(defun neomoon-store-end (store)
  "The index after STORE's last record: a cursor for `neomoon-store-records'."
  (+ (neomoon-store--base store) (neomoon-store--count store)))

(defun neomoon-store-value (store)
  "The parsed file of a `json' STORE, as of the last poll."
  (neomoon-store--value store))

(defun neomoon-store-file (path parser)
  "What PARSER (called in a buffer of PATH) returns, or nil when unreadable.
Kept until the file changes: do not modify it.  A file that fails to parse
is read again."
  (let ((store (neomoon-store-open 'json path)))
    (unless (eq (neomoon-store--parser store) parser)
      (setf (neomoon-store--parser store) parser (neomoon-store--size store) nil))
    (neomoon-store-poll store)
    (neomoon-store-value store)))

(defun neomoon-store-revision(store)
  "How many times the records of STORE changed."
  (neomoon-store--revision store))

;;; Subscribers and watching

(defun neomoon-store--notify (store)
  (when (and (neomoon-store--subscribers store) (not (neomoon-store--notify-pending store)))
    (setf (neomoon-store--notify-pending store) t)
    (neomoon-sched-after-idle
     0 (lambda ()
         (setf (neomoon-store--notify-pending store) nil)
         (dolist (fn (neomoon-store--subscribers store))
           (with-demoted-errors "store subscriber: %S" (funcall fn store))))
     (list 'neomoon-store (neomoon-store--path store)))))

(defun neomoon-store-subscribe (store fn)
  "Call FN with STORE after its records changed, once Emacs is idle."
  (cl-pushnew fn (neomoon-store--subscribers store))
  store)

(defun neomoon-store-watch (store)
  "Poll STORE when its file changes (file-notify; no timer); idempotent."
  (let ((dir (file-name-directory (neomoon-store--path store)))
        (name (file-name-nondirectory (neomoon-store--path store))))
    (when (and (not (neomoon-store--watch store)) (file-directory-p dir))
      (setf (neomoon-store--watch store)
            (ignore-errors
              (file-notify-add-watch
               dir '(change)
               (lambda (event)
                 (when (equal (file-name-nondirectory (car (last event))) name) ; a rename: its target
                   (neomoon-sched-guard "store-watch-poll" (neomoon-store-poll store)))))))))
  store)

(defun neomoon-store-drop (store)
  "Forget STORE: stop its watch and subscribers, and close it."
  (when (neomoon-store--watch store)
    (ignore-errors (file-notify-rm-watch (neomoon-store--watch store))))
  (setf (neomoon-store--watch store) nil (neomoon-store--subscribers store) nil)
  (remhash (if (neomoon-store--name store)
               (list (neomoon-store--kind store) (neomoon-store--path store) (neomoon-store--name store))
             (cons (neomoon-store--kind store) (neomoon-store--path store)))
           neomoon-store--registry)
  nil)

;; A live reload of this file: stores of an older layout move to this one
(neomoon-store--migrate-all)

(provide 'neomoon-store)
;;; neomoon-store.el ends here
