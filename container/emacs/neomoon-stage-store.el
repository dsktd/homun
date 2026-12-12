;;; neomoon-stage-store.el --- Stage scenes: the store, patches, ownership, the buffers -*- lexical-binding: t -*-

;; The scenes agents show on the Stage, one per id, kept in `neomoon-stage-scenes' and in
;; `neomoon-stage-dir'/<id>.json so they survive an Emacs restart.  Every change is refused
;; whole or applied whole: a refusal signals `neomoon-stage-refused' with (ERROR FIELD LIMIT),
;; which the API answers as {error, field, limit}; a tree the validator refuses signals
;; `neomoon-stage-invalid' (FIELD MESSAGE).  Nothing is drawn before a change is accepted.
;;
;; Patch paths are by id: /<node-id>, /<node-id>/<field>, /<node-id>/<list>/<item-id> and
;; /<node-id>/<list>/<item-id>/<field>; an item id of `-' appends.  Only the scene's owner
;; role patches or closes it; the role "cal" may close or pin any scene.

(require 'neomoon-paths)
(require 'neomoon-data)
(require 'neomoon-apps)
(require 'neomoon-layout)
(require 'cl-lib)
(require 'neomoon-proc)
(require 'json)
(require 'subr-x)
(require 'neomoon-stage)
(require 'neomoon-view)
(require 'neomoon-menu)
(require 'neomoon-button)
(defvar touch-screen-delay)

(define-error 'neomoon-stage-refused "Stage call refused")

(defvar neomoon-stage-dir (neomoon-root-file ".homun/state/stage/")
  "Where every open scene is kept as <id>.json; closed ones go to closed/.")

(defconst neomoon-stage-lifetimes '("turn" "ephemeral" "pinned" "system"))
(defconst neomoon-stage-max-bytes (* 256 1024) "Largest scene, as JSON.")
(defconst neomoon-stage-max-nodes 2000)
(defconst neomoon-stage-max-ops 64 "Ops in one patch.")
(defconst neomoon-stage-max-rate 20 "Patches per second per scene.")
(defconst neomoon-stage-max-tabs 6 "Open turn and ephemeral scenes; the least recently used one goes first.")
(defvar neomoon-stage-max-pinned 48
  "Open pinned and system scenes.  Never closed for room: a new one past the limit
is refused.")
(defconst neomoon-stage-max-log 100 "Patches kept per scene.")

(cl-defstruct (neomoon-stage-scene (:constructor neomoon-stage-scene--make) (:copier nil))
  id owner session title lifetime stale-ms (version 0) root patches (used 0.0) recent render-ms)

(defvar neomoon-stage-scenes (make-hash-table :test #'equal) "Scene id to its `neomoon-stage-scene'.")

(defun neomoon-stage--refuse (error field &optional limit)
  (signal 'neomoon-stage-refused (list error field limit)))

(defun neomoon-stage-scene (id)
  "The open scene ID, else refuse."
  (or (gethash id neomoon-stage-scenes) (neomoon-stage--refuse "no such scene" "id")))

(defun neomoon-stage--may (caller scene)
  (unless (or (equal caller "cal") (equal caller (neomoon-stage-scene-owner scene)))
    (neomoon-stage--refuse "not owner" "id")))

;;; JSON

(defun neomoon-stage-parse (text)
  "TEXT as scene data: objects as alists, arrays as lists, false as :false."
  (json-parse-string text :object-type 'alist :array-type 'list :null-object nil :false-object :false))

(defun neomoon-stage--jsonable (x)
  "X ready for `json-encode': objects stay alists, every other list becomes a
vector, so an array of arrays (polygon points) is not read as an object."
  (cond ((eq x :false) :json-false)
        ((null x) x)
        ((and (consp x) (cl-every (lambda (e) (and (consp e) (car e) (symbolp (car e)))) x))
         (mapcar (lambda (e) (cons (car e) (neomoon-stage--jsonable (cdr e)))) x))
        ((listp x) (vconcat (mapcar #'neomoon-stage--jsonable x)))
        ((vectorp x) (vconcat (mapcar #'neomoon-stage--jsonable x)))
        (t x)))

(defun neomoon-stage-encode (x) (json-encode (neomoon-stage--jsonable x)))

(defun neomoon-stage--count (node)
  "Nodes in the tree NODE."
  (1+ (cl-loop for (_ . v) in node
               when (and (consp v) (consp (car v)) (consp (caar v)))
               sum (cl-loop for c in v when (and (consp c) (assq 'type c)) sum (neomoon-stage--count c)))))

(defun neomoon-stage--check-tree (root)
  (when (> (string-bytes (neomoon-stage-encode root)) neomoon-stage-max-bytes)
    (neomoon-stage--refuse "scene too large" "root" "max_bytes"))
  (when (> (neomoon-stage--count root) neomoon-stage-max-nodes)
    (neomoon-stage--refuse "too many nodes" "root" "max_nodes"))
  (neomoon-stage-validate root))

;;; Paths and ops

(defun neomoon-stage--obj-p (x) (and (consp x) (consp (car x)) (symbolp (caar x))))

(defun neomoon-stage--find (node id)
  "The node with ID in the tree NODE, and its parent's list cell: (NODE . CELL)."
  (if (equal (alist-get 'id node) id) (cons node nil)
    (cl-loop for cell in node
             thereis (and (consp (cdr cell)) (neomoon-stage--obj-p (cadr cell))
                          (cl-loop for c in (cdr cell)
                                   thereis (if (and (neomoon-stage--obj-p c) (equal (alist-get 'id c) id))
                                               (cons c cell)
                                             (and (neomoon-stage--obj-p c) (assq 'type c)
                                                  (neomoon-stage--find c id))))))))

(defun neomoon-stage--put (obj key value)
  "Set KEY of the alist OBJ to VALUE in place."
  (if-let* ((cell (assq key obj))) (setcdr cell value) (nconc obj (list (cons key value)))))

(defun neomoon-stage--drop (obj key)
  "Remove KEY from the alist OBJ in place (OBJ keeps at least one key)."
  (when-let* ((cell (assq key obj)))
    (if (and (eq (car obj) cell) (cdr obj))
        (progn (setcar obj (cadr obj)) (setcdr obj (cddr obj)))
      (delq cell obj))))

(defun neomoon-stage--replace (obj new)
  (setcar obj (car new)) (setcdr obj (cdr new)))

(defun neomoon-stage--apply (root op i)
  "Apply the I'th OP to ROOT (a private copy) in place."
  (let* ((field (format "ops/%d" i))
         (path (alist-get 'path op))
         (verbs (cl-remove-if-not (lambda (k) (assq k op)) '(set insert remove animate)))
         (verb (car verbs))
         (value (pcase verb
                  ('animate (let ((a (alist-get 'animate op)))
                              (unless (and (neomoon-stage--obj-p a) (assq 'to a))
                                (neomoon-stage--refuse "animate needs to" (concat field "/animate")))
                              (alist-get 'to a)))
                  (_ (alist-get verb op))))
         (segs (and (stringp path) (string-prefix-p "/" path) (split-string (substring path 1) "/"))))
    (unless (= 1 (length verbs))
      (neomoon-stage--refuse "one of set, insert, remove, animate" field))
    (unless (and segs (<= (length segs) 4) (cl-notany #'string-empty-p segs))
      (neomoon-stage--refuse "bad path" (concat field "/path")))
    (let* ((at (lambda (n) (concat "/" (string-join (take n segs) "/"))))
           (hit (or (neomoon-stage--find root (nth 0 segs)) (neomoon-stage--refuse "no such node" (funcall at 1))))
           (node (car hit)) (key (and (nth 1 segs) (intern (nth 1 segs)))))
      (pcase (length segs)
        (1 (pcase verb
             ((or 'set 'animate)
              (unless (neomoon-stage--obj-p value) (neomoon-stage--refuse "not an object" field))
              (neomoon-stage--replace node (copy-tree value)))
             ('remove (let ((cell (or (cdr hit) (neomoon-stage--refuse "the root stays" (funcall at 1)))))
                        (setcdr cell (delq node (cdr cell)))))
             (_ (neomoon-stage--refuse "insert needs a list path" (funcall at 1)))))
        (2 (pcase verb
             ('remove (neomoon-stage--drop node key))
             ('insert (neomoon-stage--refuse "insert needs a list path" (funcall at 2)))
             (_ (neomoon-stage--put node key (copy-tree value)))))
        (_ (let* ((cell (assq key node))
                  (_ (unless (and cell (listp (cdr cell))) (neomoon-stage--refuse "no such list" (funcall at 2))))
                  (item-id (nth 2 segs))
                  (item (unless (equal item-id "-")
                          (or (cl-find-if (lambda (x) (and (neomoon-stage--obj-p x) (equal (alist-get 'id x) item-id)))
                                          (cdr cell))
                              (neomoon-stage--refuse "no such item" (funcall at 3))))))
             (if (= (length segs) 3)
                 (pcase verb
                   ('insert (let ((new (copy-tree value)))
                              (setcdr cell (if item
                                               (let ((pos (cl-position item (cdr cell))))
                                                 (append (take pos (cdr cell)) (list new) (nthcdr pos (cdr cell))))
                                             (append (cdr cell) (list new))))))
                   ('remove (unless item (neomoon-stage--refuse "nothing to remove" (funcall at 3)))
                            (setcdr cell (delq item (cdr cell))))
                   (_ (unless item (neomoon-stage--refuse "use insert to append" (funcall at 3)))
                      (unless (neomoon-stage--obj-p value) (neomoon-stage--refuse "not an object" field))
                      (neomoon-stage--replace item (copy-tree value))))
               (unless item (neomoon-stage--refuse "no such item" (funcall at 3)))
               (let ((k (intern (nth 3 segs))))
                 (pcase verb
                   ('remove (neomoon-stage--drop item k))
                   ('insert (neomoon-stage--refuse "insert needs a list path" (funcall at 4)))
                   (_ (neomoon-stage--put item k (copy-tree value))))))))))))

(defun neomoon-stage-apply-ops (root ops)
  "A new tree: ROOT with OPS applied, all or none; ROOT is not changed."
  (unless (and (listp ops) ops) (neomoon-stage--refuse "ops: a non-empty list" "ops"))
  (when (> (length ops) neomoon-stage-max-ops) (neomoon-stage--refuse "too many ops" "ops" "max_ops"))
  (let ((copy (copy-tree root)))
    (cl-loop for op in ops for i from 0
             do (unless (neomoon-stage--obj-p op) (neomoon-stage--refuse "not an object" (format "ops/%d" i)))
             (neomoon-stage--apply copy op i))
    (neomoon-stage--check-tree copy)))

;;; The homund backend

(defcustom neomoon-stage-backend 'local
  "Where the scenes are kept: `homund' (`homund stage', which this store subscribes
to) or `local' (this file's own store, the fallback kept for one release)."
  :type '(choice (const local) (const homund))
  :group 'neomoon-layout)

(defvar neomoon-stage--subscription nil "The `homund stage subscribe' process.")

(defun neomoon-stage--homund-p ()
  (and (eq neomoon-stage-backend 'homund) (executable-find "homund") t))

(defun neomoon-stage--homund (stdin &rest args)
  "Run `homund stage' ARGS with STDIN as JSON text; the reply as an alist.
A refusal ({error, field, limit}, exit 1) signals `neomoon-stage-refused'."
  (with-temp-buffer
    (let* ((coding-system-for-write 'utf-8) (coding-system-for-read 'utf-8)
           (process-environment (append (list (concat "NEOMOON_STAGE=" (directory-file-name neomoon-stage-dir))
                                              (concat "HOMUN_STAGE=" (directory-file-name neomoon-stage-dir)))
                                        process-environment))
           (result (neomoon-proc-sync "homund" (cons "stage" args) stdin))
           (status (car result))
           (reply (neomoon-stage-parse (if (string-empty-p (cdr result)) "{}" (cdr result)))))
      (if (eql status 0) reply
        (neomoon-stage--refuse (or (alist-get 'error reply) "homund stage failed")
                             (alist-get 'field reply) (alist-get 'limit reply))))))

(defun neomoon-stage--sync (&optional id)
  "Make `neomoon-stage-scenes' match the files of `neomoon-stage-dir' (only ID when
given).
A scene that is gone loses its buffer; one that changed is drawn again."
  (let ((seen (make-hash-table :test #'equal)))
    (dolist (file (if id (list (neomoon-stage--file id))
                    (and (file-directory-p neomoon-stage-dir) (directory-files neomoon-stage-dir t "\\.json\\'"))))
      (when-let* ((s (neomoon-stage--read file)))
        (puthash (neomoon-stage-scene-id s) t seen)
        (let ((old (gethash (neomoon-stage-scene-id s) neomoon-stage-scenes)))
          (unless (and old (eql (neomoon-stage-scene-version old) (neomoon-stage-scene-version s)))
            (when old (setf (neomoon-stage-scene-recent s) (neomoon-stage-scene-recent old)))
            (puthash (neomoon-stage-scene-id s) s neomoon-stage-scenes)
            (when (get-buffer (neomoon-stage-buffer-name (neomoon-stage-scene-id s)))
              (neomoon-stage-render s))))))
    (dolist (gone (cl-remove-if (lambda (k) (or (gethash k seen) (and id (not (equal k id)))))
                                (hash-table-keys neomoon-stage-scenes)))
      (remhash gone neomoon-stage-scenes)
      (when-let* ((b (get-buffer (neomoon-stage-buffer-name gone)))) (neomoon-stage--forget b)))))

(defun neomoon-stage--event (_proc output)
  "Filter of the subscription: each envelope line of OUTPUT is a scene that
changed."
  (dolist (line (split-string output "\n" t))
    (when-let* ((e (ignore-errors (neomoon-stage-parse line)))
                (body (alist-get 'body e)))
      (with-demoted-errors "neomoon-stage: %S" (neomoon-stage--sync (alist-get 'id body))))))

(defun neomoon-stage-subscribe ()
  "Follow `homund stage subscribe': the store mirrors every change made anywhere."
  (interactive)
  (when (and (neomoon-stage--homund-p) (not (process-live-p neomoon-stage--subscription)))
    (let ((process-environment (append (list (concat "NEOMOON_STAGE=" (directory-file-name neomoon-stage-dir))
                                             (concat "HOMUN_STAGE=" (directory-file-name neomoon-stage-dir)))
                                       process-environment)))
      (setq neomoon-stage--subscription
            (make-process :name "neomoon-stage" :command '("homund" "stage" "subscribe")
                          :connection-type 'pipe :noquery t :filter #'neomoon-stage--event
                          :stderr (get-buffer-create " *neomoon-stage-err*"))))))

;;; Persistence

(defun neomoon-stage--file (id &optional closed)
  (expand-file-name (concat id ".json") (if closed (expand-file-name "closed" neomoon-stage-dir) neomoon-stage-dir)))

(defun neomoon-stage--alist (s)
  `((id . ,(neomoon-stage-scene-id s)) (owner_role . ,(neomoon-stage-scene-owner s))
    (session . ,(neomoon-stage-scene-session s)) (title . ,(neomoon-stage-scene-title s))
    (lifetime . ,(neomoon-stage-scene-lifetime s)) (stale_ms . ,(neomoon-stage-scene-stale-ms s))
    (version . ,(neomoon-stage-scene-version s)) (used . ,(neomoon-stage-scene-used s))
    (root . ,(neomoon-stage-scene-root s)) (patches . ,(vconcat (neomoon-stage-scene-patches s)))))

(defun neomoon-stage--write (s &optional closed)
  (let ((file (neomoon-stage--file (neomoon-stage-scene-id s) closed)))
    (make-directory (file-name-directory file) t)
    (neomoon-data-write-atomic file (neomoon-stage-encode (neomoon-stage--alist s)) t)))

(defun neomoon-stage--read (file)
  "The scene stored in FILE, or nil."
  (when-let* ((a (ignore-errors
                   (neomoon-stage-parse (with-temp-buffer (insert-file-contents file) (buffer-string))))))
    (neomoon-stage-scene--make
     :id (alist-get 'id a) :owner (alist-get 'owner_role a) :session (alist-get 'session a)
     :title (alist-get 'title a) :lifetime (alist-get 'lifetime a)
     :stale-ms (alist-get 'stale_ms a) :version (alist-get 'version a)
     :used (or (alist-get 'used a) 0.0) :root (alist-get 'root a)
     :patches (alist-get 'patches a))))

(defun neomoon-stage-load ()
  "Read every open scene of `neomoon-stage-dir' into `neomoon-stage-scenes'."
  (clrhash neomoon-stage-scenes)
  (dolist (file (and (file-directory-p neomoon-stage-dir)
                     (directory-files neomoon-stage-dir t "\\.json\\'")))
    (when-let* ((s (neomoon-stage--read file)))
      (puthash (neomoon-stage-scene-id s) s neomoon-stage-scenes)))
  (neomoon-stage-subscribe))

;;; The calls

(defun neomoon-stage--lru ()
  (sort (hash-table-values neomoon-stage-scenes)
        (lambda (a b) (< (neomoon-stage-scene-used a) (neomoon-stage-scene-used b)))))

(defun neomoon-stage--make-room (id new-lifetime)
  "Make room for a new scene ID of NEW-LIFETIME.
Turn and ephemeral scenes share `neomoon-stage-max-tabs' slots, the least
recently used closed first.  Pinned and system scenes are never closed: past
`neomoon-stage-max-pinned' the new one is refused, naming the least recently
used ones to unpin."
  (unless (gethash id neomoon-stage-scenes)
    (let* ((all (neomoon-stage--lru))
           (short (member new-lifetime '("turn" "ephemeral")))
           (mine (seq-filter (lambda (s) (eq (and (member (neomoon-stage-scene-lifetime s) '("turn" "ephemeral")) t)
                                             (and short t)))
                             all)))
      (if short
          (when (>= (length mine) neomoon-stage-max-tabs)
            (neomoon-stage--close (car mine)))
        (when (>= (length mine) neomoon-stage-max-pinned)
          (neomoon-stage--refuse (format "too many pinned scenes (%d): unpin %s" neomoon-stage-max-pinned
                                       (string-join (mapcar #'neomoon-stage-scene-id (seq-take mine 3)) ", "))
                               "id" "max_pinned"))))))

(defvar neomoon-stage-closed-hook nil "Run with the scene after `neomoon-stage-close' removed it, last state intact.")
(defvar neomoon-stage-shown-hook nil "Run with the scene after `neomoon-stage-show' stored it.")

(defun neomoon-stage-show (caller id title root &optional lifetime stale-ms session)
  "Create or replace the scene ID for CALLER; return its version."
  (unless (and (stringp id) (string-match-p "\\`[a-z0-9][a-z0-9_-]\\{0,63\\}\\'" id))
    (neomoon-stage--refuse "id: [a-z0-9][a-z0-9_-]*, at most 64" "id"))
  (let ((lifetime (or lifetime "turn")) (old (gethash id neomoon-stage-scenes)))
    (unless (member lifetime neomoon-stage-lifetimes) (neomoon-stage--refuse "unknown lifetime" "lifetime"))
    (when old (neomoon-stage--may caller old))
    (condition-case e (neomoon-stage--check-tree root)
      (neomoon-stage-invalid (signal (car e) (cons (concat "root" (cadr e)) (cddr e)))))
    (if (neomoon-stage--homund-p)
        (let ((v (alist-get 'version (neomoon-stage--homund (neomoon-stage-encode root) "store" caller id
                                                          (or title "") lifetime))))
          (neomoon-stage--sync)
          (let ((s (neomoon-stage-scene id)))
            (setf (neomoon-stage-scene-session s) session (neomoon-stage-scene-stale-ms s) stale-ms)
            (neomoon-stage-render s)
            (run-hook-with-args 'neomoon-stage-shown-hook s))
          v)
    (neomoon-stage--make-room id lifetime)
    (let ((s (neomoon-stage-scene--make
              :id id :owner (if old (neomoon-stage-scene-owner old) caller) :session session :title title
              :lifetime lifetime :stale-ms stale-ms :root root :used (float-time)
              :version (1+ (if old (neomoon-stage-scene-version old) 0))
              :patches (and old (neomoon-stage-scene-patches old)))))
      (neomoon-stage--log s `((show . t) (root . ,root) (version . ,(neomoon-stage-scene-version s))))
      (puthash id s neomoon-stage-scenes)
      (neomoon-stage--write s)
      (neomoon-stage-render s)
      (run-hook-with-args 'neomoon-stage-shown-hook s)
      (neomoon-stage-scene-version s)))))

;; An entry with a `root' is the state after it; the oldest entry always has one, so the log
;; can be scrubbed: an entry dropped off the front is folded into its successor's root.
(defun neomoon-stage--log (s entry)
  (let ((log (append (neomoon-stage-scene-patches s)
                     (list (append entry `((version . ,(1+ (neomoon-stage-scene-version s))) (ts . ,(float-time))))))))
    (while (> (length log) neomoon-stage-max-log)
      (let ((old (pop log)) (next (car log)))
        (when (and (alist-get 'root old) (not (alist-get 'root next)) (alist-get 'ops next))
          (setcar log (append next `((root . ,(ignore-errors
                                                 (neomoon-stage-apply-ops (alist-get 'root old) (alist-get 'ops next))))))))))
    (setf (neomoon-stage-scene-patches s) log)))

(defun neomoon-stage-root-at (s version)
  "The root of the scene S as it was after VERSION, or nil when the log no longer
reaches it."
  (let ((log (neomoon-stage-scene-patches s)) root)
    (while (and log (<= (alist-get 'version (car log)) version))
      (let ((e (pop log)))
        (cond ((alist-get 'root e) (setq root (alist-get 'root e)))
              ((and root (alist-get 'ops e)) (setq root (neomoon-stage-apply-ops root (alist-get 'ops e)))))))
    root))

(defun neomoon-stage-log-versions (s)
  "The versions the log of the scene S can show, oldest first."
  (cl-loop for e in (neomoon-stage-scene-patches s)
           when (or (alist-get 'root e) (alist-get 'ops e)) collect (alist-get 'version e)))

(cl-defun neomoon-stage-patch (caller id ops &optional if-version)
  "Apply OPS to the scene ID for CALLER, all or none; return the new version."
  (let* ((s (neomoon-stage-scene id)) (now (float-time)))
    (neomoon-stage--may caller s)
    (when (and if-version (/= if-version (neomoon-stage-scene-version s)))
      (neomoon-stage--refuse (format "stale: version is %d" (neomoon-stage-scene-version s)) "if_version"))
    (let ((recent (cl-remove-if (lambda (t0) (> (- now t0) 1.0)) (neomoon-stage-scene-recent s))))
      (when (>= (length recent) neomoon-stage-max-rate)
        (neomoon-stage--refuse "too many patches" "ops" "patch_rate"))
      (let ((root (neomoon-stage-apply-ops (neomoon-stage-scene-root s) ops)))
        (when (neomoon-stage--homund-p)
          (let ((before (neomoon-stage-scene-root s)) (recent (cons now recent)))
            (neomoon-stage--homund (neomoon-stage-encode ops) "patch" caller id
                                 "if_version" (number-to-string (neomoon-stage-scene-version s)))
            (neomoon-stage--sync id)
            (setf (neomoon-stage-scene-recent (neomoon-stage-scene id)) recent)
            (neomoon-apps-run 'stage-anim-start id before ops)
            (neomoon-stage-render (neomoon-stage-scene id))
            (cl-return-from neomoon-stage-patch (neomoon-stage-scene-version (neomoon-stage-scene id)))))
        (neomoon-stage--log s `((ops . ,ops)))
        (neomoon-apps-run 'stage-anim-start id (neomoon-stage-scene-root s) ops)
        (setf (neomoon-stage-scene-root s) root
              (neomoon-stage-scene-recent s) (cons now recent)
              (neomoon-stage-scene-used s) now)
        (cl-incf (neomoon-stage-scene-version s))
        (neomoon-stage--write s)
        (neomoon-stage-render s)
        (neomoon-stage-scene-version s)))))

(defun neomoon-stage--close (s)
  (when (neomoon-stage--homund-p)
    (neomoon-stage--homund nil "close" "cal" (neomoon-stage-scene-id s)))
  (remhash (neomoon-stage-scene-id s) neomoon-stage-scenes)
  (neomoon-stage--write s t)
  (ignore-errors (delete-file (neomoon-stage--file (neomoon-stage-scene-id s))))
  (when-let* ((b (get-buffer (neomoon-stage-buffer-name (neomoon-stage-scene-id s)))))
    (neomoon-stage--forget b))
  (run-hook-with-args 'neomoon-stage-closed-hook s))

(defun neomoon-stage-close (caller id)
  "Close the scene ID for CALLER: its last state goes to closed/<id>.json."
  (let ((s (neomoon-stage-scene id)))
    (neomoon-stage--may caller s)
    (neomoon-stage--close s)
    id))

(defun neomoon-stage-pin (caller id &optional off)
  "Pin the scene ID (unpin with OFF, back to a turn scene); the owner or the user."
  (let ((s (neomoon-stage-scene id)))
    (neomoon-stage--may caller s)
    (setf (neomoon-stage-scene-lifetime s) (if off "turn" "pinned"))
    (if (neomoon-stage--homund-p)
        (apply #'neomoon-stage--homund nil "pin" "cal" id (and off '("off")))
      (neomoon-stage--write s))
    (neomoon-stage-scene-lifetime s)))

(defun neomoon-stage-list ()
  "The open scenes, most recently used first, as a list of alists."
  (mapcar (lambda (s)
            `((id . ,(neomoon-stage-scene-id s)) (title . ,(neomoon-stage-scene-title s))
              (owner_role . ,(neomoon-stage-scene-owner s)) (lifetime . ,(neomoon-stage-scene-lifetime s))
              (version . ,(neomoon-stage-scene-version s))
              (shown . ,(if (get-buffer-window (neomoon-stage-buffer-name (neomoon-stage-scene-id s)) t) t :false))))
          (reverse (neomoon-stage--lru))))

(defun neomoon-stage--topics (node)
  (cl-loop for (k . v) in node
           append (cond ((and (eq k 'buffer) (equal (alist-get 'type node) "buffer") (stringp v))
                         (list (concat "buffer:" v)))
                        ((and (neomoon-stage--obj-p v) (eq (caar v) 'bind) (stringp (cdar v))) (list (cdar v)))
                        ((and (consp v) (neomoon-stage--obj-p (car v)))
                         (cl-loop for c in v when (neomoon-stage--obj-p c) append (neomoon-stage--topics c))))
           into out
           finally return (progn (ignore k) (delete-dups out))))

(defun neomoon-stage-get (id)
  "The scene ID as an alist: spec, bound values, its text render, size and last
render time."
  (let* ((s (neomoon-stage-scene id)) (text (neomoon-stage-text (neomoon-stage-scene-root s)))
         (buf (get-buffer (neomoon-stage-buffer-name id))) (win (and buf (get-buffer-window buf t))))
    `((id . ,id) (title . ,(neomoon-stage-scene-title s)) (owner_role . ,(neomoon-stage-scene-owner s))
      (lifetime . ,(neomoon-stage-scene-lifetime s)) (version . ,(neomoon-stage-scene-version s))
      (root . ,(neomoon-stage-scene-root s))
      (bound . ,(or (mapcar (lambda (topic) (cons (intern topic) (neomoon-stage-binding topic)))
                            (neomoon-stage--topics (neomoon-stage-scene-root s)))
                    :json-empty))
      (events . []) (patches . ,(length (neomoon-stage-scene-patches s)))
      (render_ms . ,(neomoon-stage-scene-render-ms s))
      (text . ,text)
      (size . ((lines . ,(length (split-string text "\n")))
               (pixels . ,(and win (vector (window-body-width win t) (window-body-height win t)))))))))

;;; The buffers

(defun neomoon-stage-buffer-name (id) (format "*stage %s*" id))

(defvar-local neomoon-stage--id nil "The scene this buffer shows.")
(defvar-local neomoon-stage--callout nil "The focus note shown in the header line.")
(defvar-local neomoon-stage--scrub nil "The version of the patch log this buffer shows, nil for the live scene.")

(define-derived-mode neomoon-stage-mode special-mode "Stage"
  "A Stage scene.  k closes it, p pins or unpins it (as the user)."
  (setq-local cursor-type nil truncate-lines t)
  (when (fboundp 'claude-header) (claude-header "" "k close | p pin | [ ] scrub"))
  (setq header-line-format nil)
  (add-hook 'kill-buffer-hook #'neomoon-stage--hand-off nil t)
  (setq-local revert-buffer-function #'neomoon-stage--revert)
  (setq-local neomoon-label-state
        '(:eval (let ((s (gethash neomoon-stage--id neomoon-stage-scenes)))
                  (concat (if (and s (neomoon-stage-scene-title s)) (concat " · " (neomoon-stage-scene-title s)) "")
                          (if (and s (equal (neomoon-stage-scene-lifetime s) "pinned")) "  [pinned]" "")
                          (if neomoon-stage--scrub (format "  [v%d; ] for newer]" neomoon-stage--scrub) "")
                          (if neomoon-stage--callout (concat "  ▸ " neomoon-stage--callout) ""))))))

(define-key neomoon-stage-mode-map "k" #'neomoon-stage-close-this)
(define-key neomoon-stage-mode-map "p" #'neomoon-stage-pin-this)
(define-key neomoon-stage-mode-map "?" #'neomoon-menu-stage)
(define-key neomoon-stage-mode-map "[" #'neomoon-stage-scrub-back)
(define-key neomoon-stage-mode-map "]" #'neomoon-stage-scrub-forward)

(defun neomoon-stage--revert (&rest _)
  "Redraw this buffer's scene (g); a scene that is gone leaves the buffer as is."
  (when-let* ((s (and neomoon-stage--id (gethash neomoon-stage--id neomoon-stage-scenes))))
    (neomoon-stage-render s)))

(defun neomoon-stage-scrub (delta)
  "Show the scene of this buffer DELTA patches back (negative) or forward in its
log.
Going past the newest patch shows the live scene again."
  (let* ((s (neomoon-stage-scene neomoon-stage--id)) (vs (neomoon-stage-log-versions s))
         (cur (or neomoon-stage--scrub (neomoon-stage-scene-version s)))
         (i (or (cl-position cur vs :test #'>=  :from-end t) (1- (length vs))))
         (j (+ i delta)))
    (setq neomoon-stage--scrub (and (< j (1- (length vs))) (nth (max j 0) vs)))
    (neomoon-stage-render s)
    neomoon-stage--scrub))

(defun neomoon-stage-scrub-back () "Step back through the patch log." (interactive) (neomoon-stage-scrub -1))
(defun neomoon-stage-scrub-forward () "Step forward through the patch log." (interactive) (neomoon-stage-scrub 1))

(defun neomoon-stage-close-this ()
  "Close the scene of this buffer."
  (interactive)
  (neomoon-stage-close "cal" neomoon-stage--id))

(defun neomoon-stage-pin-this ()
  "Pin the scene of this buffer, or unpin a pinned one."
  (interactive)
  (let ((s (neomoon-stage-scene neomoon-stage--id)))
    (neomoon-stage-pin "cal" neomoon-stage--id (equal (neomoon-stage-scene-lifetime s) "pinned"))
    (force-mode-line-update)))

(defun neomoon-stage--line-col (pos)
  "POS as (LINE . COLUMN)."
  (save-excursion (goto-char pos) (cons (line-number-at-pos) (current-column))))

(defun neomoon-stage--pos (place)
  "The position of PLACE (LINE . COLUMN), clamped to the buffer."
  (save-excursion
    (goto-char (point-min))
    (forward-line (1- (car place)))
    (move-to-column (cdr place))
    (point)))

(defmacro neomoon-stage--keeping-view (&rest body)
  "Run BODY, which redraws the buffer, then put point and each window's start and
point back on the same line and column (a scene redraws to the same layout, so
that is the same place); the first draw leaves point at the top."
  (declare (indent 0))
  `(let ((places (mapcar (lambda (w)
                           (list w (neomoon-stage--line-col (window-start w))
                                 (neomoon-stage--line-col (window-point w))
                                 (window-vscroll w t)))
                         (get-buffer-window-list nil nil t)))
         (here (and (> (buffer-size) 0) (neomoon-stage--line-col (point)))))
     ,@body
     (goto-char (if here (neomoon-stage--pos here) (point-min)))
     (pcase-dolist (`(,w ,start ,pt ,vscroll) places)
       (when (window-live-p w)
         (set-window-start w (neomoon-stage--pos start) t)
         (set-window-vscroll w vscroll t) ; a redraw must not drop the pixel scroll
         (set-window-point w (neomoon-stage--pos pt))))))

(defvar neomoon-stage-render-functions nil
  "Abnormal hook run in a scene's buffer after it is drawn, with the scene, at the
end of the text.")

(defun neomoon-stage--has-part-p (node)
  (or (neomoon-stage--part (alist-get 'type node))
      (cl-some #'neomoon-stage--has-part-p (alist-get 'children node))))

(defun neomoon-stage-render (s)
  "Draw the scene S into its buffer; record how long it took.
A column of text nodes goes through the render core (`neomoon-view-draw'):
only its changed children are redrawn, so a widget under the mouse survives a
redraw.
Any other root is drawn afresh."
  (let ((started (float-time))
        (buf (get-buffer-create (neomoon-stage-buffer-name (neomoon-stage-scene-id s)))))
    (with-current-buffer buf
      (unless (derived-mode-p 'neomoon-stage-mode) (neomoon-stage-mode))
      (setq neomoon-stage--id (neomoon-stage-scene-id s))
      (let* ((inhibit-read-only t)
             (width (if-let* ((w (get-buffer-window buf t))) (- (window-body-width w t) 8) 600))
             (env (neomoon-stage-env))
             (root (if-let* ((v neomoon-stage--scrub) (r (neomoon-stage-root-at s v))) r
                     (or (neomoon-apps-first 'stage-anim-view (neomoon-stage-scene-id s) (neomoon-stage-scene-root s))
                         (neomoon-stage-scene-root s)))))
        (if (and (equal (alist-get 'type root) "col") (neomoon-stage--text-only-p root)
                 ;; kit parts redraw their own lines on the clock (neomoon-stage-kit-adopt)
                 (not (neomoon-stage--has-part-p root)))
            (neomoon-view-draw
             (cl-loop for c in (alist-get 'children root) for i from 0
                      collect (list (or (alist-get 'id c) i) (cons c (neomoon-stage-text c env)) c))
             (lambda (c) (neomoon-stage-insert c width env)))
          (neomoon-view-reset)
          (neomoon-stage--keeping-view (erase-buffer) (neomoon-stage-insert root width env)))
        (neomoon-stage-surfaces-sweep)
        (save-excursion (goto-char (point-max)) (run-hook-with-args 'neomoon-stage-render-functions s))))
    (setf (neomoon-stage-scene-render-ms s) (round (* 1000 (- (float-time) started))))
    buf))

(defun neomoon-stage-display (id)
  "Show the scene ID in the side window without selecting it; return the window.
A layout frame whose stage window was closed gets a new one split off its
largest window; the other windows stay as they are."
  (let ((buf (or (get-buffer (neomoon-stage-buffer-name id)) (neomoon-stage-render (neomoon-stage-scene id)))))
    (or (get-buffer-window buf t)
        (and (not noninteractive)
             (or (neomoon-stage--new-window buf) (neomoon-layout-place buf))))))

(defun neomoon-stage--new-window (buffer)
  "When the selected frame has the layout but no stage window, show BUFFER in a
stage window split off the largest window; return it, else nil."
  (when (and (neomoon-layout--windows) (not neomoon-layout-phone)
             (not (neomoon-layout-window 'stage)))
    (let ((window (split-window (get-largest-window) nil 'right)))
      (set-window-parameter window 'neomoon-region 'stage)
      (neomoon-layout-show buffer window))))

(defun neomoon-stage--hand-off ()
  "On a stage buffer's kill, its region windows show another tab."
  (when-let* ((buffer (current-buffer))
              (windows (seq-filter (lambda (w) (window-parameter w 'neomoon-region))
                                   (get-buffer-window-list buffer nil t)))
              (other (seq-find (lambda (b) (and (buffer-live-p b) (not (eq b buffer))))
                               (append (ignore-errors (list (neomoon-stage--default-tool)))
                                       (neomoon-stage-pinned-buffers) (neomoon-stage-tab-buffers)
                                       (ignore-errors (list (neomoon-stage-default-buffer)))))))
    (dolist (w windows) (neomoon-layout-show other w))))

(defun neomoon-stage-focus (id &optional node note)
  "Bring the scene ID forward; point at NODE with the callout NOTE."
  (let ((s (neomoon-stage-scene id)))
    (when (and node (not (neomoon-stage--find (neomoon-stage-scene-root s) node)))
      (neomoon-stage--refuse "no such node" "node"))
    (setf (neomoon-stage-scene-used s) (float-time))
    (with-current-buffer (neomoon-stage-render s)
      (setq neomoon-stage--callout (and (or node note) (string-join (delq nil (list node note)) ": "))))
    (let ((w (neomoon-stage-display id)))
      (when w (force-mode-line-update t))
      (and w t))))

;;; The stage region's tabs

;; The tabs of the stage region list the pinned tool tabs (`neomoon-stage-tools'), then
;; the open scenes, then the pages that set `neomoon-stage-tab' to their label (the pairing code,
;; the agent view, the idle scene).  `neomoon-dock.el' draws them as buttons in the dock
;; window above the stage.
(defvar-local neomoon-stage-tab nil
  "In a page that is not a scene: the label under which it is a tab of the stage
region.")

(defcustom neomoon-stage-tools '(work agenda tree questions live todos)
  "The tool tabs the stage region always shows, in this
order (`neomoon-stage-tool-specs').
The tabs before `todos' come ahead of the scenes and pages; `todos' and any tool
after it come last, so the Stage is what the region shows."
  :type '(set (const activity) (const work) (const agenda) (const tree) (const todos) (const questions) (const live))
  :group 'neomoon-layout)

(declare-function neomoon-activity-buffer-get "neomoon-activity")

(defun neomoon-stage--empty-page (name why)
  "The read-only page NAME saying only \"nothing here: WHY\"."
  (with-current-buffer (get-buffer-create name)
    (let ((inhibit-read-only t))
      (erase-buffer)
      (insert (propertize (concat "nothing here: " why "\n") 'face 'shadow)))
    (special-mode)
    (current-buffer)))

(defconst neomoon-stage--core-tool-specs
  `((activity "activity"
              ,(lambda () (get-buffer "*homun: activity*"))
              ,(lambda () (require 'neomoon-activity) (neomoon-activity-buffer-get)))
    (work "work"
          ,(lambda () (get-buffer "*stage work*"))
          ,(lambda () (require 'neomoon-work) (neomoon-work-page))))
  "The tool tabs of core: (NAME LABEL PEEK OPEN).
PEEK returns the live buffer or nil; OPEN makes it.")

(defun neomoon-stage-tool-specs ()
  "Core's tool tabs, then the ones apps declare at `stage-tools'.
Those are the agenda, todos, questions and Tree."
  (append neomoon-stage--core-tool-specs (neomoon-apps-data 'stage-tools)))

(defun neomoon-stage-pinned-buffers ()
  "The live buffers of the tool tabs."
  (delq nil (mapcar (lambda (n) (when-let* ((spec (assq n (neomoon-stage-tool-specs)))) (funcall (nth 2 spec))))
                    neomoon-stage-tools)))

(defun neomoon-stage-label-of (buffer)
  "The tab label of BUFFER: a page's `neomoon-stage-tab', a scene's title or id."
  (or (buffer-local-value 'neomoon-stage-tab buffer)
      (when-let* ((id (buffer-local-value 'neomoon-stage--id buffer)))
        (or (and (gethash id neomoon-stage-scenes) (neomoon-stage-scene-title (gethash id neomoon-stage-scenes)))
            id))
      (buffer-name buffer)))

(defun neomoon-stage-tab-buffers ()
  "The tabs of the stage region after the tools: the open scenes, then the pages,
by label."
  (let ((pinned (neomoon-stage-pinned-buffers)))
    (append (delq nil (mapcar (lambda (s) (get-buffer (neomoon-stage-buffer-name (alist-get 'id s))))
                              (reverse (neomoon-stage-list))))
            (sort (seq-filter (lambda (b) (and (buffer-local-value 'neomoon-stage-tab b) (not (memq b pinned))))
                              (buffer-list))
                  (lambda (a b) (string< (neomoon-stage-label-of a) (neomoon-stage-label-of b)))))))

(defun neomoon-stage--resume ()
  "Draw and return the buffer of the scene shown last (its `used' is saved with
it).
A scene never shown comes after one that was: then the newest that is not
ephemeral."
  (when-let* ((scenes (reverse (neomoon-stage--lru)))
              (s (if (> (neomoon-stage-scene-used (car scenes)) 0)
                     (car scenes)
                   (or (cl-find-if-not (lambda (s) (equal (neomoon-stage-scene-lifetime s) "ephemeral"))
                                       scenes)
                       (car scenes)))))
    (neomoon-stage-render s)))

(defcustom neomoon-stage-default 'work
  "The tool tab the stage region opens on, and falls back to when its last other
tab closes: a name of `neomoon-stage-tools', or nil for the most recent scene."
  :type '(choice (const :tag "Activity feed" activity) (const :tag "Work page" work)
                 (const :tag "Agenda" agenda) (const :tag "Tree" tree)
                 (const :tag "Last scene" nil))
  :group 'neomoon-layout)

(defun neomoon-stage--default-tool ()
  "The live buffer of the tool tab `neomoon-stage-default' names, made when absent;
nil when it is not one of `neomoon-stage-tools'."
  (when-let* (((memq neomoon-stage-default neomoon-stage-tools))
              (spec (assq neomoon-stage-default (neomoon-stage-tool-specs))))
    (funcall (nth 3 spec))))

(defun neomoon-stage-default-buffer ()
  "The buffer the stage region shows when nothing else asks for it.
The tool tab `neomoon-stage-default' names, else the Work page when
`neomoon-stage-tools' has it, else the most recently used scene (drawn again
after a restart), else a read-only one-line placeholder."
  (or (neomoon-stage--default-tool)
      (and (memq 'work neomoon-stage-tools) (progn (require 'neomoon-work) (neomoon-work-page)))
      (car (neomoon-stage-tab-buffers))
      (neomoon-stage--resume)
      (neomoon-layout--placeholder)))

(defun neomoon-stage--forget (buffer)
  "Kill BUFFER, a tab of the stage region; its windows show another tab first."
  (let ((others (delq buffer (delq nil (cons (neomoon-stage--default-tool)
                                             (append (neomoon-stage-pinned-buffers) (neomoon-stage-tab-buffers)))))))
    (dolist (w (get-buffer-window-list buffer nil t))
      (if others (neomoon-layout-show (car others) w) (neomoon-layout-close w)))
    (kill-buffer buffer)
    (force-mode-line-update t)))

(defun neomoon-stage--tab-show (buffer)
  "Show BUFFER in the stage region's window (the selected one where it has none)."
  (neomoon-layout-show buffer (or (neomoon-layout-window 'stage) (selected-window)))
  (require 'neomoon-dock)
  (neomoon-dock-refresh)
  (force-mode-line-update t))

(declare-function neomoon-dock-next "neomoon-dock")
(declare-function neomoon-dock-refresh "neomoon-dock")

(defun neomoon-stage-tab-next (&optional prev)
  "Show the next view of the stage's dock (PREV: the previous one)."
  (interactive)
  (require 'neomoon-dock)
  (neomoon-dock-next prev))

(defun neomoon-stage-tab-prev ()
  "Show the previous view of the stage's dock."
  (interactive)
  (neomoon-stage-tab-next t))

(declare-function evil-global-set-key "evil-core")
(with-eval-after-load 'evil
  (evil-global-set-key 'normal (kbd "g t") #'neomoon-stage-tab-next)
  (evil-global-set-key 'normal (kbd "g T") #'neomoon-stage-tab-prev))

(neomoon-stage-load)

(declare-function neomoon-work-page "neomoon-work")
(defun neomoon-stage--wipe (buffer)
  "Forget what BUFFER drew, so the next render is from scratch."
  (when buffer
    (with-current-buffer buffer (let ((inhibit-read-only t)) (neomoon-view-reset) (erase-buffer)))))

(defun neomoon-stage-reset ()
  "Erase and draw again every stage tab buffer, making the ones that are gone.
The layout and the windows stay as they are.  Answers (DRAWN FAILED): the
buffer names drawn and, for each that failed, (NAME ERROR)."
  (let (done failed)
    (dolist (id (hash-table-keys neomoon-stage-scenes))
      (condition-case e
          (progn (neomoon-stage--wipe (get-buffer (neomoon-stage-buffer-name id)))
                 (neomoon-stage-render (neomoon-stage-scene id))
                 (push (neomoon-stage-buffer-name id) done))
        (error (push (list id (error-message-string e)) failed))))
    (dolist (spec (neomoon-stage-tool-specs))
      (when (memq (car spec) '(work tree live))
        (condition-case e
            (progn (neomoon-stage--wipe (funcall (nth 2 spec)))
                   (push (buffer-name (funcall (nth 3 spec))) done))
          (error (push (list (nth 1 spec) (error-message-string e)) failed)))))
    (list (nreverse done) (nreverse failed))))

(provide 'neomoon-stage-store)
;;; neomoon-stage-store.el ends here
