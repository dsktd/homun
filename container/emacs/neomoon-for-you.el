;;; neomoon-for-you.el --- what waits on the user: a mode-line pill and its list -*- lexical-binding: t -*-

;; One list of everything that waits on the user, each item with its one button:
;;   - approvals of permission prompts (approve/requests/, `claude-approve--requests');
;;   - question buffers still open (`claude-questions--pending');
;;   - transcript widgets no click has answered yet (the manager's transcript buffer);
;;   - a sign-in that ends within a day (signin/status.json, the doctor row signin.expiry);
;;   - errors the live fixer waits to fix in mode ask (livefix/asks/<id>.json, until approved/<id>
;;     exists or the ask goes stale), each with an Approve button;
;;   - what the manager files for the user: host commands, playtests, other asks, in
;;     `neomoon-for-you-file' (~/claude/.services/for-you/items.json).  The manager owns that file
;;     and writes it with bin/homun-for-you (add, del, list); Emacs only reads it.
;; The pill "2 for you" goes in `global-mode-string' and is empty at 0; a click opens the list.
;; The glance carries the items to the phone (`neomoon-for-you-items' as plain plists), which draws
;; them through the same view (`neomoon-view-render' of `for-you', with a phone viewport).

(require 'neomoon-paths)
(require 'neomoon-store)
(require 'neomoon-sched)
(require 'subr-x)
(require 'seq)
(require 'text-property-search)
(require 'neomoon-button)
(require 'neomoon-view)

(declare-function claude-livefix-approve "claude-livefix")
(declare-function claude-approve--requests "claude-approve")
(declare-function claude-approve--agent "claude-approve")
(declare-function claude-questions--pending "claude-questions")
(declare-function claude-header "claude")
(declare-function neomoon-review "neomoon-review")
(declare-function neomoon-review-for-you-item "neomoon-review")
(declare-function claude-touch "claude")
(declare-function claude-signin "claude-signin")
(declare-function neomoon-bind-common "claude")
(declare-function claude-transcript--button-p "claude-transcript")
(declare-function claude-transcript-demo-group-p "claude-transcript")
(declare-function widgetry-inert-p "widgetry")
(defvar claude-transcript--widget-groups)

(defvar neomoon-for-you-file (neomoon-service-file "for-you/items.json")
  "The manager's items for the user: a JSON array of {id, kind, title, command?,
since}.")

(defvar neomoon-for-you-signin-file (neomoon-service-file "signin/status.json")
  "The sign-in broker's {expires, checked}.")

(defvar neomoon-for-you-livefix-dir (neomoon-service-file "livefix/")
  "The live fixer's directory: asks/<id>.json, approved/<id>.")

(defvar neomoon-for-you-livefix-stale 600
  "Seconds after which an ask the fixer no longer rewrites is gone.")

(defvar neomoon-for-you-signin-warn 86400 "Seconds before the sign-in ends that it is for the user.")

(defun neomoon-for-you--json (file)
  "FILE's JSON as plists, parsed again only when it changed."
  (let ((store (neomoon-store-open 'json file #'neomoon-for-you--parse)))
    (neomoon-store-poll store)
    (neomoon-store-value store)))

(defun neomoon-for-you--parse () (json-parse-buffer :object-type 'plist :null-object nil :false-object nil))

(defvar neomoon-for-you--filed nil
  "(DATA . ITEMS): `neomoon-for-you-filed' for a parsed file; the file's object is
shared while the file is unchanged.")

(defun neomoon-for-you-filed (&optional data)
  "The manager's items from DATA (default: the file) as plists :id :kind :title
:command."
  (let* ((given data)
         (data (or data (neomoon-for-you--json neomoon-for-you-file))))
    (if (and (not given) data (eq data (car neomoon-for-you--filed)))
        (cdr neomoon-for-you--filed)
      (let ((items (seq-filter (lambda (it) (and (stringp (plist-get it :id)) (stringp (plist-get it :title))))
                               (append data nil))))
        (unless given (setq neomoon-for-you--filed (cons data items)))
        items))))

(defun neomoon-for-you-signin (status now)
  "An item when STATUS (the broker's plist) says the sign-in ends within a day of
NOW."
  (when-let* ((expires (plist-get status :expires)) ((numberp expires))
              ((< (- expires now) neomoon-for-you-signin-warn)))
    (list :id "signin" :kind "signin"
          :title (if (<= expires now) "Sign-in expired"
                   (format "Sign-in ends in %dh" (max 0 (floor (- expires now) 3600)))))))

(defun neomoon-for-you-livefix (&optional now)
  "Items for the live fixer's pending asks: not approved yet and written within
`neomoon-for-you-livefix-stale' seconds of NOW."
  (let ((now (or now (float-time))) items)
    (dolist (file (ignore-errors (directory-files (expand-file-name "asks/" neomoon-for-you-livefix-dir)
                                                  t "\\`[0-9a-f]\\{6\\}\\.json\\'")))
      (let* ((ask (neomoon-store-file file #'neomoon-for-you--parse))
             (id (plist-get ask :id)) (ts (plist-get ask :ts)))
        (when (and (stringp id) (numberp ts) (< (- now ts) neomoon-for-you-livefix-stale)
                   (not (file-exists-p (expand-file-name id (expand-file-name "approved/" neomoon-for-you-livefix-dir)))))
          (push (list :id (format "livefix-%s" id) :kind "livefix" :error id
                      :title (format "Fix this error? %s"
                                     (truncate-string-to-width (format "%s" (or (plist-get ask :line) id)) 60 nil nil "…")))
                items))))
    (nreverse items)))

(defun neomoon-for-you--widgets ()
  "Items for the widget groups of the transcript buffers that no click answered."
  (let (items)
    (dolist (buffer (buffer-list))
      (when (buffer-local-boundp 'claude-transcript--widget-groups buffer)
        (with-current-buffer buffer
          (when (hash-table-p claude-transcript--widget-groups)
            ;; As in the focus view: any message of the user's answers what was asked before it
            (let ((after (neomoon-for-you--last-you)))
            (maphash (lambda (key widgets)
                       (unless (or (ignore-errors (claude-transcript-demo-group-p (cdr key)))
                                   (let ((from (ignore-errors (widget-get (or (widget-get (car widgets) :group) (car widgets)) :from))))
                                     (not (and (markerp from) (> from after))))
                                   (seq-some (lambda (w) (or (ignore-errors (widgetry-inert-p w))
                                                             (plist-get (widget-get w :claude-spec) :done)))
                                             widgets))
                         (push (list :id (format "widget-%s" (car key)) :kind "question"
                                     :title (format "Unanswered buttons in %s" (buffer-name buffer))
                                     :buffer (buffer-name buffer))
                               items)))
                     claude-transcript--widget-groups))))))
    (delete-dups items)))

(defvar-local neomoon-for-you--last-you nil
  "(TICK . POS): `neomoon-for-you--last-you' at `buffer-modified-tick' TICK.")

(defun neomoon-for-you--last-you ()
  "Where the user's newest message starts in the current transcript, or 1.
Searched again only when the buffer changed: the pill asks every 5 seconds."
  (neomoon-memo neomoon-for-you--last-you (buffer-modified-tick)
    (neomoon-for-you--last-you-search)))

(defun neomoon-for-you--last-you-search ()
  "`neomoon-for-you--last-you', searched now."
  (save-excursion
    (goto-char (point-max))
    (let ((m (text-property-search-backward
              'face nil (lambda (_ v) (memq 'claude-transcript-you-name (ensure-list v))))))
      (if m (prop-match-beginning m) 1))))

(defun neomoon-for-you-items ()
  "Everything waiting on the user, as plists :id :kind :title and maybe :command."
  (append
   (and (fboundp 'claude-approve--requests)
        (mapcar (lambda (r) (list :id (format "approve-%s" (alist-get 'id r)) :kind "approval"
                                  :title (format "Approve %s: %s" (alist-get 'tool r)
                                                 (truncate-string-to-width (format "%s" (or (alist-get 'summary r) "")) 60))))
                (neomoon-sched-guard 'claude-approve--requests (claude-approve--requests))))
   (and (fboundp 'claude-questions--pending)
        (mapcar (lambda (b) (list :id (format "ask-%s" (buffer-name b)) :kind "question"
                                  :title (format "Questions in %s" (buffer-name b)) :buffer (buffer-name b)))
                (neomoon-sched-guard 'claude-questions--pending (claude-questions--pending))))
   (neomoon-sched-guard 'neomoon-for-you--widgets (neomoon-for-you--widgets))
   (delq nil (list (neomoon-for-you-signin (neomoon-for-you--json neomoon-for-you-signin-file) (float-time))))
   (delq nil (list (ignore-errors (and (require 'neomoon-review nil t) (neomoon-review-for-you-item)))))
   (neomoon-sched-guard 'neomoon-for-you-livefix (neomoon-for-you-livefix))
   (neomoon-for-you-filed)))

(defun neomoon-for-you-label (n)
  "The pill's text for N items, or the empty string at 0."
  (if (> n 0) (format "%d for you" n) ""))

;;;; Acting on an item

(defvar neomoon-for-you-act-function #'neomoon-for-you-act
  "Called with an item when its button is pressed; the phone sets its own.")

(defun neomoon-for-you-button-label (item)
  "The one button of ITEM."
  (pcase (plist-get item :kind)
    ("approval" "Answer")
    ("question" "Open")
    ("signin" "Sign in")
    ("review" "Open")
    ("livefix" "Approve")
    (_ (if (plist-get item :command) "Copy command" "Open transcript"))))

(defun neomoon-for-you-act (item)
  "Do ITEM's one action on the desktop."
  (pcase (plist-get item :kind)
    ("approval" (if (fboundp 'neomoon-stage-focus) (funcall 'neomoon-stage-focus "approve") (message "Approvals are on the Stage")))
    ("question" (when-let* ((b (get-buffer (or (plist-get item :buffer) "")))) (pop-to-buffer b)))
    ("signin" (funcall 'claude-signin))
    ("review" (funcall 'neomoon-review))
    ("livefix" (require 'claude-livefix)
     (message "%s" (claude-livefix-approve (plist-get item :error)))
     (neomoon-for-you-redraw))
    (_ (if-let* ((cmd (plist-get item :command)))
           (progn (kill-new cmd) (message "Copied: %s (run it on the host)" cmd))
         (when-let* ((b (seq-find (lambda (b) (string-prefix-p "*claude" (buffer-name b))) (buffer-list))))
           (pop-to-buffer b))))))

(defun neomoon-for-you--item-text (it phone &optional narrow)
  "Insert ITEM: its own :draw, else its kind, title and its one button; PHONE
pads the button to thumb size.  NARROW (a window under 70 columns) puts the
title on a line of its own, cut to fit, and the button under it."
  (if-let* ((draw (plist-get it :draw)))
      (funcall draw)
    (let ((button (neomoon-button (neomoon-for-you-button-label it) 'secondary
                                  (lambda () (funcall neomoon-for-you-act-function it))
                                  phone))
          (kind (or (plist-get it :kind) ""))
          (cmd (plist-get it :command)))
      (if narrow
          (insert "  " (propertize kind 'face 'shadow) "\n"
                  "  " (truncate-string-to-width (or (plist-get it :title) "") 46 nil nil "…") "\n"
                  "  " button "\n")
        (insert "  " (propertize (format "%-9s" kind) 'face 'shadow)
                (plist-get it :title) "  " button "\n"))
      (when cmd
        (insert "  " (if narrow "" (make-string 9 ?\s)) "on the host: "
                (propertize (if narrow (truncate-string-to-width cmd 30 nil nil "…") cmd)
                            'face 'font-lock-constant-face)
                "\n")))))

;;;; The view: desktop and phone draw the same nodes

(defvar neomoon-for-you-model-function #'neomoon-for-you-items
  "Where the view's items come from; the phone binds its own.")

(defun neomoon-for-you--layout (items _width)
  "ITEMS as (KEY ITEM) pairs, the key its id or its place."
  (let ((i 0))
    (mapcar (lambda (it) (list (or (plist-get it :id) (format "row-%d" (cl-incf i))) it)) items)))

(defun neomoon-for-you--text (layout viewport)
  "The nodes of LAYOUT: a header, then one per item or the empty note.
VIEWPORT's :header inserts the header; :phone makes thumb buttons."
  (let ((phone (plist-get viewport :phone)) (narrow (plist-get viewport :narrow)))
    (cons (list 'header (length layout)
                (lambda () (if-let* ((h (plist-get viewport :header))) (funcall h (length layout)) (insert "\n"))))
          (if (null layout)
              (list (list 'empty 0 (propertize (or (plist-get viewport :empty) "  Nothing waits on you.\n") 'face 'shadow)))
            (mapcar (lambda (pair)
                      (let ((it (cadr pair)) (act neomoon-for-you-act-function))
                        (list (car pair)
                              ;; A :draw closure is new each time: it is not part of what changed
                              (cons (list phone narrow)
                                    (cl-loop for (k v) on it by #'cddr unless (eq k :draw) append (list k v)))
                              (lambda () (let ((neomoon-for-you-act-function act))
                                           (neomoon-for-you--item-text it phone narrow))))))
                    layout)))))

(neomoon-view-define 'for-you
  :model (lambda () (funcall neomoon-for-you-model-function))
  :layout #'neomoon-for-you--layout
  :text #'neomoon-for-you--text)

;;;; The buffer and the pill (desktop)

(defconst neomoon-for-you-buffer "*homun for you*")

(defun neomoon-for-you-redraw ()
  "Redraw the list."
  (interactive)
  (when-let* ((buffer (get-buffer neomoon-for-you-buffer)))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (neomoon-view-render 'for-you buffer
                             (list :width 80
                                   :narrow (when-let* ((w (get-buffer-window buffer t)))
                                             (< (window-width w) 70))))
        (when (fboundp 'claude-touch) (claude-touch))))))

(defvar neomoon-for-you-mode-map
  (let ((map (make-sparse-keymap)))
    (when (fboundp 'neomoon-bind-common) (neomoon-bind-common map #'neomoon-for-you-redraw))
    map))

(define-derived-mode neomoon-for-you-mode special-mode "For you"
  "What waits on you, each with its one button (RET or click); g redraws, q quits.
\\{neomoon-for-you-mode-map}"
  (setq truncate-lines t)
  (setq-local revert-buffer-function (lambda (&rest _) (neomoon-for-you-redraw)))
  (when (fboundp 'claude-header) (claude-header "For you" "RET act · gr redraw · q quit")))

;;;###autoload
(defun neomoon-for-you ()
  "Show what waits on you."
  (interactive)
  (with-current-buffer (get-buffer-create neomoon-for-you-buffer)
    (unless (derived-mode-p 'neomoon-for-you-mode) (neomoon-for-you-mode)))
  ;; In its window first: the layout depends on the window's width
  (pop-to-buffer neomoon-for-you-buffer)
  (neomoon-for-you-redraw))

(defvar neomoon-for-you--pill "" "The pill as the mode line shows it, recomputed by the clock.")
(defvar neomoon-for-you-items-function #'neomoon-for-you-items "Where the pill counts from; the phone sets its own.")

(defvar neomoon-for-you--pill-count nil "The count `neomoon-for-you--pill' was built for.")

(defun neomoon-for-you-pill-update ()
  "Recompute the pill; rebuild it and redraw the mode lines only when its count
changed."
  (let ((n (length (ignore-errors (funcall neomoon-for-you-items-function)))))
    (unless (eql n neomoon-for-you--pill-count)
      (setq neomoon-for-you--pill-count n
            neomoon-for-you--pill
            (if (> n 0) (concat " " (neomoon-button (neomoon-for-you-label n) 'chip #'neomoon-for-you
                                                    (eq system-type 'android)))
              ""))
      (force-mode-line-update t))))

(put 'neomoon-for-you--pill 'risky-local-variable t)

(defun neomoon-for-you-start ()
  "Put the pill in the mode line and recompute it every 15 seconds."
  (unless (member '(:eval neomoon-for-you--pill) global-mode-string)
    (setq global-mode-string (append (if (listp global-mode-string) global-mode-string (list global-mode-string))
                                     '((:eval neomoon-for-you--pill)))))
  (neomoon-sched-every 15 (lambda () (with-demoted-errors "for-you: %S" (neomoon-for-you-pill-update)))
                       'for-you-pill :delay 1))

(provide 'neomoon-for-you)
;;; neomoon-for-you.el ends here
