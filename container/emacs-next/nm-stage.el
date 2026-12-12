;;; nm-stage.el --- Scenes agents show: model, validator, store, patches, view -*- lexical-binding: t -*-

;; A scene is data (P2: built on the fly): a tree of nodes as decoded JSON,
;; each an alist with a `type' and an optional string `id'.  The types are
;; col and row (children), text and md (text), table (rows), stepper
;; (steps), widget (kind button, toggle, check, selector, chips or meter,
;; pressed by the user), meter, and the pictures of `widgetry-scene': bar,
;; ring, spark, pulse, gauge, arc, area, trail, heat, slots, bars.  A
;; value is a literal or {"bind": "topic.path"}, read from the published
;; topics (`nm-stage-publish', the document ui/topics).
;;
;; The scenes are the document ui/stage, a list of scene alists, most
;; recently used first, kept in a file (P1: UI state is state).  Every
;; change is refused whole or applied whole: a refusal signals
;; `nm-stage-refused' with (ERROR FIELD LIMIT), which the API answers as
;; {error, field, limit}.  Nothing is drawn before a change is accepted.
;; Patch paths are by id: /ID, /ID/FIELD, /ID/LIST/ITEM and
;; /ID/LIST/ITEM/FIELD, an item `-' appends.  Only the owner patches or
;; closes a scene; a role of `nm-stage-user-roles' may close any.
;;
;; The view `stage' (argument: a scene id) is drawn from the replica
;; only: a publish redraws just the nodes whose resolved value changed.
;; A picture node is its `widgetry-scene' text (label, blocks, amount),
;; complete without any effect (P8).  A press of a widget is an event, a
;; `say' op to `nm-stage-event-role', `[stage SCENE/NODE KIND VALUE]'.
;; The nine API entries are `nm-stage-api', for `nm-api' to register.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'nm-paths)
(require 'nm-sched)
(require 'nm-state)
(require 'nm-shim)
(require 'nm-transport)
(require 'nm-source)
(require 'nm-view)
(require 'nm-region)
(require 'nm-theme)
(require 'nm-md)
(require 'nm-op)
(require 'nm-proc)
(require 'nm-widget)
(require 'nm-api)
(require 'widgetry-scene nil t)

(declare-function widgetry-scene-parse "widgetry-scene")
(declare-function widgetry-scene-blocks "widgetry-scene")
(declare-function widgetry-scene-amount "widgetry-scene")
(declare-function widgetry-scene-node-label "widgetry-scene")

(define-error 'nm-stage-refused "Stage call refused")

(defconst nm-stage-lifetimes '("turn" "ephemeral" "pinned" "system"))
(defconst nm-stage-max-bytes (* 256 1024) "Largest scene, as JSON.")
(defconst nm-stage-max-nodes 2000)
(defconst nm-stage-max-ops 64 "Ops in one patch.")
(defconst nm-stage-max-rate 20 "Patches a second for one scene.")
(defconst nm-stage-max-tabs 6 "Open turn and ephemeral scenes; the least recently used goes first.")
(defconst nm-stage-max-pinned 48 "Open pinned and system scenes.")
(defconst nm-stage-max-topics 500)

(defconst nm-stage-types
  '(("col" . children) ("row" . children) ("text" . text) ("md" . text) ("table" . rows)
    ("stepper" . steps) ("widget" . kind) ("meter" . nil)
    ("bar") ("ring") ("spark") ("pulse") ("gauge") ("arc") ("area") ("trail") ("heat") ("slots") ("bars"))
  "Each node type with the field it needs, if any.")

(defconst nm-stage-widget-kinds '("button" "toggle" "check" "selector" "chips" "meter"))

(defcustom nm-stage-event-role "manager"
  "The role a press of a scene's widget is told to."
  :type 'string :group 'nm)
(defcustom nm-stage-user-roles '("user")
  "The callers that may close any scene."
  :type '(repeat string) :group 'nm)

(defvar nm-stage-time-function #'float-time "Gives the time, for the patch rate.")
(defvar nm-stage-closed-hook nil "Run with the scene after `nm-stage-close' removed it.")
(defvar nm-stage--rates (make-hash-table :test #'equal) "Scene id to the times of its last patches.")
(defvar nm-stage--events (make-hash-table :test #'equal) "Scene id to the events its widgets sent, newest first.")

(defun nm-stage--refuse (error field &optional limit)
  "Refuse the call: ERROR is the problem, FIELD the path, LIMIT the bound."
  (signal 'nm-stage-refused (list error field limit)))

(defun nm-stage-refusal (data)
  "The answer {error, field, limit?} for the DATA of `nm-stage-refused'."
  `((error . ,(nth 0 data)) (field . ,(nth 1 data)) ,@(and (nth 2 data) `((limit . ,(nth 2 data))))))

;;;; Data

(defun nm-stage--data (x field)
  "X as scene data: JSON text is decoded (FIELD names it in a refusal)."
  (if (not (stringp x)) x
    (condition-case nil (nm-shim--decode x) (error (nm-stage--refuse "not JSON" field)))))

(defun nm-stage--jsonable (x)
  "X ready for `json-encode': an alist is an object, any list an array."
  (cond ((eq x :false) :json-false)
        ((null x) x)
        ((and (consp x) (cl-every (lambda (e) (and (consp e) (car e) (symbolp (car e)))) x))
         (mapcar (lambda (e) (cons (car e) (nm-stage--jsonable (cdr e)))) x))
        ((listp x) (vconcat (mapcar #'nm-stage--jsonable x)))
        (t x)))

(defun nm-stage-encode (x) "X as JSON text." (json-encode (nm-stage--jsonable x)))

(defun nm-stage--obj-p (x) "Non-nil when X is an object." (and (consp x) (consp (car x)) (symbolp (caar x))))
(defun nm-stage--bind-p (v) "Non-nil when V is {bind: TOPIC}." (and (nm-stage--obj-p v) (eq (caar v) 'bind)))

;;;; Validation

(defun nm-stage--check-node (node path ids)
  "Refuse NODE at PATH unless it is a node of a known type.
IDS is a hash of the ids seen.  The count of nodes under it."
  (unless (and (nm-stage--obj-p node) (stringp (alist-get 'type node)))
    (nm-stage--refuse "not a node with a type" path))
  (let* ((type (alist-get 'type node)) (spec (assoc type nm-stage-types)) (id (alist-get 'id node)))
    (unless spec (nm-stage--refuse (format "unknown type %s" type) (concat path "/type")))
    (when (and (cdr spec) (null (assq (cdr spec) node)))
      (nm-stage--refuse (format "%s needs %s" type (cdr spec)) (format "%s/%s" path (cdr spec))))
    (when id
      (unless (and (stringp id) (not (string-empty-p id))) (nm-stage--refuse "id: a string" (concat path "/id")))
      (when (gethash id ids) (nm-stage--refuse (format "duplicate id %s" id) (concat path "/id")))
      (puthash id t ids))
    (dolist (c node)
      (when (and (nm-stage--bind-p (cdr c)) (not (stringp (cdar (cdr c)))))
        (nm-stage--refuse "bind is not a string" (format "%s/%s" path (car c)))))
    (when (and (equal type "widget") (not (member (alist-get 'kind node) nm-stage-widget-kinds)))
      (nm-stage--refuse (format "widget kind: one of %s" (string-join nm-stage-widget-kinds ", ")) (concat path "/kind")))
    (when (and (fboundp 'widgetry-scene-parse) (not (member type '("col" "row" "text" "md" "table" "stepper" "widget"))))
      (condition-case nil (widgetry-scene-parse (nm-stage--form node))
        (error (nm-stage--refuse (format "%s: a label up to 40 characters, numbers, a known colour" type) path))))
    (if (member type '("col" "row"))
        (let ((kids (alist-get 'children node)))
          (unless (listp kids) (nm-stage--refuse "children: a list" (concat path "/children")))
          (1+ (cl-loop for c in kids for i from 0
                       sum (nm-stage--check-node c (format "%s/children/%d" path i) ids))))
      1)))

(defun nm-stage-validate (root)
  "ROOT, or a refusal naming the first bad field; the size limits apply too."
  (when (> (string-bytes (nm-stage-encode root)) nm-stage-max-bytes)
    (nm-stage--refuse "scene too large" "root" "max_bytes"))
  (when (> (nm-stage--check-node root "/root" (make-hash-table :test #'equal)) nm-stage-max-nodes)
    (nm-stage--refuse "too many nodes" "root" "max_nodes"))
  root)

;;;; Patches

(defun nm-stage--find (node id)
  "The node with ID in the tree NODE, as (NODE . LIST-CELL-OF-ITS-PARENT)."
  (if (equal (alist-get 'id node) id) (cons node nil)
    (cl-loop for cell in node
             thereis (and (consp (cdr cell)) (nm-stage--obj-p (cadr cell))
                          (cl-loop for c in (cdr cell)
                                   thereis (if (and (nm-stage--obj-p c) (equal (alist-get 'id c) id))
                                               (cons c cell)
                                             (and (nm-stage--obj-p c) (assq 'type c) (nm-stage--find c id))))))))

(defun nm-stage--put (obj key value)
  "Set KEY of the alist OBJ to VALUE, in place."
  (if-let* ((cell (assq key obj))) (setcdr cell value) (nconc obj (list (cons key value)))))

(defun nm-stage--drop (obj key)
  "Remove KEY from the alist OBJ in place (OBJ keeps at least one key)."
  (when-let* ((cell (assq key obj)))
    (if (and (eq (car obj) cell) (cdr obj))
        (progn (setcar obj (cadr obj)) (setcdr obj (cddr obj)))
      (delq cell obj))))

(defun nm-stage--replace (obj new)
  "Make the alist OBJ be NEW, in place."
  (setcar obj (car new)) (setcdr obj (cdr new)))

(defun nm-stage--list-op (verb cell item-id item value field)
  "Apply VERB to ITEM (ITEM-ID) of the list CELL, with VALUE.
FIELD names a refusal."
  (pcase verb
    ('insert (let ((new (copy-tree value)))
               (setcdr cell (if item (let ((pos (cl-position item (cdr cell))))
                                       (append (take pos (cdr cell)) (list new) (nthcdr pos (cdr cell))))
                              (append (cdr cell) (list new))))))
    ('remove (unless item (nm-stage--refuse "nothing to remove" item-id))
             (setcdr cell (delq item (cdr cell))))
    (_ (unless item (nm-stage--refuse "use insert to append" item-id))
       (unless (nm-stage--obj-p value) (nm-stage--refuse "not an object" field))
       (nm-stage--replace item (copy-tree value)))))

(defun nm-stage--apply (root op i)
  "Apply the I'th OP to ROOT, a private copy, in place."
  (let* ((field (format "ops/%d" i))
         (verbs (cl-remove-if-not (lambda (k) (assq k op)) '(set insert remove animate)))
         (verb (car verbs))
         (value (if (eq verb 'animate)
                    (let ((a (alist-get 'animate op)))
                      (unless (and (nm-stage--obj-p a) (assq 'to a))
                        (nm-stage--refuse "animate needs to" (concat field "/animate")))
                      (alist-get 'to a))
                  (alist-get verb op)))
         (path (alist-get 'path op))
         (segs (and (stringp path) (string-prefix-p "/" path) (split-string (substring path 1) "/"))))
    (unless (= 1 (length verbs)) (nm-stage--refuse "one of set, insert, remove, animate" field))
    (unless (and segs (<= (length segs) 4) (cl-notany #'string-empty-p segs))
      (nm-stage--refuse "bad path" (concat field "/path")))
    (let* ((at (lambda (n) (concat "/" (string-join (take n segs) "/"))))
           (hit (or (nm-stage--find root (nth 0 segs)) (nm-stage--refuse "no such node" (funcall at 1))))
           (node (car hit)) (key (and (nth 1 segs) (intern (nth 1 segs)))))
      (pcase (length segs)
        (1 (pcase verb
             ((or 'set 'animate)
              (unless (nm-stage--obj-p value) (nm-stage--refuse "not an object" field))
              (nm-stage--replace node (copy-tree value)))
             ('remove (let ((cell (or (cdr hit) (nm-stage--refuse "the root stays" (funcall at 1)))))
                        (setcdr cell (delq node (cdr cell)))))
             (_ (nm-stage--refuse "insert needs a list path" (funcall at 1)))))
        (2 (pcase verb
             ('remove (nm-stage--drop node key))
             ('insert (nm-stage--refuse "insert needs a list path" (funcall at 2)))
             (_ (nm-stage--put node key (copy-tree value)))))
        (_ (let* ((cell (assq key node))
                  (_ (unless (and cell (listp (cdr cell))) (nm-stage--refuse "no such list" (funcall at 2))))
                  (item-id (nth 2 segs))
                  (item (unless (equal item-id "-")
                          (or (cl-find-if (lambda (x) (and (nm-stage--obj-p x) (equal (alist-get 'id x) item-id))) (cdr cell))
                              (nm-stage--refuse "no such item" (funcall at 3))))))
             (if (= (length segs) 3)
                 (nm-stage--list-op verb cell (funcall at 3) item value field)
               (unless item (nm-stage--refuse "no such item" (funcall at 3)))
               (let ((k (intern (nth 3 segs))))
                 (pcase verb
                   ('remove (nm-stage--drop item k))
                   ('insert (nm-stage--refuse "insert needs a list path" (funcall at 4)))
                   (_ (nm-stage--put item k (copy-tree value))))))))))))

(defun nm-stage-apply-ops (root ops)
  "A new tree: ROOT with OPS applied, all or none; ROOT is not changed."
  (unless (and (listp ops) ops) (nm-stage--refuse "ops: a non-empty list" "ops"))
  (when (> (length ops) nm-stage-max-ops) (nm-stage--refuse "too many ops" "ops" "max_ops"))
  (let ((copy (copy-tree root)))
    (cl-loop for op in ops for i from 0
             do (unless (nm-stage--obj-p op) (nm-stage--refuse "not an object" (format "ops/%d" i)))
             (nm-stage--apply copy op i))
    (nm-stage-validate copy)))

;;;; Topics

(defun nm-stage--topics (node)
  "The topics NODE and its children are bound to."
  (let (out)
    (dolist (c node)
      (cond ((nm-stage--bind-p (cdr c)) (push (cdar (cdr c)) out))
            ((and (eq (car c) 'children) (listp (cdr c)))
             (dolist (k (cdr c)) (setq out (append (nm-stage--topics k) out))))))
    (delete-dups out)))

(defun nm-stage--topic (topic)
  "The value published under TOPIC, or in the object its path goes into."
  (let* ((docs (nm-get "ui/topics")) (hit (assoc topic docs)))
    (if hit (cdr hit)
      (let ((parts (split-string topic "\\.")))
        (cl-loop for n from (1- (length parts)) downto 1
                 for base = (assoc (string-join (take n parts) ".") docs)
                 when base
                 return (let ((v (cdr base)))
                          (dolist (seg (nthcdr n parts) v)
                            (setq v (and (listp v) (alist-get (intern seg) v))))))))))

(defun nm-stage-publish (topic value)
  "Set TOPIC (stage.NAME or state.OWNER, then dots) to VALUE.
VALUE is JSON text or data."
  (unless (and (stringp topic) (string-match-p "\\`\\(stage\\|state\\)\\.[[:alnum:]_.-]+\\'" topic))
    (nm-stage--refuse "a stage. or state. topic" "topic"))
  (let ((v (if (stringp value) (condition-case nil (nm-shim--decode value) (error value)) value)))
    (nm-ui-set "topics" (take nm-stage-max-topics
                              (cons (cons topic v) (cl-remove topic (nm-get "ui/topics") :key #'car :test #'equal))))))

;;;; The store

(defun nm-stage-scenes () "The open scenes, most recently used first." (nm-get "ui/stage"))

(defun nm-stage-scene (id) "The scene ID, or nil." (cl-find id (nm-stage-scenes) :key (lambda (s) (alist-get 'id s)) :test #'equal))

(defun nm-stage--scene! (id)
  "The scene ID, or a refusal."
  (or (nm-stage-scene id) (nm-stage--refuse "no such scene" "id")))

(defun nm-stage--may (caller scene)
  "Refuse CALLER unless it owns SCENE or is a user."
  (unless (or (member caller nm-stage-user-roles) (equal caller (alist-get 'owner scene)))
    (nm-stage--refuse "not owner" "id")))

(defun nm-stage--commit (scenes) "Make SCENES the open scenes." (nm-ui-set "stage" scenes))

(defun nm-stage--with (scene &rest pairs)
  "SCENE with the PAIRS (KEY VALUE ...) set."
  (let ((s (copy-sequence scene)))
    (while pairs (setq s (cons (cons (car pairs) (cadr pairs)) (assq-delete-all (car pairs) s)) pairs (cddr pairs)))
    s))

(defun nm-stage--front (scene scenes)
  "SCENES with SCENE, replacing its earlier self, first."
  (cons scene (cl-remove (alist-get 'id scene) scenes :key (lambda (s) (alist-get 'id s)) :test #'equal)))

(defun nm-stage--archive (scene)
  "Keep the last state of SCENE in the closed/ directory."
  (let ((file (nm-ui-file (concat "stage-closed/" (alist-get 'id scene)))))
    (make-directory (file-name-directory file) t)
    (with-temp-file file (let ((print-length nil) (print-level nil)) (prin1 scene (current-buffer))))))

(defun nm-stage--room (id lifetime scenes)
  "SCENES with room for scene ID of LIFETIME: the oldest tab goes."
  (let* ((others (cl-remove id scenes :key (lambda (s) (alist-get 'id s)) :test #'equal))
         (tab (lambda (s) (member (alist-get 'lifetime s) '("turn" "ephemeral")))))
    (if (member lifetime '("turn" "ephemeral"))
        (let ((tabs (cl-remove-if-not tab others)))
          (when (>= (length tabs) nm-stage-max-tabs)
            (let ((old (car (last tabs))))
              (nm-stage--archive old)
              (setq others (delq old others))))
          others)
      (when (>= (length (cl-remove-if tab others)) nm-stage-max-pinned)
        (nm-stage--refuse "too many pinned scenes" "lifetime" "max_pinned"))
      others)))

(defun nm-stage-show (caller id title root &optional lifetime stale-ms session)
  "Create or replace the scene ID for CALLER; its version."
  (unless (and (stringp id) (string-match-p "\\`[[:alnum:]_.-]\\{1,64\\}\\'" id)) (nm-stage--refuse "id: 1 to 64 letters, digits, . _ -" "id"))
  (unless (and (stringp title) (not (string-empty-p title))) (nm-stage--refuse "title: a string" "title"))
  (let* ((lifetime (or lifetime "turn")) (old (nm-stage-scene id))
         (root (nm-stage-validate (nm-stage--data root "root"))))
    (unless (member lifetime nm-stage-lifetimes) (nm-stage--refuse (format "lifetime: one of %s" (string-join nm-stage-lifetimes ", ")) "lifetime"))
    (when old (nm-stage--may caller old))
    (let ((scene `((id . ,id) (title . ,title) (owner . ,caller) (lifetime . ,lifetime)
                   (version . ,(1+ (or (alist-get 'version old) 0))) (root . ,root)
                   (stale_ms . ,stale-ms) (session . ,session) (patches . 0))))
      (nm-stage--commit (cons scene (nm-stage--room id lifetime (nm-stage-scenes))))
      (alist-get 'version scene))))

(defun nm-stage--rate (id)
  "Refuse the patch of scene ID when it comes too fast."
  (let* ((now (funcall nm-stage-time-function))
         (recent (cl-remove-if (lambda (at) (> (- now at) 1.0)) (gethash id nm-stage--rates))))
    (when (>= (length recent) nm-stage-max-rate) (nm-stage--refuse "too many patches a second" "ops" "max_rate"))
    (puthash id (cons now recent) nm-stage--rates)))

(defun nm-stage-patch (caller id ops &optional if-version)
  "Change the scene ID by OPS, all or none; its new version."
  (let ((scene (nm-stage--scene! id)))
    (nm-stage--may caller scene)
    (when (and if-version (not (equal if-version (alist-get 'version scene))))
      (nm-stage--refuse "stale version" "if_version"))
    (nm-stage--rate id)
    (let* ((root (nm-stage-apply-ops (alist-get 'root scene) (nm-stage--data ops "ops")))
           (new (nm-stage--with scene 'root root 'version (1+ (alist-get 'version scene))
                                'patches (1+ (or (alist-get 'patches scene) 0)))))
      (nm-stage--commit (nm-stage--front new (nm-stage-scenes)))
      (alist-get 'version new))))

(defun nm-stage-close (caller id)
  "Close the scene ID; its last state is kept in the closed/ directory."
  (let ((scene (nm-stage--scene! id)))
    (nm-stage--may caller scene)
    (nm-stage--archive scene)
    (nm-stage--commit (cl-remove id (nm-stage-scenes) :key (lambda (s) (alist-get 'id s)) :test #'equal))
    (run-hook-with-args 'nm-stage-closed-hook scene)
    t))

(defun nm-stage-restore ()
  "Load the scenes from their file and keep it equal to them.
Where the stage is relayed (`nm-source-docs') the scenes come from the
gateway instead and are never written."
  (if (nm-source-relayed-p "stage")
      (nm-subscribe '("stage") (lambda (_) (nm-stage--from-relay)))
    (nm-state-persist "ui/stage" (nm-ui-file "stage") t)
    (when (nm-can 'files)
      (dolist (key '("ui/stage" "ui/topics"))
        (nm-subscribe (list key) (lambda (_) (nm-idle #'nm-stage--mirror-write '(nm-stage-mirror))))))))

;;;; The relay
;;
;; The gateway serves the stage read only as the document "stage"
;; ({scenes: {ID: scene + rank}, topics: {TOPIC: value}}) from a file the
;; desktop keeps equal to its scenes and published topics, so a remote client
;; draws the same stage and the gateway needs no Emacs to answer.

(defun nm-stage--mirror-doc ()
  "The open scenes and the published topics as the relayed document."
  `((scenes . ,(cl-loop for s in (nm-stage-scenes) for i from 0
                        collect (cons (intern (alist-get 'id s)) (cons (cons 'rank i) s))))
    (topics . ,(mapcar (lambda (c) (cons (intern (car c)) (cdr c))) (nm-get "ui/topics")))))

(defun nm-stage--mirror-write ()
  "Write the relayed document whole, through a temporary file and a rename."
  (let ((file (nm-service-file "emacs/next/stage.json")))
    (make-directory (file-name-directory file) t)
    (with-temp-file (concat file ".tmp") (insert (nm-stage-encode (nm-stage--mirror-doc))))
    (rename-file (concat file ".tmp") file t)))

(defun nm-stage--from-relay ()
  "Make the relayed document \"stage\" the scenes and topics the views read."
  (let ((scenes (alist-get 'scenes (nm-get "stage"))))
    (nm-ui-set "topics" (mapcar (lambda (c) (cons (symbol-name (car c)) (cdr c)))
                                (alist-get 'topics (nm-get "stage"))))
    (nm-ui-set "stage"
                   (mapcar (lambda (c) (assq-delete-all 'rank (copy-sequence (cdr c))))
                           (sort (copy-sequence scenes)
                                 (lambda (a b) (< (or (alist-get 'rank (cdr a)) 0) (or (alist-get 'rank (cdr b)) 0))))))))

;;;; Events

(defun nm-stage-event (scene node kind value)
  "Tell the manager that NODE of SCENE got a KIND (click or set) with VALUE."
  (let ((e `((node . ,node) (kind . ,kind) (value . ,value))))
    (puthash scene (take 20 (cons e (gethash scene nm-stage--events))) nm-stage--events)
    (nm-op-say nm-stage-event-role (format "[stage %s/%s %s %s]" scene node kind
                                           (cond ((stringp value) value) ((eq value :false) "false")
                                                 (t (json-encode value)))))))

;;;; Drawing

(defconst nm-stage--faces
  '(("title" . nm-heading) ("dim" . nm-time) ("ok" . nm-status-ok) ("warn" . nm-pending)
    ("err" . nm-error) ("accent" . nm-name) ("now" . nm-status-run))
  "The faces a text node may name.")

(defconst nm-stage--marks '(("done" . "✓") ("now" . "▸") ("next" . "·") ("failed" . "✗") ("you" . "▲")))

(defun nm-stage--s (v) "V as text." (cond ((null v) "") ((stringp v) v) ((eq v :false) "false") (t (format "%s" v))))
(defun nm-stage--num (v) "V as a number, else 0." (if (numberp v) v 0))

(defun nm-stage--form (node)
  "The widgetry scene form of the picture NODE: (scene (KIND :key value ...))."
  (let* ((type (alist-get 'type node)) (type (if (member type '("meter" "widget")) "bar" type))
         (lo (nm-stage--num (alist-get 'min node))) (max (alist-get 'max node))
         (max (and (numberp max) (> max lo) (- max lo))) (label (nm-stage--s (alist-get 'label node)))
         (colour (alist-get 'colour node)) (width (alist-get 'width node)) (values (alist-get 'values node)))
    `(scene (,(intern type) :id ,(intern (or (alist-get 'id node) "n"))
             :label ,(if (> (length label) 40) (substring label 0 40) label)
             :value ,(- (nm-stage--num (alist-get 'value node)) lo)
             ,@(and max (list :max max)) ,@(and (stringp colour) (list :colour (intern colour)))
             ,@(and (integerp width) (list :width width))
             ,@(and (listp values) (null (cl-remove-if #'numberp values)) values (list :values values))
             ,@(and (stringp (alist-get 'unit node)) (list :unit (alist-get 'unit node)))))))

(defun nm-stage--picture (node)
  "The text of the picture NODE: label, blocks and amount."
  (if (not (fboundp 'widgetry-scene-parse))
      (format "%s %s" (nm-stage--s (alist-get 'label node)) (nm-stage--s (alist-get 'value node)))
    (condition-case nil
        (let ((n (car (widgetry-scene-parse (nm-stage--form node)))))
          (concat (widgetry-scene-node-label n) " " (widgetry-scene-blocks n) " " (widgetry-scene-amount n)))
      (error (propertize (format "%s ⚠ not a picture" (nm-stage--s (alist-get 'label node))) 'face 'nm-error)))))

(defun nm-stage--toggle (sid id on label value)
  "The button of a toggle or a choice.
A press stores VALUE as the widget's state and says so."
  (nm-widget-button label (if on 'chip-on 'secondary)
                    (and id (lambda () (nm-widget-set sid id value) (nm-stage-event sid id "set" value)))))

(defun nm-stage--widget (node sid)
  "The text of the widget NODE of scene SID.
Its state is in `value', set while resolving."
  (let* ((id (alist-get 'id node)) (kind (alist-get 'kind node)) (label (nm-stage--s (alist-get 'label node)))
         (value (alist-get 'value node)))
    (pcase kind
      ("button" (nm-widget-button label (pcase (alist-get 'face node) ("ok" 'primary) ("err" 'danger) (_ 'secondary))
                                  (and id (lambda () (nm-stage-event sid id "click" "t")))))
      ((or "toggle" "check")
       (let ((on (and value (not (eq value :false)))))
         (nm-stage--toggle sid id on (format "%s %s" (if on "[x]" "[ ]") label) (if on :false t))))
      ((or "selector" "chips")
       (concat (and (not (string-empty-p label)) (concat label " "))
               (mapconcat (lambda (c) (nm-stage--toggle sid id (equal c value) (nm-stage--s c) c))
                          (alist-get 'choices node) " ")))
      (_ (nm-stage--picture node)))))

(defun nm-stage--draw-node (node sid)
  "The text of NODE of scene SID, children included."
  (let* ((type (alist-get 'type node)) (face (cdr (assoc (alist-get 'face node) nm-stage--faces)))
         (text
          (pcase type
            ("col" (mapconcat (lambda (c) (nm-stage--draw-node c sid)) (alist-get 'children node) "\n"))
            ("row" (mapconcat (lambda (c) (nm-stage--draw-node c sid)) (alist-get 'children node) "  "))
            ("text" (propertize (nm-stage--s (alist-get 'text node)) 'face face))
            ("md" (string-trim-right (nm-md-render (nm-stage--s (alist-get 'text node)))))
            ("table" (propertize (mapconcat (lambda (r) (mapconcat #'nm-stage--s (ensure-list r) " │ ")) (alist-get 'rows node) "\n")
                                 'face 'nm-table))
            ("stepper" (nm-stage--stepper node))
            ("widget" (nm-stage--widget node sid))
            (_ (nm-stage--picture node)))))
    (concat text (when-let* ((c (alist-get 'callout node))) (propertize (concat "  ◀ " c) 'face 'nm-pending)))))

(defun nm-stage--stepper (node)
  "The text of the stepper NODE: a line of arrows, or a step a line."
  (let* ((steps (alist-get 'steps node)) (states (alist-get 'states node)) (notes (alist-get 'notes node))
         (rows (cl-loop for s in steps for i from 0
                        collect (list (or (cdr (assoc (or (nth i states) "next") nm-stage--marks)) "·")
                                      (nm-stage--s s) (nm-stage--s (nth i notes))))))
    (if (equal (alist-get 'layout node) "line")
        (mapconcat (lambda (r) (concat (car r) " " (cadr r))) rows " → ")
      (mapconcat (lambda (r) (string-trim-right (format "%s %s  %s" (car r) (cadr r) (caddr r)))) rows "\n"))))

;;;; Resolving and the view

(defun nm-stage--resolve (node sid callout)
  "NODE of scene SID with bound values read, widget state, and CALLOUT.
Equal results mean nothing on screen changes (P9)."
  (let ((out (mapcar (lambda (c)
                       (cond ((nm-stage--bind-p (cdr c)) (cons (car c) (nm-stage--topic (cdar (cdr c)))))
                             ((and (eq (car c) 'children) (listp (cdr c)))
                              (cons 'children (mapcar (lambda (k) (nm-stage--resolve k sid callout)) (cdr c))))
                             (t c)))
                     node)))
    (when (and (equal (alist-get 'type out) "widget") (alist-get 'id out)
               (member (alist-get 'kind out) '("toggle" "check" "selector" "chips")))
      (setq out (nm-stage--with out 'value (nm-widget-value sid (alist-get 'id out) (alist-get 'value out)))))
    (if (and callout (equal (alist-get 'id out) (car callout))) (nm-stage--with out 'callout (cdr callout)) out)))

(defun nm-stage--cells (scene)
  "The nodes of SCENE: its title, then each child of a root col."
  (let* ((sid (alist-get 'id scene)) (callout (alist-get 'callout scene))
         (root (alist-get 'root scene))
         (nodes (if (equal (alist-get 'type root) "col") (alist-get 'children root) (list root))))
    (cons (cons "title" (list 'title (alist-get 'title scene)))
          (cl-loop for n in nodes for i from 0
                   collect (cons (or (alist-get 'id n) (format "#%d" i)) (nm-stage--resolve n sid callout))))))

(defun nm-stage--nodes (sid)
  "The cells of scene SID for the view."
  (if-let* ((scene (nm-stage-scene sid))) (nm-stage--cells scene) (list (cons "gone" '(gone)))))

(defun nm-stage--draw (data sid)
  "The text of the cell DATA of scene SID."
  (concat (pcase data
            (`(title ,title) (propertize title 'face 'nm-title))
            ('(gone) (propertize "This scene is closed." 'face 'nm-time))
            (_ (nm-stage--draw-node data sid)))
          "\n"))

(defun nm-stage-describe (&optional event)
  "Say the value of the scene node at point, or under the mouse EVENT.
A widget under it acts on its own press; this is for the rest."
  (interactive (list last-nonmenu-event))
  (when (mouse-event-p event) (posn-set-point (event-start event)))
  (let* ((cell (assoc (nm-view-key-at) nm-view--cells))
         (data (cadr cell)))
    (if (or (null data) (memq (car-safe data) '(title gone)))
        (user-error "No scene node here")
      (message "%s" (string-trim (substring-no-properties
                                  (nm-stage--draw-node data nm-view--arg)))))))

(nm-defview stage
  :keys (define-keymap "RET" #'nm-stage-describe "<mouse-1>" #'nm-stage-describe)
  :reads (lambda (_) '(("ui/stage") ("ui/topics") ("ui/widgets")))
  :nodes #'nm-stage--nodes
  :draw #'nm-stage--draw
  :args (lambda () (mapcar (lambda (s) (alist-get 'id s)) (nm-stage-scenes))))

(defun nm-stage-text (scene)
  "SCENE as plain text: what its view shows."
  (substring-no-properties (mapconcat (lambda (c) (nm-stage--draw (cdr c) (alist-get 'id scene))) (nm-stage--cells scene) "")))

(defun nm-stage-display (id)
  "Show scene ID in the stage region, first of the open ones.
The window, or nil."
  (when-let* ((scene (nm-stage-scene id)))
    (nm-stage--commit (nm-stage--front scene (nm-stage-scenes)))
    (nm-region-pin 'stage 'stage id)
    (nm-region-window 'stage)))

;;;; The calls

(defun nm-stage-list ()
  "The open scenes: id, title, owner_role, lifetime, version, shown."
  (let ((shown (and (nm-region-window 'stage) (window-parameter (nm-region-window 'stage) 'nm-region)
                    (nm-get "ui/regions" 'stage))))
    (mapcar (lambda (s) `((id . ,(alist-get 'id s)) (title . ,(alist-get 'title s)) (owner_role . ,(alist-get 'owner s))
                          (lifetime . ,(alist-get 'lifetime s)) (version . ,(alist-get 'version s))
                          (shown . ,(if (equal shown (concat "stage " (alist-get 'id s))) t :false))))
            (nm-stage-scenes))))

(defun nm-stage-get (id)
  "The scene ID: spec, bound values, events, patches, text and size."
  (let* ((scene (nm-stage--scene! id)) (text (nm-stage-text scene)))
    `((spec . ,(seq-remove (lambda (c) (memq (car c) '(patches callout))) scene))
      (bound . ,(mapcar (lambda (tp) (cons (intern tp) (nm-stage--topic tp))) (nm-stage--topics (alist-get 'root scene))))
      (events . ,(reverse (gethash id nm-stage--events))) (patches . ,(or (alist-get 'patches scene) 0))
      (text . ,text) (size . ((chars . ,(length text)) (lines . ,(1+ (cl-count ?\n text))))))))

(defun nm-stage--pulse (target)
  "Light the lines of TARGET, PATH:FROM[-TO], in the buffer of PATH.
Non-nil when a buffer visits it."
  (when (string-match "\\`\\(.+\\):\\([0-9]+\\)\\(?:-\\([0-9]+\\)\\)?\\'" target)
    (let ((buf (find-buffer-visiting (match-string 1 target)))
          (from (string-to-number (match-string 2 target))) (to (string-to-number (or (match-string 3 target) (match-string 2 target)))))
      (when buf
        (with-current-buffer buf
          (save-excursion
            (goto-char (point-min)) (forward-line (1- from))
            (let ((o (make-overlay (point) (progn (forward-line (- to from -1)) (point)))))
              (overlay-put o 'face 'highlight)
              (nm-defer (lambda () (delete-overlay o)) 2)
              t)))))))

(defun nm-stage-focus (id &optional node note target)
  "Bring scene ID forward, with NOTE on NODE.
Or light TARGET, file:PATH:FROM[-TO].  Non-nil when shown."
  (cond ((and target (string-prefix-p "file:" target)) (nm-stage--pulse (substring target 5)))
        (target (nm-stage--refuse "target: file:PATH:FROM[-TO]" "target"))
        (id (let ((scene (nm-stage--scene! id)))
              (when (and node note) (nm-stage--commit (nm-stage--front (nm-stage--with scene 'callout (cons node note)) (nm-stage-scenes))))
              (and (nm-stage-display id) t)))
        (t (nm-stage--refuse "id or target" "id"))))

(defun nm-stage--png (frame file)
  "Write FRAME's pixels to FILE, or refuse."
  (cond ((fboundp 'neomacs--write-frame-snapshot) (funcall 'neomacs--write-frame-snapshot file frame 'png))
        ((fboundp 'x-export-frames)
         (let ((data (funcall 'x-export-frames frame 'png)))
           (unless data (nm-stage--refuse "frame export gave nothing" "id"))
           (with-temp-file file (set-buffer-multibyte nil) (insert data))))
        (t (nm-stage--refuse "no graphic frame export" "id"))))

(defun nm-stage-snapshot (id)
  "A PNG of scene ID as shown, its window cropped out of the frame.
The answer is ((path) (frame) (cropped) (crop))."
  (let ((win (nm-stage-display id)) (dir (nm-service-file "emacs/shots/")))
    (unless (and win (display-graphic-p (window-frame win))) (nm-stage--refuse "not shown: no graphic frame" "id"))
    (redisplay t)
    (make-directory dir t)
    (let* ((stamp (format-time-string "%H%M%S"))
           (frame-file (expand-file-name (format "stage-%s-%s-frame.png" id stamp) dir))
           (file (expand-file-name (format "stage-%s-%s.png" id stamp) dir))
           (e (window-pixel-edges win))
           (crop (list (nth 0 e) (nth 1 e) (- (nth 2 e) (nth 0 e)) (- (nth 3 e) (nth 1 e))))
           (magick (executable-find "magick")))
      (nm-stage--png (window-frame win) frame-file)
      (let ((cropped (and magick (eql 0 (car (nm-proc-sync (list magick frame-file "-crop"
                                                                  (format "%dx%d+%d+%d" (nth 2 crop) (nth 3 crop) (nth 0 crop) (nth 1 crop))
                                                                  "+repage" file)))))))
        `((path . ,(if cropped file frame-file)) (frame . ,frame-file) (cropped . ,(if cropped t :false)) (crop . ,crop))))))

(defun nm-stage-reset ()
  "Erase and draw again every stage buffer; (DRAWN FAILED) buffer names."
  (let (drawn failed)
    (dolist (buf (copy-sequence nm-view--live))
      (with-current-buffer buf
        (when (eq (nm-view--def-name nm-view--def) 'stage)
          (condition-case nil
              (let ((inhibit-read-only t)) (erase-buffer) (setq nm-view--cells nil) (nm-view-render) (push (buffer-name) drawn))
            (error (push (buffer-name) failed))))))
    (list (nreverse drawn) (nreverse failed))))

;;;; The API entries

(defun nm-stage--arg (args key) "The value of KEY in the alist ARGS." (alist-get key args))
(defun nm-stage--caller (args) "The caller named in ARGS, else the manager." (or (nm-stage--arg args 'caller) "manager"))

(defconst nm-stage-api
  `(("stage show" "Create or replace the Stage scene ID titled TITLE: ROOT is the node tree (JSON), LIFETIME turn (default), ephemeral, pinned or system, STALE_MS the time a binding may go unpublished. Shown in the stage region. Answers {ok, version}; a refusal is {error, field, limit?}."
     ((id string :required t) (title string :required t) (root json :required t)
      (lifetime enum :choices ("turn" "ephemeral" "pinned" "system")) (stale_ms int) (session string)
      (caller string :default "manager" :hidden t))
     ,(lambda (a)
        (let ((v (nm-stage-show (nm-stage--caller a) (nm-stage--arg a 'id) (nm-stage--arg a 'title) (nm-stage--arg a 'root)
                                (nm-stage--arg a 'lifetime) (nm-stage--arg a 'stale_ms) (nm-stage--arg a 'session))))
          (nm-stage-display (nm-stage--arg a 'id))
          `((ok . t) (version . ,v)))))
    ("stage patch" "Change the scene ID by OPS (JSON list, at most 64), all or none: each {path, set|insert|remove|animate:{to,ms,ease}}, paths by id (/node/field, /node/list/item-id/field, /node/list/- appends). IF_VERSION refuses a stale edit. Only the scene's owner. Answers {ok, version}."
     ((id string :required t) (ops json :required t) (if_version int) (caller string :default "manager" :hidden t))
     ,(lambda (a) `((ok . t) (version . ,(nm-stage-patch (nm-stage--caller a) (nm-stage--arg a 'id) (nm-stage--arg a 'ops)
                                                         (nm-stage--arg a 'if_version))))))
    ("stage publish" "Feed the {bind} values of the Stage: set TOPIC (stage.<name>.* or state.<owner>.*) to VALUE (JSON); scenes bound to it redraw at once. A bind path may go into a published object (`stage.job.p.phase` reads field phase of `stage.job.p`)."
     ((topic string :required t) (value json :required t))
     ,(lambda (a) (nm-stage-publish (nm-stage--arg a 'topic) (nm-stage--arg a 'value)) '((ok . t))))
    ("stage focus" "Bring the scene ID forward in the stage region; NODE with NOTE puts a callout on that node. TARGET file:PATH:FROM[-TO] instead lights those lines of the buffer visiting PATH (no ID), moving neither point nor windows; shown is false when no buffer visits it."
     ((id string) (node string) (note string) (target string))
     ,(lambda (a) `((ok . t) (shown . ,(if (nm-stage-focus (nm-stage--arg a 'id) (nm-stage--arg a 'node) (nm-stage--arg a 'note)
                                                           (nm-stage--arg a 'target))
                                           t :false)))))
    ("stage get" "The scene ID as JSON: spec, bound values, events, patch count, its text render and size."
     ((id string :required t))
     ,(lambda (a) (nm-stage-get (nm-stage--arg a 'id))))
    ("stage snapshot" "A PNG of the scene ID exactly as Neomoon shows it (its window cropped out of the frame), under ~/claude/.services/emacs/shots/; answers {path, frame, cropped, crop}."
     ((id string :required t))
     ,(lambda (a) (nm-stage-snapshot (nm-stage--arg a 'id))))
    ("stage close" "Close the scene ID: its last state is kept in closed/. Only its owner (or the user)."
     ((id string :required t) (caller string :default "manager" :hidden t))
     ,(lambda (a) (nm-stage-close (nm-stage--caller a) (nm-stage--arg a 'id)) '((ok . t))))
    ("stage reset" "Erase and draw again every stage buffer, making the ones that are gone; the layout and windows stay. Answers {drawn, failed}."
     ()
     ,(lambda (_) (pcase-let ((`(,drawn ,failed) (nm-stage-reset))) `((drawn . ,drawn) (failed . ,failed)))))
    ("stage list" "The open scenes, most recently used first: id, title, owner_role, lifetime, version, shown."
     ()
     ,(lambda (_) (nm-stage-list))))
  "The nine stage API entries, each (NAME DOC PARAMS FUNCTION), for `nm-api'.
FUNCTION takes an alist of arguments and answers data.")

(defun nm-stage-call (name args)
  "Call the entry NAME with the alist ARGS; the answer as JSON text.
A refusal signals `nm-stage-refused'; `nm-stage-refusal' makes its answer."
  (nm-stage-encode (funcall (nth 3 (or (assoc name nm-stage-api) (error "No stage entry %s" name))) args)))

(defun nm-stage--handler (entry)
  "The `nm-api' handler of ENTRY: positional arguments in, JSON text out.
A refusal is an API error `invalid' whose text is {error, field, limit?}."
  (lambda (&rest vals)
    (when (equal (car entry) "stage get") (setq nm-api-result-max 60000))
    (condition-case err
        (nm-stage-encode (funcall (nth 3 entry) (cl-mapcar (lambda (p v) (cons (car p) v)) (nth 2 entry) vals)))
      (nm-stage-refused (nm-api-fail 'invalid "%s" (nm-stage-encode (nm-stage-refusal (cdr err))))))))

(dolist (e nm-stage-api)
  (nm-api-register (car e) (nth 1 e) (nth 2 e) (nm-stage--handler e)))

(provide 'nm-stage)
;;; nm-stage.el ends here
