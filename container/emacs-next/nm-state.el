;;; nm-state.el --- The replica: documents by key, changed only by deltas -*- lexical-binding: t -*-

;; One replica of what the owners publish (P1).  A document is a JSON value
;; decoded once (`nm-shim--decode': objects are alists with symbol keys,
;; arrays are lists) under a key such as "session/manager".  Only nm-shim
;; and nm-source write it; everything else reads with `nm-get' and listens
;; with `nm-subscribe'.
;;
;; A path is a list (KEY SEG...): SEG is a symbol for an object key and an
;; integer for an array index.  A change marks its path dirty; the writer
;; calls `nm-state-flush' once at the end of its filter call, and each
;; subscriber whose prefix is on a dirty path (or the other way round) is
;; called once with the dirty paths that touch it (P9: draw on change).
;; Edits are functional, so a failed delta leaves the document untouched.

;;; Code:

(require 'seq)
(require 'subr-x)
(require 'nm-sched)

(define-error 'nm-state-bad "A delta does not fit the document")

(defvar nm-state--docs (make-hash-table :test #'equal)
  "Every document as (DOC . META), by key; META is a plist the writer owns.")
(defvar nm-state--dirty nil "The changed paths since the last flush, newest first.")
(defvar nm-state--subs nil "The subscriptions, each (PREFIX . FUNCTION).")
(defvar nm-state--trail nil "While a delta applies: the converted keys so far.")
(defvar nm-state-flush-hook nil
  "Functions run once at the end of every `nm-state-flush', after the subscribers.
The render core draws the dirty, visible views here: one draw per flush (P9).")

(defun nm-state--obj-p (node)
  "Non-nil when NODE is a decoded JSON object (an alist with symbol keys)."
  (and (consp node) (consp (car node)) (symbolp (car (car node)))))

(defun nm-state--index-p (seg)
  "Non-nil when the pointer segment SEG is an array index."
  (string-match-p "\\`[0-9]+\\'" seg))

(defun nm-state--key (node seg)
  "The key of the pointer segment SEG in NODE: a symbol or an integer."
  (cond ((not (listp node)) (signal 'nm-state-bad (list seg)))
        ((or (nm-state--obj-p node) (and (null node) (not (nm-state--index-p seg))))
         (intern seg))
        ((nm-state--index-p seg) (string-to-number seg))
        (t (signal 'nm-state-bad (list seg)))))

(defun nm-state--get (node key)
  "The child of NODE at KEY, or nil."
  (if (integerp key) (nth key node) (alist-get key node)))

(defun nm-state--put (node key value)
  "NODE with KEY set to VALUE, as a new node."
  (cond ((integerp key)
         (unless (< key (length node)) (signal 'nm-state-bad (list key)))
         (append (seq-take node key) (list value) (nthcdr (1+ key) node)))
        ((assq key node)
         (mapcar (lambda (c) (if (eq (car c) key) (cons key value) c)) node))
        (t (append node (list (cons key value))))))

(defun nm-state--drop (node key)
  "NODE without KEY, as a new node."
  (cond ((not (integerp key)) (seq-remove (lambda (c) (eq (car c) key)) node))
        ((< key (length node)) (append (seq-take node key) (nthcdr (1+ key) node)))
        (t (signal 'nm-state-bad (list key)))))

(defconst nm-state-ops
  (list (cons 'set (lambda (node key _old value) (nm-state--put node key value)))
        (cons 'append (lambda (node key old value)
                        (unless (and (stringp old) (stringp value))
                          (signal 'nm-state-bad '(append)))
                        (nm-state--put node key (concat old value))))
        (cons 'add (lambda (node key old value)
                     (unless (listp old) (signal 'nm-state-bad '(add)))
                     (nm-state--put node key (append old (list value)))))
        (cons 'remove (lambda (node key _old _value) (nm-state--drop node key))))
  "The delta ops, each with the function of (NODE KEY OLD VALUE) that applies it.
The one table: `nm-state--walk' applies through it, and the client's hello
lists the delta kinds it handles from it (`nm-shim-kinds').")

(defun nm-state--walk (node segs op value)
  "NODE with the delta OP of VALUE applied at the pointer segments SEGS."
  (let* ((key (nm-state--key node (car segs)))
         (old (nm-state--get node key)))
    (push key nm-state--trail)
    (if (cdr segs)
        (nm-state--put node key (nm-state--walk old (cdr segs) op value))
      (funcall (or (alist-get op nm-state-ops) (signal 'nm-state-bad (list op)))
               node key old value))))

(defun nm-state--mark (path)
  "Note that PATH changed."
  (unless (member path nm-state--dirty) (push path nm-state--dirty)))

(defun nm-state--related-p (a b)
  "Non-nil when the path A is a prefix of B or B of A."
  (while (and a b (equal (car a) (car b))) (setq a (cdr a) b (cdr b)))
  (or (null a) (null b)))

(defun nm-state-load (key doc &optional meta)
  "Make DOC the whole document KEY, with the plist META kept beside it."
  (puthash key (cons doc meta) nm-state--docs)
  (nm-state--mark (list key)))

(defun nm-ui-set (name value)
  "Make VALUE the UI document \"ui/NAME\" (focus, pins, folds, shape: P1).
UI state is state, so views read it like any other document."
  (nm-state-load (concat "ui/" name) value)
  (nm-state-flush))

(defun nm-state--save (key file)
  "Write the document KEY to FILE whole, through a temporary file and a rename."
  ;; documents may hold transcripts: the directory 0700, the file 0600
  (with-file-modes #o700 (make-directory (file-name-directory file) t))
  (let ((tmp (concat file ".tmp")) (print-length nil) (print-level nil))
    (with-file-modes #o600
      (with-temp-file tmp (prin1 (nm-get key) (current-buffer))))
    (rename-file tmp file t)))

(defun nm-state-persist (key file &optional lazy meta)
  "Load the document KEY from FILE when it exists, then keep FILE equal to it.
Every change is written at its flush; with LAZY, once the editor is idle,
which suits a draft but not an unsent message.  A loaded document gets
the plist META.  A file that cannot be read is reported (P4) and left
alone until the document changes."
  (when (file-readable-p file)
    (condition-case err
        (nm-state-load key (with-temp-buffer (insert-file-contents file)
                                             (read (current-buffer)))
                       meta)
      (error (display-warning 'nm-state (format "%s unreadable: %s" file
                                                (error-message-string err))
                              :error))))
  (nm-subscribe (list key)
                (lambda (_) (if lazy (nm-idle (lambda () (nm-state--save key file))
                                              (list 'nm-save key))
                              (nm-state--save key file)))))

(defun nm-state-drop (key)
  "Forget the document KEY."
  (remhash key nm-state--docs)
  (nm-state--mark (list key)))

(defun nm-state-meta (key)
  "The plist the writer keeps with the document KEY."
  (cdr (gethash key nm-state--docs)))

(defun nm-state-set-meta (key meta)
  "Replace the plist kept with the document KEY by META."
  (let ((cell (gethash key nm-state--docs)))
    (when cell (setcdr cell meta))))

(defun nm-state-apply (key op segs value)
  "Apply a delta to the document KEY and mark its path.
OP is `set', `append', `add' or `remove'; SEGS are the segments of the
JSON pointer as strings.  A delta that does not fit signals `nm-state-bad'
and changes nothing."
  (let* ((cell (or (gethash key nm-state--docs) (signal 'nm-state-bad (list key))))
         (nm-state--trail nil)
         (doc (cond (segs (nm-state--walk (car cell) segs op value))
                    ((eq op 'set) value)
                    (t (signal 'nm-state-bad (list op))))))
    (setcar cell doc)
    (nm-state--mark
     (cons key (reverse (if (eq op 'remove) (cdr nm-state--trail)
                          nm-state--trail))))))

(defun nm-get (key &rest segs)
  "The value at the path (KEY . SEGS), or nil."
  (let ((node (car (gethash key nm-state--docs))))
    (dolist (seg segs node)
      (setq node (and (listp node) (if (integerp seg) (nth seg node)
                                     (alist-get seg node)))))))

(defun nm-state-keys ()
  "The keys of every document held, sorted."
  (sort (hash-table-keys nm-state--docs) #'string<))

(defun nm-subscribe (prefix fn)
  "Call FN with the changed paths under PREFIX, once per flush.
PREFIX is a path (KEY SEG...); the result goes to `nm-unsubscribe'."
  (car (push (cons prefix fn) nm-state--subs)))

(defun nm-unsubscribe (sub)
  "Remove the subscription SUB."
  (setq nm-state--subs (remq sub nm-state--subs)))

(defun nm-state-flush ()
  "Tell every subscriber the paths that changed since the last flush.
A failing subscriber is reported and the others still run."
  (let ((dirty (nreverse nm-state--dirty)))
    (setq nm-state--dirty nil)
    (dolist (sub (reverse nm-state--subs))
      (let ((hit (seq-filter (lambda (p) (nm-state--related-p (car sub) p)) dirty)))
        (when hit
          (condition-case err (funcall (cdr sub) hit)
            (error (display-warning
                    'nm-state (format "subscriber of %S failed: %s" (car sub)
                                      (error-message-string err))
                    :error)))))))
  (run-hooks 'nm-state-flush-hook))

(provide 'nm-state)
;;; nm-state.el ends here
