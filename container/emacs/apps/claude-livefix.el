;;; claude-livefix.el --- live guard patches for Neomoon errors, with an undo -*- lexical-binding: t -*-

;; The `livefix' service (container/services/livefix) drafts a minimal guard patch for a new
;; error, tests it in a batch Emacs and asks this file to load it: API `patch apply' (a file under
;; `claude-livefix-directory'), `patch undo' and `patch list'.  A patch holds only defun, cl-defun
;; and advice-add forms.  Each apply keeps what it replaced (the previous function, or the advice
;; to remove), so `claude-livefix-undo' restores it; a restart of the daemon drops every patch,
;; the files stay.  Nothing loads while a reload of Neomoon's files is pending.
;; The settings (off by default) are on the settings page; the service reads them live.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'seq)
(require 'subr-x)
(require 'neomoon-paths)

(defgroup claude-livefix nil "Live patches for Neomoon errors." :group 'applications)

(defcustom claude-livefix 'off
  "Whether a model may patch the running Neomoon on an error: off, ask or auto."
  :type '(choice (const off) (const ask) (const auto)) :group 'claude-livefix)
(put 'claude-livefix 'risky-local-variable t)

(defcustom claude-livefix-daily-cap 20
  "Model calls the live fixer may make a day; it pauses at the cap."
  :type 'integer :group 'claude-livefix)

(define-obsolete-variable-alias 'claude-livefix-per-hour 'claude-livefix-burst "2026-12-03")

(defcustom claude-livefix-burst 3
  "Live patches the fixer may load within `claude-livefix-burst-window' seconds."
  :type 'integer :group 'claude-livefix)

(defcustom claude-livefix-burst-window 600
  "Seconds the burst limit `claude-livefix-burst' counts over."
  :type 'integer :group 'claude-livefix)
(defvar claude-livefix-directory (neomoon-service-file "livefix/")
  "The service's directory: patches/ holds the files, state.json its ledger.")

(defvar claude-reload--timers)
(defvar read-eval)  ; not special in Emacs 31: keep the `let' in `claude-livefix--forms' dynamic
(defvar claude-livefix--applied nil
  "Alist of (ID . UNDOS): thunks that restore what the patch ID replaced.")

;; The gate is an allowlist: a patch body may call only what these lists name, and nothing on
;; them has a side effect, calls a function it is handed, or reaches outside Emacs.  fixer.py
;; mirrors the lists (a test keeps them in step); this file is the final gate before load.

(defconst claude-livefix--safe-functions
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
  "Functions a live patch may call, and `funcall' or `apply' by a quoted name.
Predicates, accessors, comparisons, pure string and number operations and
buffer reads.")

(defconst claude-livefix--limited-functions
  '((plist-get . 2) (alist-get . 3) (assoc . 2))
  "Functions a live patch may call with at most this many arguments.
A further argument would be a function they call (a predicate or a test).")

(defconst claude-livefix--safe-forms '(if when unless progn prog1 and or ignore-errors)
  "Special forms and macros whose arguments are all plain expressions.
`claude-livefix--walk' also knows `quote', `function' (of an allowed name),
`cond', `let', `let*', `setq' (of a local only), `condition-case', `pcase'
\(patterns `_', a name, a literal or quoted), `funcall' and `apply' (of the
advised function or a quoted allowed name) and `message' (literal format).")

(defconst claude-livefix--advice-how
  '(:around :before :after :override :after-until :after-while :before-until :before-while
    :filter-args :filter-return)
  "The HOW of an `advice-add' a live patch may use.")

(defconst claude-livefix--protected-prefixes
  '("claude-livefix" "claude-errwatch" "claude-approve" "claude-settings" "claude-reload"
    "claude-permission" "homun-api" "neomoon-api" "neomoon-launcher" "neomoon-service-file"
    "neomoon-slot" "neomoon-send" "neomoon-events")
  "Name prefixes of the Neomoon functions a live patch may not replace.
They cover the patch registry, the error watch, approvals, settings, reloads,
the API, the launcher and service paths other code runs from, the A/B slots,
sending and events.")

(defun claude-livefix--protected-p (sym)
  (let ((name (symbol-name sym)))
    (seq-some (lambda (p) (string-prefix-p p name)) claude-livefix--protected-prefixes)))

(defun claude-livefix--refuse (fmt &rest args)
  (throw 'claude-livefix--refused (apply #'format-message fmt args)))

(defun claude-livefix--var-p (sym)
  "Non-nil when SYM may name a local variable."
  (and (symbolp sym) sym (not (eq sym t)) (not (keywordp sym))
       (not (string-prefix-p "&" (symbol-name sym)))))

(defun claude-livefix--binding (sym)
  "SYM, when a patch may bind it: a plain name that is not a global variable."
  (unless (claude-livefix--var-p sym) (claude-livefix--refuse "Cannot bind %S" sym))
  (when (special-variable-p sym) (claude-livefix--refuse "A live patch may not bind the global %S" sym))
  sym)

(defun claude-livefix--args (args)
  "The local variables of the lambda list ARGS (names, &optional and &rest)."
  (unless (and (proper-list-p args) (seq-every-p #'symbolp args))
    (claude-livefix--refuse "The argument list must hold plain names: %S" args))
  (mapcar #'claude-livefix--binding (seq-filter #'claude-livefix--var-p args)))

(defun claude-livefix--cl-args (args target)
  "The local variables of the cl-defun lambda list ARGS; defaults are walked."
  (unless (proper-list-p args) (claude-livefix--refuse "Not an argument list: %S" args))
  (let (vars)
    (dolist (a args vars)
      (cond ((symbolp a) (when (claude-livefix--var-p a) (push (claude-livefix--binding a) vars)))
            ((and (proper-list-p a) (<= 1 (length a) 2))
             (claude-livefix--walk (cadr a) vars target nil)
             (push (claude-livefix--binding (car a)) vars))
            (t (claude-livefix--refuse "The argument list must hold names or (NAME DEFAULT): %S" a))))))

(defun claude-livefix--pattern (pat)
  "The variables the `pcase' pattern PAT binds: `_', a name, a literal or quoted."
  (cond ((eq pat '_) nil)
        ((claude-livefix--var-p pat) (list (claude-livefix--binding pat)))
        ((or (memq pat '(nil t)) (keywordp pat) (stringp pat) (numberp pat)) nil)
        ((and (eq (car-safe pat) 'quote) (proper-list-p pat) (= (length pat) 2)) nil)
        ((and (eq (car-safe pat) 'pred) (proper-list-p pat) (= (length pat) 2)
              (memq (cadr pat) claude-livefix--safe-functions))
         nil)
        (t (claude-livefix--refuse
            "A pcase pattern may only be _, a name, a literal, quoted or (pred ALLOWED): %S" pat))))

(defun claude-livefix--allowed-name-p (sym target)
  (or (memq sym claude-livefix--safe-functions) (eq sym target)))

(defun claude-livefix--callable (fn env target orig)
  "Refuse unless FN, the function of a `funcall' or `apply', is allowed.
That is ORIG, a local variable in ENV, or a quoted name allowed for TARGET."
  (unless (or (and orig (eq fn orig) (memq fn env))
              (and (memq (car-safe fn) '(quote function)) (proper-list-p fn) (= (length fn) 2)
                   (claude-livefix--allowed-name-p (cadr fn) target)))
    (claude-livefix--refuse
     "funcall and apply may only call the advised function or a quoted allowed name, not %S" fn)))

(defun claude-livefix--walk (form env target orig)
  "Refuse FORM unless it is an expression made only of what the allowlist names.
ENV holds the local variables in scope, TARGET the patched function, ORIG the
argument of an :around advice that holds the advised function."
  (cond
   ((atom form) nil)                    ; a variable read, or self-evaluating data
   ((not (proper-list-p form)) (claude-livefix--refuse "Not a proper list: %S" form))
   (t
    (let ((head (car form)) (args (cdr form)))
      (cl-flet ((body (fs &optional (e env))
                  (dolist (f fs) (claude-livefix--walk f e target orig))))
        (cond
         ((not (symbolp head)) (claude-livefix--refuse "A call must name a function: %S" head))
         ((eq head 'quote) (unless (= (length args) 1) (claude-livefix--refuse "Bad quote: %S" form)))
         ((eq head 'function)
          (unless (and (= (length args) 1) (symbolp (car args))
                       (claude-livefix--allowed-name-p (car args) target))
            (claude-livefix--refuse "#' may only name an allowed function, not %S" (car args))))
         ((memq head claude-livefix--safe-forms) (body args))
         ((eq head 'cond)
          (dolist (clause args)
            (unless (and (consp clause) (proper-list-p clause))
              (claude-livefix--refuse "Bad cond clause: %S" clause))
            (body clause)))
         ((memq head '(let let*))
          (unless (and (consp args) (proper-list-p (car args))) (claude-livefix--refuse "Bad %s: %S" head form))
          (let ((inner env))
            (dolist (b (car args))
              (when (consp b)
                (unless (and (proper-list-p b) (<= (length b) 2)) (claude-livefix--refuse "Bad binding: %S" b))
                (body (cdr b) (if (eq head 'let*) inner env)))
              (push (claude-livefix--binding (if (consp b) (car b) b)) inner))
            (body (cdr args) inner)))
         ((eq head 'setq)
          (unless (cl-evenp (length args)) (claude-livefix--refuse "Odd setq: %S" form))
          (cl-loop for (var val) on args by #'cddr
                   do (unless (and (symbolp var) (memq var env))
                        (claude-livefix--refuse "A live patch may only setq a local variable, not %S" var))
                   (body (list val))))
         ((eq head 'condition-case)
          (let ((var (car args)))
            (when var (claude-livefix--binding var))
            (body (list (cadr args)))
            (dolist (h (cddr args))
              (unless (and (consp h) (proper-list-p h)
                           (or (symbolp (car h))
                               (and (proper-list-p (car h)) (seq-every-p #'symbolp (car h)))))
                (claude-livefix--refuse "Bad handler: %S" h))
              (body (cdr h) (if var (cons var env) env)))))
         ((eq head 'pcase)
          (body (list (car args)))
          (dolist (clause (cdr args))
            (unless (and (consp clause) (proper-list-p clause))
              (claude-livefix--refuse "Bad pcase clause: %S" clause))
            (body (cdr clause) (append (claude-livefix--pattern (car clause)) env))))
         ((memq head '(funcall apply))
          (unless args (claude-livefix--refuse "%s of nothing" head))
          (claude-livefix--callable (car args) env target orig)
          (body (cdr args)))
         ((eq head 'message)
          (unless (stringp (car args)) (claude-livefix--refuse "message needs a literal format: %S" form))
          (body (cdr args)))
         ((assq head claude-livefix--limited-functions)
          (let ((most (cdr (assq head claude-livefix--limited-functions))))
            (when (> (length args) most)
              (claude-livefix--refuse "%s takes at most %d arguments in a live patch" head most)))
          (body args))
         ((claude-livefix--allowed-name-p head target) (body args))
         (t (claude-livefix--refuse "A live patch may not call %S (not on the allowlist)" head))))))))

(defun claude-livefix--body (forms env target orig)
  "Walk the body FORMS of a function in ENV for TARGET and ORIG.
A docstring and an (interactive [STRING]) lead it."
  (when (and (stringp (car forms)) (cdr forms)) (setq forms (cdr forms)))
  (when (eq (car-safe (car forms)) 'interactive)
    (unless (and (proper-list-p (car forms)) (<= (length (car forms)) 2)
                 (or (null (cdar forms)) (stringp (cadar forms))))
      (claude-livefix--refuse "interactive may only take a string: %S" (car forms)))
    (setq forms (cdr forms)))
  (dolist (f forms) (claude-livefix--walk f env target orig)))

(defun claude-livefix--advice (fn how target)
  "Refuse the advice FN (HOW, on TARGET) unless it is allowed.
It is an allowed name or a lambda within the allowlist.  In an
:around advice the lambda's first argument is the advised function."
  (let ((f (if (memq (car-safe fn) '(function quote)) (cadr fn) fn)))
    (cond ((and (symbolp f) f (memq f claude-livefix--safe-functions)) nil)
          ((and (eq (car-safe f) 'lambda) (proper-list-p f) (cdr f))
           (let ((vars (claude-livefix--args (cadr f))))
             (claude-livefix--body (cddr f) vars target (and (eq how :around) (car vars)))))
          (t (claude-livefix--refuse "The advice must be a lambda or an allowed function, not %S" fn)))))

(defun claude-livefix--check (form target)
  "Refuse FORM unless it only redefines TARGET (a symbol) within the allowlist.
FORM is a defun or cl-defun of TARGET, or an `advice-add' on \\='TARGET whose
advice is a lambda or an allowed function.  The body may only call the
functions of `claude-livefix--safe-functions' (those of
`claude-livefix--limited-functions' with few arguments) and TARGET, use the
forms `claude-livefix--walk' knows, `setq' and bind only local variables, and
`funcall' or `apply' only the advised function of an :around advice or a
quoted allowed name.  Anything else is a `user-error' naming the reason."
  (unless (and (symbolp target) (fboundp target) (not (claude-livefix--protected-p target))
               (string-match-p "\\`\\(claude\\|homun\\|neomoon\\|widgetry\\)-" (symbol-name target)))
    (user-error "Not a function a live patch may replace: %s" target))
  (let ((reason
         (catch 'claude-livefix--refused
           (unless (proper-list-p form) (claude-livefix--refuse "Not a proper list: %S" form))
           (pcase form
             (`(defun ,name ,args . ,body)
              (unless (eq name target) (claude-livefix--refuse "The patch may only redefine %s, not %S" target name))
              (claude-livefix--body body (claude-livefix--args args) target nil))
             (`(cl-defun ,name ,args . ,body)
              (unless (eq name target) (claude-livefix--refuse "The patch may only redefine %s, not %S" target name))
              (claude-livefix--body body (claude-livefix--cl-args args target) target nil))
             (`(advice-add (quote ,sym) ,how ,fn)
              (unless (eq sym target) (claude-livefix--refuse "The patch may only advise %s, not %S" target sym))
              (unless (memq how claude-livefix--advice-how) (claude-livefix--refuse "Not an advice HOW: %S" how))
              (claude-livefix--advice fn how target))
             (_ (claude-livefix--refuse "A patch holds only a defun or cl-defun of %s or an advice-add on it, not %S"
                                        target (car-safe form))))
           nil)))
    (when reason (user-error "%s" reason))))

(defun claude-livefix--file (path)
  "PATH as a patch file of `claude-livefix-directory', else an error."
  (let ((file (file-truename (expand-file-name path)))
        (root (file-truename (expand-file-name "patches/" claude-livefix-directory))))
    (unless (and (file-in-directory-p file root) (string-suffix-p ".el" file) (file-regular-p file))
      (user-error "Not a .el file in %s: %s" root path))
    file))

(defun claude-livefix--forms (file target)
  "The forms of FILE, each one checked for the function named TARGET.
Checking is by `claude-livefix--check'."
  (let ((target (intern target)))
    (with-temp-buffer
      (insert-file-contents file)
      (goto-char (point-min))
      ;; `#.' runs code at read time in an Emacs whose `read-eval' is on (it is gone
      ;; in Emacs 31, where `read' refuses it).  Never depend on the version: refuse
      ;; the text, and bind the variable dynamically (see the `defvar' above).
      (when (search-forward "#." nil t)
        (user-error "A patch may not hold the read syntax #."))
      (goto-char (point-min))
      (when (re-search-forward "#[0-9]+[=#]" nil t)
        (user-error "A patch may not hold shared structure (#N= or #N#)"))
      (goto-char (point-min))
      (let (forms (read-eval nil))
        (condition-case nil
            (while t (push (read (current-buffer)) forms))
          (end-of-file nil))
        (setq forms (nreverse forms))
        (unless forms (user-error "Empty patch"))
        (dolist (form forms) (claude-livefix--check form target))
        forms))))

(defun claude-livefix--undo-of (form)
  "A thunk that undoes FORM, taken before it is evaluated."
  (pcase form
    (`(,(or 'defun 'cl-defun) ,name . ,_)
     (let ((old (and (fboundp name) (symbol-function name))))
       (lambda () (if old (fset name old) (fmakunbound name)))))
    (`(advice-add (quote ,sym) ,_ ,fn)
     (let ((fn (eval fn t)))
       (lambda () (advice-remove sym fn))))))

(defun claude-livefix-undo (id)
  "Restore what the patch ID replaced; an error when there is no such patch."
  (let ((cell (assoc id claude-livefix--applied)))
    (unless cell (user-error "No live patch %s" id))
    (dolist (undo (cdr cell)) (funcall undo))
    (setq claude-livefix--applied (assoc-delete-all id claude-livefix--applied))
    (format "undone %s" id)))

(defun claude-livefix-apply (id path target)
  "Load the patch file PATH as the live patch ID; it may only redefine TARGET.
TARGET is a function name.  All forms are checked first.  Applying an ID again
undoes the earlier patch with that ID first."
  (when (bound-and-true-p claude-reload--timers)
    (user-error "A reload of Neomoon's files is pending"))
  (let* ((forms (claude-livefix--forms (claude-livefix--file path) target)))
    (when (assoc id claude-livefix--applied) (claude-livefix-undo id))
    (let (undos)
      (condition-case err
          (dolist (form forms)
            (push (claude-livefix--undo-of form) undos)
            (eval form t))
        (error (dolist (undo undos) (funcall undo))
               (signal (car err) (cdr err))))
      (push (cons id undos) claude-livefix--applied))
    (format "applied %s (%d forms)" id (length forms))))

(defun claude-livefix-approve (id)
  "The one click of mode ask: the service may fix the error ID."
  (unless (string-match-p "\\`[0-9a-f]\\{6\\}\\'" id) (user-error "Not an error id: %s" id))
  (let ((file (expand-file-name id (expand-file-name "approved/" claude-livefix-directory))))
    (make-directory (file-name-directory file) t)
    (write-region "" nil file)
    (format "approved %s" id)))

(defun claude-livefix-ids ()
  "The ids of the live patches, newest first."
  (mapcar #'car claude-livefix--applied))

(defun claude-livefix-calls-today ()
  "Model calls the fixer made today, from the service's ledger (0 without one)."
  (let ((file (expand-file-name "state.json" claude-livefix-directory))
        (midnight (float-time (let ((n (decode-time))) (setf (decoded-time-second n) 0 (decoded-time-minute n) 0
                                                              (decoded-time-hour n) 0)
                                    (encode-time n)))))
    (or (ignore-errors
          (with-temp-buffer
            (insert-file-contents file)
            (cl-loop for ts across (plist-get (json-parse-buffer :object-type 'plist :array-type 'array) :calls)
                     count (>= ts midnight))))
        0)))

(declare-function claude-attn-notify "claude-attn")

(defun claude-livefix-alert (text)
  "Show TEXT as a desk alert: the fixer hit a limit and left errors unrepaired."
  (require 'claude-attn)
  (claude-attn-notify text)
  "alerted")

(defun claude-livefix-description ()
  "The settings page's text for the setting: its cost and the calls made today."
  (let ((n (claude-livefix-calls-today)))
    (format "A model patches the running Neomoon when an error appears; this uses your plan's usage (Claude Haiku, Sonnet only after two failed tests). off: never. ask: one click per error. auto: on its own, at most %d patches in %d minutes and the daily cap. %d/%d today%s."
            claude-livefix-burst (/ claude-livefix-burst-window 60) n claude-livefix-daily-cap
            (if (>= n claude-livefix-daily-cap) " (paused)" ""))))

(provide 'claude-livefix)
;;; claude-livefix.el ends here
