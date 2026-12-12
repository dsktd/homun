;;; nm-shim.el --- The client of the session shim socket -*- lexical-binding: t -*-

;; The one way a session reaches the editor (P1; design/session-shim).  It
;; speaks JSON lines on <role>/stream/shim.sock: `hello' with the cursor
;; <epoch>-<seq> we hold, a snapshot or the deltas after it, then deltas
;; numbered +1 each.  A seen seq is dropped; a gap, a bad delta or a line
;; that does not parse asks for a new snapshot; a new epoch replaces the
;; document; a `v' above ours is refused.  Every one of those is a line in
;; the document ui/shim/<role> (P4: nothing silent) and counts as a resync.
;; Delta paths keep the owner's absolute block index; `blocks_base' of the
;; snapshot shifts them.  JSON enters Lisp only in `nm-shim--decode'.
;; Ops (`nm-shim-send') carry an id and call back on the owner's ack.
;; `nm-shim-handlers' is the one dispatch table of the owner's lines, and
;; hello lists the kinds made from it and from `nm-state-ops' (`nm-shim-kinds')
;; with `nm-shim-schema', so the owner sends what there is a handler for and
;; says `unsupported: please update' for the rest, which the link shows.
;; A lost socket is opened again after 1, 2, 4 ... 30 seconds, from the
;; process sentinel through `nm-defer', never from a periodic job (P9).
;; How lines travel is the transport (`nm-transport'): OPEN (CONN) starts
;; following and returns a function that stops it, SEND (CONN ALIST) takes
;; each line the client would write, and the transport calls `nm-shim-feed'
;; with what the owner says and `nm-shim-lost' when it cannot go on.  The
;; socket is the `local' one, below; a remote client registers the gateway's.

;;; Code:

(require 'cl-lib)
(require 'nm-paths)
(require 'nm-sched)
(require 'nm-state)
(require 'nm-transport)

(defconst nm-shim-version 1 "The highest session state `v' this client reads.")
(defconst nm-shim-schema 1
  "The version of the owner's list of kinds this client was written against.")

(defvar nm-shim-handlers
  '(("snapshot" . nm-shim--snapshot) ("delta" . nm-shim--delta) ("ack" . nm-shim--ack)
    ("error" . nm-shim--said) ("notice" . nm-shim--said))
  "The function of (CONN MSG) for each type of line the owner sends.
`nm-shim--line' calls nothing else, and `nm-shim-kinds' is made from it.")

(defun nm-shim-kinds ()
  "The kinds this client handles, as hello names them: its handlers' types,
a delta once per op of `nm-state-ops'."
  (mapcan (lambda (h)
            (if (equal (car h) "delta")
                (mapcar (lambda (op) (format "delta.%s" (car op))) nm-state-ops)
              (list (car h))))
          nm-shim-handlers))

(defvar nm-shim--conns (make-hash-table :test #'equal) "Connections by role.")

;; The slots of `nm-shim--conn' keep their order: a client that updates in
;; place holds connections made by the older definition, whose records are not
;; made again.  What is new lives beside them, not in them.
(defvar nm-shim--windowed (make-hash-table :test #'eq :weakness 'key)
  "The connections whose first snapshot was asked for as a window of turns.")

(cl-defstruct (nm-shim--conn (:constructor nm-shim--conn-make))
  role socket transport closer parts (backoff 1) awaiting off (resyncs 0) why acks (n 0) doc)

(defun nm-shim--decode (text)
  "The JSON TEXT as Lisp: objects are alists, arrays lists, null is nil."
  (json-parse-string text :object-type 'alist :array-type 'list
                     :null-object nil :false-object :false))

(defun nm-shim--key (conn)
  "The state key of the document CONN follows: a session's, or the one named."
  (or (nm-shim--conn-doc conn) (format "session/%s" (nm-shim--conn-role conn))))

(defun nm-shim--note (conn state)
  "Write the link document of CONN: STATE, the last resync line, the count."
  (nm-state-load (format "ui/shim/%s" (nm-shim--conn-role conn))
                 `((state . ,state) (text . ,(or (nm-shim--conn-why conn) ""))
                   (resyncs . ,(nm-shim--conn-resyncs conn)))))

(defun nm-shim--write (conn alist)
  "Send ALIST to the owner as one JSON line."
  (funcall (cdr (nm-shim--conn-transport conn)) conn alist))

(defun nm-shim--close (conn)
  "Stop what CONN follows through, with the function its transport gave."
  (let ((closer (nm-shim--conn-closer conn)))
    (setf (nm-shim--conn-closer conn) nil)
    (cond ((processp closer) (delete-process closer)) ; a record of the older definition
          ((functionp closer) (funcall closer)))))

;;; The local transport: the owner's socket

(defvar nm-shim--procs (make-hash-table :test #'eq :weakness 'key)
  "The socket process of each connection of the local transport.")

(defun nm-shim--socket-open (conn)
  "OPEN of the local transport: connect CONN's socket; the function that closes it."
  (let ((proc (make-network-process
               :name (format "nm-shim-%s" (nm-shim--conn-role conn))
               :family 'local :service (nm-shim--conn-socket conn)
               :coding 'utf-8 :noquery t
               :filter (lambda (_ s) (nm-shim--filter conn s))
               :sentinel (lambda (p _)
                           (when (and (eq p (gethash conn nm-shim--procs))
                                      (not (process-live-p p)))
                             (remhash conn nm-shim--procs)
                             (nm-shim--lost conn "the socket closed"))))))
    (puthash conn proc nm-shim--procs)
    (lambda () (remhash conn nm-shim--procs) (delete-process proc))))

(defun nm-shim--socket-send (conn alist)
  "SEND of the local transport: ALIST as one JSON line on CONN's socket."
  (process-send-string (gethash conn nm-shim--procs) (concat (json-serialize alist) "\n")))

(nm-transport-register 'local #'nm-shim--socket-open #'nm-shim--socket-send)

(defun nm-shim--resync (conn why)
  "Show WHY, count a resync and ask for a new snapshot."
  (cl-incf (nm-shim--conn-resyncs conn))
  (setf (nm-shim--conn-why conn) (concat "resync: " why)
        (nm-shim--conn-awaiting conn) t)
  (nm-shim--note conn 'syncing)
  (nm-shim--write conn '((op . "snapshot"))))

(defun nm-shim--refuse (conn v)
  "Stop following CONN: the owner speaks a state version above ours."
  (setf (nm-shim--conn-off conn) t
        (nm-shim--conn-why conn)
        (format "refused: state v%s is newer than v%d" v nm-shim-version))
  (nm-shim--note conn 'refused)
  (nm-shim--close conn))

(defcustom nm-shim-fill-after 1.5
  "Seconds after a windowed first snapshot before the older turns are asked for."
  :type 'number :group 'nm)

(defun nm-shim--snapshot (conn msg)
  "Take the snapshot MSG as the whole document of CONN."
  (let* ((state (alist-get 'state msg)) (key (nm-shim--key conn))
         (v (or (alist-get 'v msg) (alist-get 'v (alist-get 'session state))))
         (epoch (alist-get 'epoch msg))
         (was (plist-get (nm-state-meta key) :epoch)))
    (if (and (integerp v) (> v nm-shim-version))
        (nm-shim--refuse conn v)
      (when (and was (not (equal was epoch)))
        (cl-incf (nm-shim--conn-resyncs conn))
        (setf (nm-shim--conn-why conn) (format "resync: new epoch %s" epoch)))
      (nm-state-load key state (list :epoch epoch :seq (alist-get 'seq msg)
                                     :base (or (alist-get 'blocks_base msg) 0)))
      (setf (nm-shim--conn-awaiting conn) nil (nm-shim--conn-backoff conn) 1)
      (nm-shim--note conn 'live)
      (when (gethash conn nm-shim--windowed) (nm-shim--fill conn)))))

(defun nm-shim--fill (conn)
  "CONN's first snapshot held the newest turns only: ask for the rest later.
The view is drawn from the newest turns first; the plain snapshot that comes
back holds the older ones (the owner's 20) and replaces the document."
  (remhash conn nm-shim--windowed)
  (nm-defer (lambda ()
              (when (and (eq conn (gethash (nm-shim--conn-role conn) nm-shim--conns))
                         (nm-shim--conn-closer conn))
                (setf (nm-shim--conn-awaiting conn) t)
                (nm-shim--write conn '((op . "snapshot")))))
            nm-shim-fill-after (list 'nm-shim-fill (nm-shim--conn-role conn))))

(defun nm-shim--segments (path base)
  "The pointer PATH as segments, a block index moved down by BASE.
Nil for a block older than the snapshot, which we never held."
  (let ((segs (mapcar (lambda (s) (string-replace "~0" "~" (string-replace "~1" "/" s)))
                      (cdr (split-string path "/")))))
    (if (and (equal (car segs) "blocks") (cadr segs)
             (string-match-p "\\`[0-9]+\\'" (cadr segs)))
        (let ((i (- (string-to-number (cadr segs)) base)))
          (and (>= i 0) (cons "blocks" (cons (number-to-string i) (cddr segs)))))
      segs)))

(defun nm-shim--delta (conn msg)
  "Apply the delta MSG to CONN's document: in order, once, or resync."
  (let* ((key (nm-shim--key conn)) (meta (nm-state-meta key))
         (have (plist-get meta :seq)) (seq (alist-get 'seq msg))
         (path (alist-get 'path msg)) (epoch (alist-get 'epoch msg)))
    (cond ((nm-shim--conn-awaiting conn))
          ((null have) (nm-shim--resync conn "delta before a snapshot"))
          ((and epoch (not (equal epoch (plist-get meta :epoch))))
           (nm-shim--resync conn (format "delta of epoch %s, have %s" epoch
                                         (plist-get meta :epoch))))
          ((<= seq have))
          ((/= seq (1+ have))
           (nm-shim--resync conn (format "gap, have %d and got %d" have seq)))
          (t (condition-case nil
                 (let ((segs (nm-shim--segments path (plist-get meta :base))))
                   (when segs
                     (nm-state-apply key (intern (alist-get 'op msg)) segs
                                     (alist-get 'value msg)))
                   (nm-state-set-meta key (plist-put (copy-sequence meta) :seq seq)))
               (nm-state-bad
                (nm-shim--resync conn (format "delta %d does not fit %s" seq path))))))))

(defun nm-shim--ack (conn msg)
  "Call back the op that the ack MSG answers."
  (let ((cell (assoc (alist-get 'id msg) (nm-shim--conn-acks conn))))
    (when cell
      (setf (nm-shim--conn-acks conn) (delq cell (nm-shim--conn-acks conn)))
      (funcall (cdr cell) (eq (alist-get 'ok msg) t) (alist-get 'error msg)))))

(defun nm-shim--said (conn msg)
  "Show what the owner says in MSG, an error or a notice, on CONN's link (P4)."
  (let ((kind (alist-get 'kind msg)))
    (setf (nm-shim--conn-why conn)
          (format "the owner: %s%s" (if kind (concat kind " ") "")
                  (or (alist-get 'error msg) (alist-get 'text msg) "?")))
    (nm-shim--note conn (or (nm-get (format "ui/shim/%s" (nm-shim--conn-role conn)) 'state)
                            'syncing))))

(defun nm-shim--line (conn line)
  "Handle one LINE from the owner of CONN: by its type, through `nm-shim-handlers'."
  (let* ((msg (condition-case nil (nm-shim--decode line) (error nil)))
         (type (and (consp msg) (alist-get 'type msg)))
         (handler (cdr (assoc type nm-shim-handlers))))
    (cond (handler (funcall handler conn msg))
          ((and (null type) (not (nm-shim--conn-awaiting conn)))
           (nm-shim--resync conn "a line that is not JSON")))))

(defun nm-shim--filter (conn chunk)
  "Take CHUNK from CONN's socket: whole lines in order, one flush at the end."
  (push chunk (nm-shim--conn-parts conn))
  (when (string-search "\n" chunk)
    (let ((lines (split-string (apply #'concat (reverse (nm-shim--conn-parts conn)))
                               "\n")))
      (setf (nm-shim--conn-parts conn) (and (not (string-empty-p (car (last lines))))
                                            (list (car (last lines)))))
      (dolist (line (butlast lines))
        (unless (or (string-empty-p line) (nm-shim--conn-off conn))
          (nm-shim--line conn line)))
      (nm-state-flush))))

(defun nm-shim-feed (conn chunk)
  "Take CHUNK from the owner of CONN, as a transport does."
  (nm-shim--filter conn chunk))

(defun nm-shim-lost (conn why)
  "The way to the owner of CONN is gone for WHY: fail its ops, open it later."
  (nm-shim--lost conn why))

(defcustom nm-shim-absent-every 30
  "Seconds before a document that has no owner yet is looked for again."
  :type 'number :group 'nm)

(defun nm-shim-absent (conn why)
  "The document CONN follows has no owner (yet): WHY.
That is the document's state, not the link's: it is noted as `absent', which
the strip and the compose header leave quiet, and looked for again later.
Nothing fails; the other documents of the link go on."
  (unless (nm-shim--conn-off conn)
    (nm-shim--close conn)
    (setf (nm-shim--conn-why conn) why)
    (nm-shim--note conn 'absent)
    (nm-state-flush)
    (nm-defer (lambda () (when (eq conn (gethash (nm-shim--conn-role conn) nm-shim--conns))
                           (nm-shim--open conn)))
              nm-shim-absent-every (list 'nm-shim (nm-shim--conn-role conn)))))

(defun nm-shim--lost (conn why)
  "The socket of CONN is gone for WHY: fail its ops, open it again later."
  (nm-shim--close conn)
  (dolist (cell (prog1 (nm-shim--conn-acks conn) (setf (nm-shim--conn-acks conn) nil)))
    (funcall (cdr cell) nil "disconnected"))
  (unless (nm-shim--conn-off conn)
    (setf (nm-shim--conn-why conn) why)
    (nm-shim--note conn 'down)
    (nm-state-flush)
    (let ((delay (nm-shim--conn-backoff conn)))
      (setf (nm-shim--conn-backoff conn) (min 30 (* 2 delay)))
      (nm-defer (lambda () (when (eq conn (gethash (nm-shim--conn-role conn) nm-shim--conns))
                             (nm-shim--open conn)))
                delay (list 'nm-shim (nm-shim--conn-role conn))))))

(defun nm-shim--open (conn)
  "Open CONN's socket and say hello with the cursor we hold."
  (setf (nm-shim--conn-parts conn) nil (nm-shim--conn-awaiting conn) nil)
  (condition-case err
      (let* ((closer (funcall (car (nm-shim--conn-transport conn)) conn))
             (meta (nm-state-meta (nm-shim--key conn)))
             (window (and (not (plist-get meta :epoch)) (not (nm-shim--conn-doc conn))
                          (nm-transport-window))))
        (setf (nm-shim--conn-closer conn) closer)
        (if window (puthash conn t nm-shim--windowed) (remhash conn nm-shim--windowed))
        (nm-shim--write
         conn `((op . "hello") (v . [,nm-shim-version])
                (kinds . ,(vconcat (nm-shim-kinds))) (schema . ,nm-shim-schema)
                ,@(and window `((window . ,window)))
                ,@(and (plist-get meta :epoch)
                       `((since . ,(format "%s-%d" (plist-get meta :epoch)
                                           (plist-get meta :seq))))))))
    (error (nm-shim--lost conn (error-message-string err)))))

(defun nm-shim-connect (role &optional socket doc)
  "Follow ROLE's session through the transport in use (`nm-transport').
The local one connects SOCKET (default: ROLE's shim socket).  With DOC,
that state key (tasks, inbox) is what is followed and ROLE names the link."
  (nm-shim-disconnect role)
  (let ((conn (nm-shim--conn-make :role role :doc doc :transport (nm-transport-impl)
                                  :socket (or socket (nm-shim-socket role)))))
    (puthash role conn nm-shim--conns)
    (nm-shim--open conn)
    conn))

(defun nm-shim-disconnect (role)
  "Stop following ROLE; its document stays as it was."
  (let ((conn (gethash role nm-shim--conns)))
    (when conn
      (setf (nm-shim--conn-off conn) t)
      (remhash role nm-shim--conns)
      (nm-sched-cancel (list 'nm-shim role))
      (nm-sched-cancel (list 'nm-shim-fill role))
      (nm-shim--close conn))))

(defun nm-shim-retry (role)
  "Open ROLE's connection again now, instead of at the end of its backoff."
  (let ((conn (gethash role nm-shim--conns)))
    (when (and conn (not (nm-shim--conn-off conn)))
      (nm-sched-cancel (list 'nm-shim role))
      (nm-shim--close conn)
      (setf (nm-shim--conn-backoff conn) 1)
      (nm-shim--open conn))))

(defun nm-shim-send (role op callback)
  "Send OP, an alist such as ((op . \"say\") (text . \"hi\")), to ROLE's owner.
CALLBACK is called with (OK ERROR) on the ack, or with nil at once when
there is no connection.  An `id' in OP is kept, so that a resend of an op
the owner may have taken acts once (the owner answers a seen id again
without acting); without one it is numbered here.  Returns the id."
  (let* ((conn (gethash role nm-shim--conns))
         (id (and conn (or (alist-get 'id op)
                           (format "nm-%d" (cl-incf (nm-shim--conn-n conn)))))))
    (if (not (and conn (nm-shim--conn-closer conn)))
        (funcall callback nil "not connected")
      (push (cons id callback) (nm-shim--conn-acks conn))
      (nm-shim--write conn (cons (cons 'id id) (assq-delete-all 'id (copy-sequence op))))
      id)))

(provide 'nm-shim)
;;; nm-shim.el ends here
