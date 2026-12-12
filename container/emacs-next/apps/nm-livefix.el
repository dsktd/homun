;;; nm-livefix.el --- Live guard patches for errors: the allowlist gate and the timeline -*- lexical-binding: t -*-

;; The `livefix' service (container/services/livefix) drafts a minimal guard
;; patch for a new error, tests it and asks `nm-heal' to load it (API
;; `patch apply', `patch undo', `patch list'; `patch approve' is the one
;; click of mode ask).  This app adds what the loading must not do without:
;;
;; - the gate: a patch body may call only what `nm-livefix--safe' names (no
;;   side effect, no function it is handed, nothing outside Emacs), may bind
;;   and `setq' only locals and may not replace a protected function.
;;   fixer.py mirrors the lists; this is the final gate before the load.  It
;;   joins `nm-heal-patch-check-functions'.
;; - the settings of the fixer (`nm-livefix', off by default), which the
;;   service reads from the saved settings.
;; - the view `livefix': the limits and one line per error the fixer
;;   handled, newest first, read from the service's directory into the
;;   document "livefix" (P1).  u undoes the patch of the line, RET opens its
;;   request or patch file, g reads again.  Filing a tracker issue from a
;;   row is not ported: the board's queue does that.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'nm-paths)
(require 'nm-state)
(require 'nm-source)
(require 'nm-view)
(require 'nm-region)
(require 'nm-theme)
(require 'nm-heal)
(require 'nm-apps)

(defcustom nm-livefix 'off
  "Whether a model may patch the running editor on an error: off, ask or auto."
  :type '(choice (const off) (const ask) (const auto)) :group 'nm)
(put 'nm-livefix 'risky-local-variable t)
(defcustom nm-livefix-daily-cap 20 "Model calls the live fixer may make a day; it pauses at the cap."
  :type 'integer :group 'nm)
(defcustom nm-livefix-burst 3 "Live patches the fixer may load within `nm-livefix-burst-window'."
  :type 'integer :group 'nm)
(defcustom nm-livefix-burst-window 600 "Seconds the burst limit `nm-livefix-burst' counts over."
  :type 'integer :group 'nm)

;;; The gate

(defconst nm-livefix--safe
  '(null not consp listp atom stringp numberp integerp natnump zerop symbolp keywordp booleanp
    vectorp sequencep characterp hash-table-p markerp bufferp buffer-live-p windowp window-live-p
    framep frame-live-p fboundp boundp string-empty-p
    car cdr car-safe cdr-safe caar cadr cdar cddr nth nthcdr elt aref gethash assq memq member
    length safe-length
    eq eql equal = /= < > <= >= string= string-equal string< string-prefix-p string-suffix-p
    concat substring upcase downcase format number-to-string string-to-number
    + - * / 1+ 1- abs mod min max list cons
    current-buffer buffer-name buffer-file-name get-buffer buffer-substring-no-properties
    point point-min point-max selected-window window-buffer ignore identity)
  "Functions a patch may call, and `funcall' or `apply' by a quoted name.")

(defconst nm-livefix--limited '((plist-get . 2) (alist-get . 3) (assoc . 2))
  "Functions a patch may call with at most this many arguments.
More would be a function.")

(defconst nm-livefix--plain '(if when unless progn prog1 and or ignore-errors)
  "Forms whose arguments are all plain expressions.")

(defconst nm-livefix--how '(:around :before :after :override :after-until :after-while
                            :before-until :before-while :filter-args :filter-return)
  "The HOW of an `advice-add' a patch may use.")

(defconst nm-livefix--protected
  '("nm-livefix" "nm-heal" "nm-api" "nm-reload" "nm-settings" "nm-approve" "nm-state"
    "nm-transport" "nm-paths" "nm-shim" "nm-sched" "nm-op")
  "Name prefixes of the functions a patch may not replace.")

(defun nm-livefix--var (sym)
  "SYM, when a patch may bind it: a plain name that is not a global variable."
  (unless (and (symbolp sym) sym (not (eq sym t)) (not (keywordp sym)) (not (special-variable-p sym)))
    (user-error "A live patch may not bind %S" sym))
  sym)

(defun nm-livefix--names (args)
  "The local variables of the lambda list ARGS (&optional and &rest left out)."
  (unless (and (proper-list-p args) (seq-every-p #'symbolp args))
    (user-error "The argument list must hold plain names: %S" args))
  (mapcar #'nm-livefix--var (seq-remove (lambda (a) (string-prefix-p "&" (symbol-name a))) args)))

(defun nm-livefix--pattern (pat)
  "The variables the `pcase' pattern PAT binds.
PAT may be `_', a name, a literal, quoted or (pred ALLOWED)."
  (cond ((eq pat '_) nil)
        ((and (symbolp pat) pat (not (eq pat t)) (not (keywordp pat))) (list (nm-livefix--var pat)))
        ((or (memq pat '(nil t)) (keywordp pat) (stringp pat) (numberp pat)) nil)
        ((and (eq (car-safe pat) 'quote) (proper-list-p pat) (= (length pat) 2)) nil)
        ((and (eq (car-safe pat) 'pred) (proper-list-p pat) (= (length pat) 2)
              (memq (cadr pat) nm-livefix--safe))
         nil)
        (t (user-error "A pcase pattern may only be _, a name, a literal, quoted or (pred ALLOWED): %S" pat))))

(defun nm-livefix--allowed (sym target)
  (or (memq sym nm-livefix--safe) (eq sym target)))

(defun nm-livefix--walk (form env target orig)
  "Refuse FORM unless it is an expression of what the allowlist names.
ENV holds the local variables in scope, TARGET the patched function, ORIG the
argument of an :around advice that holds the advised function."
  (cond
   ((atom form) nil)
   ((not (proper-list-p form)) (user-error "Not a proper list: %S" form))
   (t
    (let ((head (car form)) (args (cdr form)))
      (cl-flet ((body (fs &optional (e env)) (dolist (f fs) (nm-livefix--walk f e target orig))))
        (cond
         ((not (symbolp head)) (user-error "A call must name a function: %S" head))
         ((eq head 'quote) (unless (= (length args) 1) (user-error "Bad quote: %S" form)))
         ((eq head 'function)
          (unless (and (= (length args) 1) (symbolp (car args)) (nm-livefix--allowed (car args) target))
            (user-error "#' may only name an allowed function, not %S" (car args))))
         ((memq head nm-livefix--plain) (body args))
         ((eq head 'cond)
          (dolist (clause args)
            (unless (and (consp clause) (proper-list-p clause)) (user-error "Bad cond clause: %S" clause))
            (body clause)))
         ((memq head '(let let*))
          (unless (and (consp args) (proper-list-p (car args))) (user-error "Bad %s: %S" head form))
          (let ((inner env))
            (dolist (b (car args))
              (when (consp b)
                (unless (and (proper-list-p b) (<= (length b) 2)) (user-error "Bad binding: %S" b))
                (body (cdr b) (if (eq head 'let*) inner env)))
              (push (nm-livefix--var (if (consp b) (car b) b)) inner))
            (body (cdr args) inner)))
         ((eq head 'setq)
          (unless (cl-evenp (length args)) (user-error "Odd setq: %S" form))
          (cl-loop for (var val) on args by #'cddr
                   do (unless (and (symbolp var) (memq var env))
                        (user-error "A live patch may only setq a local variable, not %S" var))
                   (body (list val))))
         ((eq head 'condition-case)
          (let ((var (car args)))
            (when var (nm-livefix--var var))
            (body (list (cadr args)))
            (dolist (h (cddr args))
              (unless (and (consp h) (proper-list-p h)
                           (or (symbolp (car h)) (and (proper-list-p (car h)) (seq-every-p #'symbolp (car h)))))
                (user-error "Bad handler: %S" h))
              (body (cdr h) (if var (cons var env) env)))))
         ((eq head 'pcase)
          (body (list (car args)))
          (dolist (clause (cdr args))
            (unless (and (consp clause) (proper-list-p clause)) (user-error "Bad pcase clause: %S" clause))
            (body (cdr clause) (append (nm-livefix--pattern (car clause)) env))))
         ((memq head '(funcall apply))
          (let ((fn (car args)))
            (unless (or (and orig (eq fn orig) (memq fn env))
                        (and (memq (car-safe fn) '(quote function)) (proper-list-p fn) (= (length fn) 2)
                             (nm-livefix--allowed (cadr fn) target)))
              (user-error "funcall and apply may only call the advised function or a quoted allowed name, not %S" fn)))
          (body (cdr args)))
         ((eq head 'message)
          (unless (stringp (car args)) (user-error "message needs a literal format: %S" form))
          (body (cdr args)))
         ((assq head nm-livefix--limited)
          (when (> (length args) (cdr (assq head nm-livefix--limited)))
            (user-error "%s takes at most %d arguments in a live patch" head
                        (cdr (assq head nm-livefix--limited))))
          (body args))
         ((nm-livefix--allowed head target) (body args))
         (t (user-error "A live patch may not call %S (not on the allowlist)" head))))))))

(defun nm-livefix--body (forms env target orig)
  "Walk the body FORMS of a function.
A docstring and an (interactive [STRING]) may lead it."
  (when (and (stringp (car forms)) (cdr forms)) (setq forms (cdr forms)))
  (when (eq (car-safe (car forms)) 'interactive)
    (unless (and (proper-list-p (car forms)) (<= (length (car forms)) 2)
                 (or (null (cdar forms)) (stringp (cadar forms))))
      (user-error "interactive may only take a string: %S" (car forms)))
    (setq forms (cdr forms)))
  (dolist (f forms) (nm-livefix--walk f env target orig)))

(defun nm-livefix-check (form target)
  "Refuse patch FORM unless it only redefines or advises TARGET.
It must stay within the allowlist.
A defun, a cl-defun or an `advice-add' whose advice is a lambda or an allowed
function; a protected function is never replaced."
  (when (seq-some (lambda (p) (string-prefix-p p (symbol-name target))) nm-livefix--protected)
    (user-error "Not a function a live patch may replace: %s" target))
  (pcase form
    (`(,(or 'defun 'cl-defun) ,(and name (guard (not (eq name target)))) . ,_)
     (user-error "The patch may only redefine %s, not %S" target name))
    (`(advice-add ',(and sym (guard (not (eq sym target)))) . ,_)
     (user-error "The patch may only advise %s, not %S" target sym))
    (`(,(or 'defun 'cl-defun) ,_ ,args . ,body)
     (nm-livefix--body body
                       (if (eq (car form) 'defun) (nm-livefix--names args)
                         ;; cl-defun: a name, or (NAME DEFAULT) with the default walked
                         (mapcar (lambda (a)
                                   (if (consp a)
                                       (progn (unless (<= 1 (length a) 2) (user-error "Bad argument: %S" a))
                                              (nm-livefix--walk (cadr a) nil target nil)
                                              (nm-livefix--var (car a)))
                                     (and (not (string-prefix-p "&" (symbol-name a))) (nm-livefix--var a))))
                                 args))
                       target nil))
    (`(advice-add ',_ ,how ,fn)
     (unless (memq how nm-livefix--how) (user-error "Not an advice HOW: %S" how))
     (let ((f (if (memq (car-safe fn) '(function quote)) (cadr fn) fn)))
       (cond ((and (symbolp f) f (memq f nm-livefix--safe)) nil)
             ((and (eq (car-safe f) 'lambda) (proper-list-p f) (cdr f))
              (let ((vars (nm-livefix--names (cadr f))))
                (nm-livefix--body (cddr f) vars target (and (eq how :around) (car vars)))))
             (t (user-error "The advice must be a lambda or an allowed function, not %S" fn)))))
    (_ (user-error "A patch holds only a defun or cl-defun of %s or an advice-add on it" target))))

(add-hook 'nm-heal-patch-check-functions #'nm-livefix-check)

;;; The timeline

(defun nm-livefix--dir () (nm-service-file "livefix"))

(defun nm-livefix--json (name)
  "The JSON file NAME of the service's directory, or nil when missing or broken."
  (let ((file (expand-file-name name (nm-livefix--dir))))
    (and (file-readable-p file) (condition-case nil (nm-source--json file) (error nil)))))

(defun nm-livefix--request-error (id)
  "The error line of the request file of ID, or nil."
  (let ((file (expand-file-name (concat "requests/" id ".md") (nm-livefix--dir))))
    (when (file-readable-p file)
      (let ((text (nm-source-text file)))
        (and (string-match "^- error: \\(.*\\)$" text) (match-string 1 text))))))

(defun nm-livefix--read (_dir)
  "The document \"livefix\": status, ledger and one row per error handled."
  (let* ((state (nm-livefix--json "state.json")) (status (nm-livefix--json "status.json"))
         (patches (alist-get 'patches state)) (done (alist-get 'done state))
         (ids (delete-dups (append (mapcar (lambda (p) (alist-get 'id p)) patches)
                                   (mapcar (lambda (c) (symbol-name (car c))) done)))))
    `((limit . ,(alist-get 'state status "ok"))
      (skipped . ,(alist-get 'skipped status 0)) (until . ,(alist-get 'until status 0))
      (calls . ,(length (alist-get 'calls state)))
      (stamps . ,(mapcar (lambda (p) (alist-get 'ts p 0)) patches))
      (rows . ,(sort
                (mapcar
                 (lambda (id)
                   (let* ((p (seq-find (lambda (x) (equal (alist-get 'id x) id)) patches))
                          (ctx (nm-livefix--json (concat "context/" id ".json")))
                          (out (alist-get 'outcome ctx)))
                     `((id . ,id) (ts . ,(or (alist-get 'ts p) (alist-get 'ts ctx) 0))
                       (error . ,(or (nm-livefix--request-error id) (alist-get 'file p) ""))
                       (model . ,(or (alist-get 'model p) ""))
                       (patch . ,(or (alist-get 'patch p) (alist-get 'patch out) ""))
                       (outcome . ,(or (alist-get 'state out) (alist-get (intern id) done) "pending")))))
                 ids)
                (lambda (a b) (> (alist-get 'ts a) (alist-get 'ts b))))))))

(defun nm-livefix--bar (n max)
  "A text bar of ten cells, N out of MAX."
  (let ((fill (if (> max 0) (min 10 (round (* 10 (/ (float n) max)))) 0)))
    (concat "[" (make-string fill ?█) (make-string (- 10 fill) ?░) "]")))

(defun nm-livefix--nodes (_arg)
  "The lines of the view: the limits, then one per error handled."
  (let* ((doc (nm-get "livefix"))
         (recent (cl-count-if (lambda (ts) (< (- (float-time) ts) nm-livefix-burst-window))
                              (alist-get 'stamps doc)))
         (calls (alist-get 'calls doc 0)))
    `(("mode" . ,(format "mode %s   limit %s%s" nm-livefix (alist-get 'limit doc "ok")
                         (if (equal (alist-get 'limit doc "ok") "ok") ""
                           (format " (%d skipped, until %s)" (alist-get 'skipped doc)
                                   (format-time-string "%H:%M" (alist-get 'until doc))))))
      ("burst" . ,(format "burst %s %d/%d in %d min" (nm-livefix--bar recent nm-livefix-burst)
                          recent nm-livefix-burst (/ nm-livefix-burst-window 60)))
      ("daily" . ,(format "daily %s %d/%d" (nm-livefix--bar calls nm-livefix-daily-cap)
                          calls nm-livefix-daily-cap))
      ,@(mapcar (lambda (r) (cons (alist-get 'id r) r)) (alist-get 'rows doc)))))

(defun nm-livefix--draw (data _arg)
  "The text of a node: a header line, or the row DATA."
  (if (stringp data) (propertize (concat data "\n") 'face 'nm-time)
    (let-alist data
      (format "%s %-7s %-7s %-11s %s%s\n"
              (if (> .ts 0) (format-time-string "%H:%M" .ts) "--:--") .id .model .outcome
              (truncate-string-to-width .error 70 nil nil "…")
              (if (string-empty-p .patch) "" (concat "  " (file-name-nondirectory .patch)))))))

(defun nm-livefix--row ()
  (let ((key (nm-view-key-at)))
    (or (seq-find (lambda (r) (equal (alist-get 'id r) key)) (nm-get "livefix" 'rows))
        (user-error "No row here"))))

(defun nm-livefix-undo ()
  "Undo the patch of the row at point."
  (interactive)
  (let ((id (alist-get 'id (nm-livefix--row))))
    (when (yes-or-no-p (format "Undo live patch %s? " id))
      (message "undone %s" (nm-heal-patch-undo id))
      (nm-heal--emit "patch.rollback" (list :id id)))))

(defun nm-livefix-open ()
  "Open the request of the row at point, else its patch file."
  (interactive)
  (let* ((r (nm-livefix--row))
         (req (expand-file-name (concat "requests/" (alist-get 'id r) ".md") (nm-livefix--dir)))
         (file (cond ((file-readable-p req) req) ((file-readable-p (alist-get 'patch r)) (alist-get 'patch r)))))
    (find-file-other-window (or file (user-error "No request or patch file for %s" (alist-get 'id r))))))

(defun nm-livefix-refresh ()
  "Read the service's files again."
  (interactive)
  (nm-source-watch "livefix"))

(nm-defview livefix
  :reads '(("livefix"))
  :nodes #'nm-livefix--nodes
  :draw #'nm-livefix--draw
  :keys (define-keymap "g" #'nm-livefix-refresh "u" #'nm-livefix-undo "RET" #'nm-livefix-open))

(defun nm-livefix ()
  "Show the live fixer's timeline in the stage region."
  (interactive)
  (nm-region-pin 'stage 'livefix))

(nm-app nm-livefix
  :commands ((nm-livefix "F" "tools" stage))
  :sources (("livefix" nm-livefix--dir nm-livefix--read))
  :points ((nm-start-hook . nm-livefix-refresh)))

(provide 'nm-livefix)
;;; nm-livefix.el ends here
