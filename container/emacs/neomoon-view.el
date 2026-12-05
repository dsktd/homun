;;; neomoon-view.el --- One render core: keyed nodes updated in place -*- lexical-binding: t -*-

;; A view declares its buffer as a list of keyed nodes, each (KEY SIGNATURE DATA).
;; `neomoon-view-draw' compares that list with what the buffer shows (an `ewoc', one
;; entry per node, so every node has its own markers) and touches only what changed:
;; a node whose key and signature are the same is left alone, text, widgets, overlays
;; and all; a changed node is redrawn in its own region; a gone one is deleted; a new
;; one is inserted in its place.  Point, window starts and a widget under the mouse
;; stay valid across a refresh, so nothing waits for a gesture to end.
;;
;; The one exception is a changed node the user is pressing or holding right now: it
;; keeps its old content and is drawn when the gesture ends.
;;
;; Every node's text carries `neomoon-view-key', so a click resolves to its node from the
;; buffer position (`neomoon-view-key-at'), never from pixels.

;;; Code:

(require 'homun-obsolete)
(require 'cl-lib)
(require 'ewoc)
(require 'neomoon-sched)

(defvar widgetry-active-gesture)
(defvar widgetry-mouse-down-at)
(declare-function widgetry-gesture-p "widgetry-core")

(defvar-local neomoon-view--ewoc nil "The nodes this buffer shows.")
(defvar-local neomoon-view--printer nil "The function that inserts a node's DATA.")
(defvar-local neomoon-view--later nil "Non-nil while a redraw waits for a gesture.")
(defvar-local neomoon-view--last nil "The node list of the last render, for the waiting redraw.")
(defvar-local neomoon-view--index nil "Hash of node key to its ewoc node, kept with the ewoc.")
(defvar-local neomoon-view--busy nil "Non-nil while this buffer renders.")
(defvar-local neomoon-view--queue nil "Thunks asked for during a render, run once after it.")
(defvar-local neomoon-view--reported nil "Hash of the duplicate keys already reported here.")

(defvar neomoon-view-entered-functions nil
  "Abnormal hook run by `neomoon-view-enter' for each node entered, with its
KEY and the START and END of its text, in the buffer.")

(declare-function claude-errwatch-record "claude-errwatch")

(defun neomoon-view--run (thunk &optional supersede)
  "Call THUNK, or queue it while this buffer renders: it runs after, never nested.
SUPERSEDE drops what waits: a whole render says it all."
  (if neomoon-view--busy
      (setq neomoon-view--queue (if supersede (list thunk) (append neomoon-view--queue (list thunk))))
    (setq neomoon-view--busy t)
    (let ((buffer (current-buffer)))
      (unwind-protect
          (prog1 (condition-case err
                     (funcall thunk)
                   (error (neomoon-view--report err) nil))
            ;; A queued thunk that fails is reported; the rest still run
            (with-current-buffer buffer
              (while neomoon-view--queue
                (condition-case err
                    (funcall (pop neomoon-view--queue))
                  (error (neomoon-view--report err))))))
        ;; The unwind may run with another buffer current: the flags are this one's
        (when (buffer-live-p buffer)
          (with-current-buffer buffer
            (setq neomoon-view--busy nil neomoon-view--queue nil)))))))

(defun neomoon-view--report (err)
  "Report ERR of a render to errwatch and the echo area."
  (when (fboundp 'claude-errwatch-record)
    (claude-errwatch-record "error" "neomoon-view--run" err))
  (message "neomoon-view: %s" (error-message-string err)))

(defun neomoon-view--node (key)
  "The ewoc node of KEY, or nil; the index is built on the first lookup."
  (when neomoon-view--ewoc
    (unless neomoon-view--index
      (setq neomoon-view--index (make-hash-table :test #'equal))
      (cl-loop for n = (ewoc-nth neomoon-view--ewoc 0) then (ewoc-next neomoon-view--ewoc n) while n
               do (puthash (car (ewoc-data n)) n neomoon-view--index)))
    (gethash key neomoon-view--index)))

(defun neomoon-view--duplicate (key)
  "Report the repeated KEY once per buffer to errwatch."
  (unless neomoon-view--reported
    (setq neomoon-view--reported (make-hash-table :test #'equal)))
  (unless (gethash key neomoon-view--reported)
    (puthash key t neomoon-view--reported)
    (when (fboundp 'claude-errwatch-record)
      (claude-errwatch-record "warning" "neomoon-view"
                              (format "duplicate node key %S in %s" key (buffer-name))))))

(defun neomoon-view--print (node)
  ;; Narrowed to the node, so a printer that leaves point inside its text (a vtable
  ;; does) still ends the node after all it inserted: ewoc reads the end from point
  (save-restriction
    (narrow-to-region (point) (point))
    (funcall neomoon-view--printer (nth 2 node))
    (goto-char (point-max))
    (put-text-property (point-min) (point-max) 'neomoon-view-key (car node))))

(defun neomoon-view--end (ewoc node)
  (if-let* ((next (ewoc-next ewoc node))) (marker-position (ewoc-location next)) (point-max)))

(defun neomoon-view--forget (start end)
  "Drop the widgets' overlays from START to END before their text goes."
  (dolist (o (overlays-in start end))
    (when (and (>= (overlay-start o) start) (<= (overlay-end o) end))
      (delete-overlay o))))

(defun neomoon-view--busy-p (ewoc node)
  "Non-nil when NODE holds the widget of a gesture in progress."
  (when (and (fboundp 'widgetry-gesture-p) (widgetry-gesture-p))
    (let ((start (ewoc-location node)) (end (neomoon-view--end ewoc node))
          (at (or (and (bound-and-true-p widgetry-active-gesture)
                       (not (eq widgetry-active-gesture t))
                       (ignore-errors (widget-get widgetry-active-gesture :from)))
                  (bound-and-true-p widgetry-mouse-down-at))))
      (and (markerp at) (eq (marker-buffer at) (current-buffer))
           (<= start at) (< at end)))))

(defun neomoon-view--delete (ewoc node)
  (neomoon-view--forget (ewoc-location node) (neomoon-view--end ewoc node))
  (let ((key (car (ewoc-data node))))
    (when (eq (neomoon-view--node key) node) (remhash key neomoon-view--index)))
  (let ((inhibit-read-only t)) (ewoc-delete ewoc node)))

(defun neomoon-view--put (ewoc new before)
  "Enter NEW before the ewoc node BEFORE (the end without), and index it."
  (let ((node (if before (ewoc-enter-before ewoc before new) (ewoc-enter-last ewoc new))))
    (when neomoon-view--index (puthash (car new) node neomoon-view--index))
    node))

(defun neomoon-view--unique (nodes)
  "NODES with repeated keys made unique by their place, each repeat reported once.
Only so it still draws: a repeated key is a bug of the view."
  (let ((seen (make-hash-table :test #'equal)) (i 0))
    (mapcar (lambda (n)
              (cl-incf i)
              (if (gethash (car n) seen)
                  (progn (neomoon-view--duplicate (car n)) (cons (list (car n) i) (cdr n)))
                (puthash (car n) t seen) n))
            nodes)))

(defun neomoon-view--repeat-key (key)
  "(KEY enter N) for the first N not shown yet: a repeat of KEY entered."
  (let ((n 1))
    (while (neomoon-view--node (list key 'enter n)) (cl-incf n))
    (list key 'enter n)))

(defun neomoon-view--set (ewoc found new)
  "Redraw FOUND as NEW when its signature differs; non-nil when a gesture holds it."
  (unless (equal (nth 1 (ewoc-data found)) (nth 1 new))
    (if (neomoon-view--busy-p ewoc found) t
      (neomoon-view--forget (ewoc-location found) (neomoon-view--end ewoc found))
      (ewoc-set-data found new)
      (ewoc-invalidate ewoc found)
      nil)))

(defun neomoon-view--draw-over (ewoc found new)
  "Draw NEW over FOUND in place when its data names a :draw-over function that can;
non-nil when the node is settled (drawn or unchanged).
The function gets the node's data, NEW, and the node's START and END; it edits
only inside them and says nil when a position of this buffer lies in what it
would replace, so the caller keeps points the slow way."
  (or (equal (nth 1 (ewoc-data found)) (nth 1 new))
      (when-let* ((draw-over (plist-get (nth 2 new) :draw-over))
                  ((not (neomoon-view--busy-p ewoc found)))
                  ((funcall draw-over (ewoc-data found) new
                            (marker-position (ewoc-location found)) (neomoon-view--end ewoc found))))
        (ewoc-set-data found new)
        t)))

(defun neomoon-view-update (new)
  "Redraw the one node NEW (KEY SIGNATURE DATA) in place, if shown and changed.
Touches no other node: an animation frame costs what it moves."
  (neomoon-view-update-many (list new)))

(defun neomoon-view-update-many (news)
  "Redraw each of NEWS, (KEY SIGNATURE DATA) each, in place when shown and changed.
Touches no other node, and keeps point and the window starts once for all."
  (neomoon-view--run
   (lambda ()
     (when (and neomoon-view--ewoc (eq (ewoc-buffer neomoon-view--ewoc) (current-buffer)))
       (let ((inhibit-read-only t) (ewoc neomoon-view--ewoc) (held nil) (done (make-hash-table :test #'equal)))
         (dolist (new news)
           (when-let* ((found (neomoon-view--node (car new))))
             (puthash (car new) new done)
             ;; A node drawn over in place moves no position (see `neomoon-view--draw-over'): only
             ;; the slow path pays the row-anchor walk of `neomoon-view-call-keeping-point'.
             ;; Held by a gesture: the retry's render draws NEW, as the node's entry now
             (unless (neomoon-view--draw-over ewoc found new)
               (neomoon-view-call-keeping-point
                (lambda () (when (neomoon-view--set ewoc found new) (setq held t)))))))
         (when (> (hash-table-count done) 0)
           (setq neomoon-view--last
                 (mapcar (lambda (n) (or (gethash (car n) done) n)) neomoon-view--last)))
         (when held (neomoon-view--retry-later)))))))

(defun neomoon-view-draw (nodes printer)
  "Make the current buffer show NODES, a list of (KEY SIGNATURE DATA), in order.
PRINTER inserts one node's DATA at point.  Only changed nodes are redrawn;
point and every window's start stay on their rows
\(`neomoon-view-call-keeping-point')."
  (neomoon-view--run (lambda () (neomoon-view-call-keeping-point
                               (lambda () (neomoon-view--render nodes printer))))
                   t))

(defun neomoon-view--render (nodes printer)
  (let ((inhibit-read-only t) (nodes (neomoon-view--unique nodes)) (wait nil))
    (setq neomoon-view--printer printer neomoon-view--last nodes)
    (unless (and neomoon-view--ewoc (eq (ewoc-buffer neomoon-view--ewoc) (current-buffer)))
      (erase-buffer)
      (setq neomoon-view--ewoc (ewoc-create #'neomoon-view--print nil nil t)
            neomoon-view--index nil))
    (let* ((ewoc neomoon-view--ewoc) (at (ewoc-nth ewoc 0)))
      (dolist (new nodes)
        (let ((found (and at (neomoon-view--node (car new)))))
          (cond
           (found
            (while (not (eq at found))
              (let ((next (ewoc-next ewoc at))) (neomoon-view--delete ewoc at) (setq at next)))
            (when (neomoon-view--set ewoc found new) (setq wait t))
            (setq at (ewoc-next ewoc found)))
           (t (neomoon-view--put ewoc new at)))))
      (while at (let ((next (ewoc-next ewoc at))) (neomoon-view--delete ewoc at) (setq at next))))
    (when wait (neomoon-view--retry-later))))

(defun neomoon-view--retry-later ()
  "Draw the nodes a gesture held, soon, once."
  (unless neomoon-view--later
    (setq neomoon-view--later t)
    (run-with-timer 0.2 nil #'neomoon-view--retry (current-buffer))))

(defun neomoon-view--retry (buffer)
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (setq neomoon-view--later nil)
      (neomoon-view-draw neomoon-view--last neomoon-view--printer))))

(defun neomoon-view-enter (nodes &optional before-key)
  "Enter NODES, (KEY SIGNATURE DATA) each, before the node BEFORE-KEY.
At the end without it or when it is gone; nothing else is compared.
Runs `neomoon-view-entered-functions' with each node's KEY, START and END.
Needs a render before, for the printer."
  (neomoon-view--run
   (lambda ()
     (unless (and neomoon-view--ewoc (eq (ewoc-buffer neomoon-view--ewoc) (current-buffer)))
       (error "neomoon-view-enter: nothing rendered in %s yet" (buffer-name)))
     (neomoon-view-call-keeping-point
      (lambda ()
        (let* ((inhibit-read-only t) (ewoc neomoon-view--ewoc)
               (before (and before-key (neomoon-view--node before-key)))
               (entered
                (mapcar (lambda (n)
                          (when (neomoon-view--node (car n))
                            (neomoon-view--duplicate (car n))
                            (setq n (cons (neomoon-view--repeat-key (car n)) (cdr n))))
                          (cons n (neomoon-view--put ewoc n before)))
                        nodes))
               (tail (and before (cl-member before-key neomoon-view--last :key #'car :test #'equal)))
               (new (mapcar #'car entered)))
          (setq neomoon-view--last (if tail (append (cl-ldiff neomoon-view--last tail) new tail)
                                   (append neomoon-view--last new)))
          (pcase-dolist (`(,n . ,node) entered)
            (run-hook-with-args 'neomoon-view-entered-functions (car n)
                                (marker-position (ewoc-location node))
                                (neomoon-view--end ewoc node)))))))))

(defun neomoon-view-remove (key)
  "Delete the node KEY, if shown; no other node is touched."
  (neomoon-view--run
   (lambda ()
     (when (and neomoon-view--ewoc (eq (ewoc-buffer neomoon-view--ewoc) (current-buffer)))
       (when-let* ((found (neomoon-view--node key)))
         (let ((ewoc neomoon-view--ewoc))
           (neomoon-view-call-keeping-point
            (lambda ()
              (neomoon-view--delete ewoc found)
              (setq neomoon-view--last (cl-remove key neomoon-view--last :key #'car :test #'equal))))))))))

(defun neomoon-view-check ()
  "Problems with the node structure of this buffer, as strings; nil when sound.
One region per key, contiguous and in order, no unkeyed text,
the ewoc is the last list."
  (when neomoon-view--ewoc
    (save-restriction
      (widen)
      (let ((ewoc neomoon-view--ewoc) (problems nil) (pos (point-min)) (keys nil))
        (cl-loop for n = (ewoc-nth ewoc 0) then (ewoc-next ewoc n) while n
                 do (let* ((key (car (ewoc-data n))) (start (marker-position (ewoc-location n)))
                           (end (neomoon-view--end ewoc n)))
                      (when (member key keys) (push (format "key %S has two regions" key) problems))
                      (push key keys)
                      (unless (eq (neomoon-view--node key) n)
                        (push (format "index of %S is stale" key) problems))
                      (unless (= start pos)
                        (push (format "%S starts at %d, expected %d" key start pos) problems))
                      (cl-loop for p = start then (next-single-property-change p 'neomoon-view-key nil end)
                               while (< p end)
                               unless (equal (get-text-property p 'neomoon-view-key) key)
                               do (push (format "text at %d is not of %S" p key) problems)
                               and return nil)
                      (setq pos end)))
        (unless (= pos (point-max)) (push (format "text after the last node, from %d" pos) problems))
        (setq keys (nreverse keys))
        (unless (equal keys (mapcar #'car neomoon-view--last))
          (push (format "ewoc keys %S differ from the last list" keys) problems))
        (nreverse problems)))))

(defun neomoon-view-reset ()
  "Forget the nodes of the current buffer; the next render draws it afresh."
  (setq neomoon-view--ewoc nil neomoon-view--index nil))

(defun neomoon-view-key-at (pos)
  "The key of the node at POS, or nil."
  (get-text-property pos 'neomoon-view-key))

(defun neomoon-view-node-at (pos)
  "(KEY . START) of the node at POS, or nil: `widgetry-node-function'."
  (when-let* ((key (get-text-property pos 'neomoon-view-key)))
    (cons key (or (previous-single-property-change (min (1+ pos) (point-max)) 'neomoon-view-key)
                  (point-min)))))

(defvar widgetry-node-function)
(setq widgetry-node-function #'neomoon-view-node-at)

(defun neomoon-view-region (key)
  "The region (START . END) the node KEY covers, or nil."
  (when-let* ((ewoc neomoon-view--ewoc) (n (neomoon-view--node key)))
    (cons (marker-position (ewoc-location n)) (neomoon-view--end ewoc n))))

;;;; Point and window start stay on their rows across a redraw

(defvar-local neomoon-view-id-function nil
  "Function of a position giving the identity of the row there, or nil.
Without it a row is the node (`neomoon-view-key') or has a `homun-row-id'
text property.")

(defun neomoon-view--id-at (pos)
  (or (and neomoon-view-id-function (funcall neomoon-view-id-function pos))
      (get-text-property pos 'homun-row-id)
      (get-text-property pos 'neomoon-view-key)))

(defun neomoon-view--line-id (pos)
  "The id of the line holding POS: at its start, else at its last character."
  (save-excursion
    (goto-char pos)
    (let ((bol (line-beginning-position)) (eol (line-end-position)))
      (or (neomoon-view--id-at bol) (and (> eol bol) (neomoon-view--id-at (1- eol)))))))

(defun neomoon-view--neighbours (pos dir id)
  "Up to six ids other than ID, nearest first, from POS going DIR (1 or -1)."
  (save-excursion
    (goto-char pos)
    (let (ids (last id))
      (while (and (< (length ids) 6) (zerop (forward-line dir))
                  (not (and (= dir 1) (eobp))))
        (let ((n (neomoon-view--line-id (point))))
          (when (and n (not (equal n last))) (push n ids) (setq last n))))
      (nreverse ids))))

(defun neomoon-view-line-text-id (pos)
  "The text of the line at POS, or nil when blank: a `neomoon-view-id-function' for
pages whose rows carry no id of their own, so a row is known by what it says."
  (save-excursion
    (goto-char pos)
    (let ((text (buffer-substring-no-properties (line-beginning-position) (line-end-position))))
      (and (string-match-p "[^[:space:]]" text) text))))

(defun neomoon-view--anchor (pos)
  "Where POS is, as (ID LINES COLUMN NEXT PREV).
LINES counts from the first line of the row's run, COLUMN characters from the
line start; NEXT and PREV list the ids after and before.  A line with no id is
\(:line N COLUMN), kept by its number."
  (if-let* ((id (neomoon-view--line-id pos)))
    (save-excursion
      (goto-char pos)
      (let ((col (- pos (line-beginning-position))) (lines 0))
        (forward-line 0)
        (while (and (not (bobp)) (equal id (neomoon-view--line-id (1- (line-beginning-position)))))
          (forward-line -1) (cl-incf lines))
        (list id lines col (neomoon-view--neighbours pos 1 id) (neomoon-view--neighbours (point) -1 id))))
    (list :line (line-number-at-pos pos) (- pos (save-excursion (goto-char pos) (line-beginning-position))))))

(defun neomoon-view--find (id)
  "The start of the first line of the row ID, or nil.
A node's key is looked up in its node, any other id by scanning the lines."
  (let* ((node (neomoon-view--node id))
         (end (and node (neomoon-view--end neomoon-view--ewoc node))))
    (save-excursion
      (goto-char (if node (ewoc-location node) (point-min)))
      (catch 'found
        (while (if node (< (point) end) (not (eobp)))
          (when (equal id (neomoon-view--line-id (point))) (throw 'found (point)))
          (forward-line 1))))))

(defun neomoon-view--resolve (anchor)
  "The position ANCHOR stands for now: its row, else the nearest surviving one."
  (when anchor
    (pcase-let ((`(,id ,lines ,col ,next ,prev) anchor))
      (if (eq id :line)
          (save-excursion
            (goto-char (point-min)) (forward-line (1- lines))
            (min (+ (line-beginning-position) col) (line-end-position)))
      (if-let* ((start (neomoon-view--find id)))
          (save-excursion
            (goto-char start)
            (let ((n 0))
              (while (and (< n lines) (zerop (forward-line 1))
                          (equal id (neomoon-view--line-id (point))))
                (cl-incf n)))
            (min (+ (line-beginning-position) col) (line-end-position)))
        (cl-loop for i in (append next prev)
                 for s = (neomoon-view--find i) when s return s))))))

(defun neomoon-view-call-keeping-point (fn)
  "Call FN in the current buffer; point and window starts stay on their rows.
For each window showing the buffer, and the buffer's own point, the row at point
and the row at the window start are noted by id with the column and line offset,
and put back after FN: on the nearest surviving row when theirs is gone,
never at the top.  The selected window counts too, so a redraw while a key
is held does not move point."
  (let* ((buffer (current-buffer))
         (windows (get-buffer-window-list buffer nil t))
         (selected (selected-window))
         (own (neomoon-view--anchor (point)))
         (notes (mapcar (lambda (w)
                          (list w (neomoon-view--anchor (if (eq w selected) (point) (window-point w)))
                                (neomoon-view--anchor (window-start w))
                                (window-vscroll w t)))
                        windows)))
    (prog1 (funcall fn)
     (with-current-buffer buffer
      (when-let* ((p (neomoon-view--resolve own))) (goto-char p))
      (dolist (n notes)
        (pcase-let ((`(,w ,pt ,top ,vscroll) n))
          (when (window-live-p w)
            (when-let* ((s (neomoon-view--resolve top)))
              (set-window-start w s t)
              (set-window-vscroll w vscroll t))
            (when-let* ((p (neomoon-view--resolve pt)))
              (set-window-point w p)
              (when (and (eq w selected) (eq (window-buffer w) (current-buffer))) (goto-char p))))))))))

;;;; A tick each second, only while the page is shown

(defvar-local neomoon-view--tick nil "The function this page's timer calls.")
(put 'neomoon-view--tick 'permanent-local t)

(defun neomoon-view--ticker ()
  "The scheduler name of the current buffer's 1 s tick."
  (cons 'neomoon-view-tick (current-buffer)))

(defun neomoon-view--tick-stop ()
  (neomoon-sched-cancel (neomoon-view--ticker)))

(defun neomoon-view--tick-run (buffer)
  "Tick BUFFER, or stop its timer when no window shows it."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (cond ((not (get-buffer-window buffer t)) (neomoon-view--tick-stop))
            ((functionp neomoon-view--tick) (funcall neomoon-view--tick))
            (t ;; No tick to call: end this timer and say so once, not each second.
             (neomoon-view--tick-stop)
             (message "neomoon-view: %s has a tick timer but no tick function (%S); stopped"
                      (buffer-name buffer) neomoon-view--tick))))))

(defun neomoon-view--tick-start (&optional window)
  "Start the timer of WINDOW's buffer (the current one without WINDOW) unless
it runs."
  (with-current-buffer (if window (window-buffer window) (current-buffer))
    (when (and neomoon-view--tick (not (neomoon-sched-next-time (neomoon-view--ticker))))
      (neomoon-sched-every 1 (apply-partially #'neomoon-view--tick-run (current-buffer))
                           (neomoon-view--ticker) :delay 0))))

(defun neomoon-view-tick-while-shown (tick)
  "Call TICK each second while a window shows the current buffer.
The timer ends once no window shows the buffer or it is killed, and starts
again, with a tick at once, when a window shows it."
  (setq neomoon-view--tick tick)
  (add-hook 'window-buffer-change-functions #'neomoon-view--tick-start nil t)
  (add-hook 'kill-buffer-hook #'neomoon-view--tick-stop nil t)
  (neomoon-view--tick-start))

;;;; The view protocol: one model, one layout, a scene and a text renderer

;; A view is defined once and drawn by the same `:text' renderer on the desktop, the phone and
;; a tty; the desktop's GPU scene is an extra `:scene' renderer of the same layout.
;;   :model  ()                  the data now
;;   :layout (MODEL WIDTH)       a layout: anything the renderers read
;;   :text   (LAYOUT VIEWPORT)   keyed nodes (KEY SIGNATURE DATA) of text; DATA is a string or a
;;                               function that inserts it
;;   :scene  (LAYOUT VIEWPORT)   the same nodes for a GPU surface; used when VIEWPORT has :gpu
;; A viewport is a plist: :width in columns, :phone (thumb sized controls), :gpu, :range
;; (FIRST . LAST) of node indices a renderer may restrict itself to.
;; The nodes go through `neomoon-view-draw', so only changed ones are redrawn.

(cl-defstruct (neomoon-view-def (:constructor neomoon-view--make) (:copier nil))
  name model layout scene text)

(defvar neomoon-view--defs (make-hash-table :test #'eq) "Defined views, by name.")
(defvar-local neomoon-view--def nil "The view this buffer shows through `neomoon-view-render'.")
(defvar-local neomoon-view--viewport nil "The viewport of the last `neomoon-view-render'.")

(cl-defun neomoon-view-define (name &key model layout scene text)
  "Define the view NAME (see the section above); return NAME."
  (unless (and (functionp model) (functionp layout) (functionp text))
    (error "neomoon-view-define %s: :model, :layout and :text are required" name))
  (puthash name (neomoon-view--make :name name :model model :layout layout :scene scene :text text)
           neomoon-view--defs)
  name)

(defun neomoon-view--get (view)
  (or (gethash view neomoon-view--defs) (error "No view %S" view)))

(defun neomoon-view--viewport (buf viewport)
  "VIEWPORT with a :width, from BUF's window when it has none."
  (if (plist-get viewport :width) viewport
    (plist-put (copy-sequence viewport) :width
               (if-let* ((w (get-buffer-window buf t))) (window-body-width w) 80))))

(defun neomoon-view--nodes (def layout viewport)
  (funcall (if (and (plist-get viewport :gpu) (neomoon-view-def-scene def))
               (neomoon-view-def-scene def)
             (neomoon-view-def-text def))
           layout viewport))

(defun neomoon-view--insert (data)
  (if (functionp data) (funcall data) (insert data)))

(defun neomoon-view-render (view buf &optional viewport)
  "Draw the defined VIEW into BUF for VIEWPORT, redrawing only what changed.
Without VIEWPORT, the last one of BUF, else its window's width."
  (let ((def (neomoon-view--get view)))
    (with-current-buffer buf
      (let* ((viewport (neomoon-view--viewport buf (or viewport neomoon-view--viewport)))
             (layout (funcall (neomoon-view-def-layout def) (funcall (neomoon-view-def-model def))
                              (plist-get viewport :width))))
        ;; Another flavour or width draws every node afresh: a signature does not know the viewport
        (unless (equal viewport neomoon-view--viewport) (neomoon-view-reset))
        (setq neomoon-view--def def neomoon-view--viewport viewport)
        (neomoon-view-draw (neomoon-view--nodes def layout viewport) #'neomoon-view--insert)))))

(defun neomoon-view-append (view buf new)
  "Add NEW, model data in the shape :layout takes, after what BUF shows of VIEW.
Nothing drawn is touched; `neomoon-view-render' must have drawn BUF."
  (let ((def (neomoon-view--get view)))
    (with-current-buffer buf
      (unless (eq neomoon-view--def def) (error "neomoon-view-append: %s does not show %S" buf view))
      (let ((viewport neomoon-view--viewport))
        (neomoon-view-enter
         (neomoon-view--nodes def (funcall (neomoon-view-def-layout def) new (plist-get viewport :width))
                              viewport))))))

(defun neomoon-view-visible-range (win)
  "(FIRST . LAST): the indices of the first and last node WIN shows, or nil."
  (with-current-buffer (window-buffer win)
    (let* ((keys (mapcar #'car neomoon-view--last))
           (index (lambda (pos) (cl-position (neomoon-view-key-at (min pos (max (point-min) (1- (point-max)))))
                                              keys :test #'equal)))
           (first (funcall index (window-start win)))
           (last (funcall index (max (window-start win) (1- (window-end win t))))))
      (and first (cons first (or last (1- (length keys))))))))

(provide 'neomoon-view)
;;; neomoon-view.el ends here
