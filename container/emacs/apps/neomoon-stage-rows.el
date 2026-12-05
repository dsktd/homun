;;; neomoon-stage-rows.el --- Rows under the `work-map' scene: drill in, hover, drag -*- lexical-binding: t -*-

;; Under the orrery the scene buffer lists one row per item of the map (`neomoon-stage-work--items'),
;; plus a Done target.  A click or RET opens the row's detail (the tracker item in
;; `claude-task-detail', else the agent run in `claude-run-detail'); hovering shows its latest
;; report line and model (`help-echo', computed on hover from cached reads, no subprocess);
;; dragging a row onto another moves it there, onto the Done target marks it done.  Keys: RET
;; open, M-up and M-down move, d done.  Every action edits the todo org or goes through the
;; tracker, then the map syncs and the rows are drawn again from them: the view holds no state.

;;; Code:

(require 'homun-obsolete)
(require 'cl-lib)
(require 'subr-x)
(require 'neomoon-stage-store)
(require 'neomoon-stage-work)
(require 'neomoon-stage-live)
(declare-function neomoon-key-hint "claude")
(require 'claude-run-detail)
(require 'claude-task-detail)

(defvar neomoon-stage-mode-map)

(defvar neomoon-stage-rows-done-shown 5 "Done rows listed; older ones fold into \"N earlier\".")

(defvar-local neomoon-stage-rows--shown nil "The rows last drawn in this buffer.")

;;; Rows

(defun neomoon-stage-rows-list ()
  "The rows of the map, from the same items: plists (:id :label :state :section
:agent)."
  (let ((items (neomoon-stage-work--items (claude-todos-file) (float-time))))
    (cl-mapcar (lambda (it id)
                 (pcase-let ((`(,_ ,label ,state ,section ,agent) it))
                   (list :id id :label label :state state :section section :agent agent)))
               items (mapcar #'car (neomoon-stage-work--ids items)))))

(defun neomoon-stage-rows--task (row)
  "A board-task plist for ROW, for the tracker lookup of `claude-task-detail'."
  (list :id (plist-get row :agent) :desc (plist-get row :label)))

(defun neomoon-stage-rows--tracker-id (row)
  (claude-task-detail-tracker-id (neomoon-stage-rows--task row)))

;;; Hover

(defun neomoon-stage-rows-help (row)
  "The hover text of ROW: its state, latest report line and model.  Reads cached
files only."
  (let ((run (and (plist-get row :agent) (claude-run-detail-data (plist-get row :agent)))))
    (string-join (delq nil (list (plist-get row :state) (plist-get run :latest)
                                 (and (plist-get run :model) (concat "model " (plist-get run :model)))))
                 " · ")))

(defun neomoon-stage-rows--echo (window _object pos)
  "The `help-echo' function of a row."
  (when-let* ((row (and (window-live-p window)
                        (with-current-buffer (window-buffer window)
                          (get-text-property pos 'homun-row)))))
    (if (eq row 'done) "Drop a row here to mark it done" (neomoon-stage-rows-help row))))

;;; Drawing

(defun neomoon-stage-rows-insert (rows)
  "Insert ROWS and the Done target at point."
  (insert "\n" (propertize "Items" 'face 'bold) (propertize (concat (neomoon-key-hint "  RET open · M-up/M-down move · d done · drag to move or onto Done") "\n") 'face 'shadow))
  (neomoon-stage-live-work-refresh (mapcar (lambda (r) (list (plist-get r :id) (plist-get r :label) (plist-get r :state))) rows))
  (let ((hidden (max 0 (- (cl-count "done" rows :key (lambda (r) (plist-get r :state)) :test #'equal)
                          neomoon-stage-rows-done-shown))))
    (when (> hidden 0)
      (insert (propertize (format " %d earlier\n" hidden) 'face 'shadow)))
    (setq rows (seq-remove (lambda (r) (and (equal (plist-get r :state) "done") (> hidden 0)
                                            (cl-decf hidden)))
                           rows)))
  (dolist (row rows)
    (let ((start (neomoon-stage-live-draw-row
                  (list (plist-get row :id) (plist-get row :label) (plist-get row :state) nil nil))))
      (add-text-properties start (point) (list 'homun-row row 'help-echo #'neomoon-stage-rows--echo
                                               'mouse-face 'highlight))
      (insert "\n")))
  (neomoon-stage-live-prune (mapcar (lambda (r) (plist-get r :id)) rows))
  (let ((start (point)))
    (insert (propertize " ✓ Done: drop here" 'face 'shadow))
    (add-text-properties start (point) (list 'homun-row 'done 'help-echo #'neomoon-stage-rows--echo
                                             'mouse-face 'highlight))
    (insert "\n")))

(defun neomoon-stage-rows-render (s)
  "Hook of `neomoon-stage-render-functions'.
Draw the rows of the work-map S at the end of the buffer."
  (when (equal (neomoon-stage-scene-id s) neomoon-stage-work-id)
    (let ((rows (neomoon-stage-rows-list)))
      (save-excursion
        (goto-char (point-max))
        (neomoon-stage-rows-insert rows))
      (setq neomoon-stage-rows--shown rows))))

(defun neomoon-stage-rows-redraw ()
  "Draw the work-map again when its rows changed since the last draw."
  (when-let* ((s (gethash neomoon-stage-work-id neomoon-stage-scenes))
              (buf (get-buffer (neomoon-stage-buffer-name neomoon-stage-work-id)))
              ((not (equal (buffer-local-value 'neomoon-stage-rows--shown buf) (neomoon-stage-rows-list)))))
    (neomoon-stage-render s)))

;;; The todo org: the one place order and done live

(defun neomoon-stage-rows--bounds (label section)
  "(BEG . END) of the todo subtree LABEL under SECTION in the current buffer, or
nil."
  (let (sec found)
    (save-excursion
      (goto-char (point-min))
      (while (and (not found) (not (eobp)))
        (cond ((looking-at "\\* \\(.+\\)") (setq sec (match-string 1)))
              ((and (equal sec section)
                    (looking-at (concat "\\*\\* \\(?:TODO\\|STRT\\|WAIT\\|DONE\\|FAILED\\) " (regexp-quote label) "$")))
               (setq found (cons (point) (save-excursion (forward-line 1)
                                                         (if (re-search-forward "^\\*" nil t) (match-beginning 0) (point-max)))))))
        (forward-line 1)))
    found))

(defun neomoon-stage-rows--edit (fn)
  "Call FN in a copy of the todo file; write it back when FN returned non-nil."
  (let ((file (claude-todos-file)))
    (with-temp-buffer
      (insert-file-contents file)
      (when (funcall fn)
        (write-region (point-min) (point-max) file nil 'silent)
        t))))

(defun neomoon-stage-rows--reorder (row target after)
  "Move ROW next to TARGET (before it, or AFTER it); both are rows of one section."
  (unless (equal (plist-get row :section) (plist-get target :section))
    (user-error "Rows move inside their own section"))
  (unless (neomoon-stage-rows--edit
           (lambda ()
             (when-let* ((a (neomoon-stage-rows--bounds (plist-get row :label) (plist-get row :section)))
                         (text (buffer-substring (car a) (cdr a))))
               (delete-region (car a) (cdr a))
               (when-let* ((b (neomoon-stage-rows--bounds (plist-get target :label) (plist-get target :section))))
                 (goto-char (if after (cdr b) (car b)))
                 (insert text)
                 t))))
    (user-error "Could not move that row"))
  (neomoon-stage-rows--refresh))

(defun neomoon-stage-rows--done-heading (row)
  (neomoon-stage-rows--edit
   (lambda ()
     (when-let* ((a (neomoon-stage-rows--bounds (plist-get row :label) (plist-get row :section))))
       (goto-char (car a))
       (when (looking-at "\\*\\* \\(?:TODO\\|STRT\\|WAIT\\|FAILED\\)")
         (replace-match "** DONE")
         t)))))

(defun neomoon-stage-rows-done (row)
  "Mark ROW done: its tracker item through the tracker, and its todo heading."
  (when-let* ((id (neomoon-stage-rows--tracker-id row)))
    (claude-task-detail-set-state id "done"))
  (neomoon-stage-rows--done-heading row)
  (neomoon-stage-rows--refresh))

(defun neomoon-stage-rows--refresh ()
  (neomoon-stage-work-sync)
  (neomoon-stage-rows-redraw))

;;; Open

(defun neomoon-stage-rows-open (row)
  "Open ROW's detail: the tracker item, else the agent run, else the bare task
view."
  (cond ((neomoon-stage-rows--tracker-id row) (claude-task-detail-open (neomoon-stage-rows--task row)))
        ((plist-get row :agent) (claude-run-detail-open (plist-get row :agent) (plist-get row :label)))
        (t (claude-task-detail-open (neomoon-stage-rows--task row)))))

;;; Commands

(defun neomoon-stage-rows--at (&optional pos)
  "The row at POS (default point) of the current buffer, or nil."
  (get-text-property (or pos (point)) 'homun-row))

(defun neomoon-stage-rows--posn-row (posn)
  "The row under the mouse position POSN."
  (when-let* ((win (posn-window posn)) ((window-live-p win)) (pos (posn-point posn)))
    (with-current-buffer (window-buffer win) (neomoon-stage-rows--at pos))))

(defun neomoon-stage-rows--real (row)
  (and (consp row) row))

(defun neomoon-stage-rows-open-at-point ()
  "Open the detail of the row at point."
  (interactive)
  (neomoon-stage-rows-open (or (neomoon-stage-rows--real (neomoon-stage-rows--at)) (user-error "No item here"))))

(defun neomoon-stage-rows-click (event)
  "Open the detail of the row clicked in EVENT."
  (interactive "e")
  (when-let* ((row (neomoon-stage-rows--real (neomoon-stage-rows--posn-row (event-start event)))))
    (neomoon-stage-rows-open row)))

(defun neomoon-stage-rows-press (event)
  "Mouse down on a row: nothing to do yet; the release decides (click, or drag)."
  (interactive "e")
  (ignore event))

(defun neomoon-stage-rows-drag (event)
  "Finish a drag from one row to another: onto Done marks it done, else the row
moves there."
  (interactive "e")
  (let ((from (neomoon-stage-rows--real (neomoon-stage-rows--posn-row (event-start event))))
        (to (neomoon-stage-rows--posn-row (event-end event))))
    (cond ((or (null from) (null to) (equal from to)) nil)
          ((eq to 'done) (neomoon-stage-rows-done from))
          (t (let* ((rows (buffer-local-value 'neomoon-stage-rows--shown
                                              (window-buffer (posn-window (event-start event)))))
                    (after (> (cl-position to rows :test #'equal) (cl-position from rows :test #'equal))))
               (neomoon-stage-rows--reorder from to after))))))

(defun neomoon-stage-rows--shift (delta)
  "Move the row at point DELTA places, -1 up and 1 down."
  (let* ((row (or (neomoon-stage-rows--real (neomoon-stage-rows--at)) (user-error "No item here")))
         (rows neomoon-stage-rows--shown)
         (target (nth (+ (cl-position row rows :test #'equal) delta) rows)))
    (unless (and target (>= (+ (cl-position row rows :test #'equal) delta) 0)) (user-error "Already at the end"))
    (neomoon-stage-rows--reorder row target (> delta 0))
    (goto-char (point-min))
    (when-let* ((m (text-property-search-forward 'homun-row row #'equal)))
      (goto-char (prop-match-beginning m)))))

(defun neomoon-stage-rows-up () "Move the row at point up." (interactive) (neomoon-stage-rows--shift -1))
(defun neomoon-stage-rows-down () "Move the row at point down." (interactive) (neomoon-stage-rows--shift 1))

(defun neomoon-stage-rows-done-at-point ()
  "Mark the row at point done."
  (interactive)
  (neomoon-stage-rows-done (or (neomoon-stage-rows--real (neomoon-stage-rows--at)) (user-error "No item here"))))

(with-eval-after-load 'neomoon-stage-store
  (when (boundp 'neomoon-stage-mode-map)
    (let ((map neomoon-stage-mode-map))
      (define-key map (kbd "RET") #'neomoon-stage-rows-open-at-point)
      (define-key map (kbd "M-<up>") #'neomoon-stage-rows-up)
      (define-key map (kbd "M-<down>") #'neomoon-stage-rows-down)
      (define-key map "d" #'neomoon-stage-rows-done-at-point)
      (define-key map [down-mouse-1] #'neomoon-stage-rows-press)
      (define-key map [mouse-1] #'neomoon-stage-rows-click)
      (define-key map [drag-mouse-1] #'neomoon-stage-rows-drag)
      (require 'widgetry-click)
      (widgetry-click-bind map))))

;; After the live strip (depth 0), so the Items list closes the buffer
(add-hook 'neomoon-stage-render-functions #'neomoon-stage-rows-render 90)
;; Drop what an earlier live load hooked in
(advice-remove 'neomoon-stage-render 'neomoon-stage-rows--after-render)
(advice-remove 'neomoon-stage-work-sync 'neomoon-stage-rows--after-sync)

(provide 'neomoon-stage-rows)
;;; neomoon-stage-rows.el ends here
