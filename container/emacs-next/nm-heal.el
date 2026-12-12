;;; nm-heal.el --- Detect what goes wrong and route it as one signal -*- lexical-binding: t -*-

;; Detectors feed `nm-heal-report': errors of commands, process filters and
;; sentinels (`command-error-function'), warnings at :error (which is how
;; `nm-sched' and the views report a failed job), a flush slower than
;; `nm-heal-slow-flush', an op that is late or refused (`nm-op-signal-hook'),
;; a block or widget that does not draw (`nm-inline-signal-hook') and a
;; shim resync (the document ui/shim/ROLE).  A report counts against a
;; signature (kind, source, message with numbers blanked); the first
;; occurrence of a signature is one signal: a line in the error file, one
;; bus event `error.new', the hook `nm-heal-signal-hook' and, for a stale
;; definition, a reload of the files named by the frames.  Repeats only
;; count; the 10th, 100th ... is written again.  Byte-compiler warnings are
;; the gate's, not ours.  A guard patch (`nm-heal-patch-apply') redefines
;; one function the signal names and can be undone; ids are kept in
;; `nm-heal--patches'.  The watch turns itself off after 3 failures.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'nm-paths)
(require 'nm-state)
(require 'nm-source)
(require 'nm-reload)
(require 'nm-api)

(defcustom nm-heal-slow-flush 0.1 "Seconds a flush may take before it is a signal."
  :type 'number :group 'nm)
(defcustom nm-heal-stale-window 600
  "Seconds after a load in which an undefined function is a stale definition."
  :type 'number :group 'nm)

(defvar nm-heal-file nil "The error file, else the services' emacs/errors.jsonl.")
(defvar nm-heal-slot nil "The slot named in a record, from $NEOMOON_SLOT.")
(defvar nm-heal-signal-hook nil "Functions called with the record of a new signature.")
(defvar nm-heal-emit-function #'nm-heal--emit
  "Called with a kind and a plist to put an event on the bus.")
(defvar nm-heal--seen (make-hash-table :test #'equal) "Signature to its record.")
(defvar nm-heal--busy nil "Non-nil while the watch itself runs.")
(defvar nm-heal--failures 0 "Failures of the watch itself.")
(defvar nm-heal--on nil "Non-nil while the detectors are installed.")
(defvar nm-heal-patch-check-functions nil
  "Called with each form of a patch and the target symbol.
A `user-error' refuses the patch.")
(defvar nm-heal--patches nil "The live patches, each (ID TARGET UNDO-FUNCTION), newest first.")
(defvar nm-heal--previous-error-function nil "The error function we replaced.")
(defvar nm-heal--last-load nil "When the reload last loaded a file, or nil.")

(defun nm-heal--file ()
  "Where records go."
  (or nm-heal-file (nm-service-file "emacs/errors.jsonl")))

(defun nm-heal--norm (text)
  "TEXT with numbers, addresses and object printouts blanked."
  (replace-regexp-in-string
   "#<[^>]*>\\|0x[0-9a-f]+\\|[0-9]+" "N" (replace-regexp-in-string "\n" " " text)))

(defun nm-heal-signature (kind source message)
  "The 8-character signature of KIND, SOURCE and MESSAGE."
  (substring (md5 (format "%s|%s|%s" kind source (nm-heal--norm message))) 0 8))

(defun nm-heal--emit (kind data)
  "Put the bus event KIND with DATA, a plist, on the log (never signals)."
  (ignore-errors
    (let ((proc (make-process :name "nm-heal-emit" :noquery t :connection-type 'pipe
                              :command (list "homund" "events" "emit" "-")
                              :stderr nil :buffer nil)))
      (process-send-string proc (json-serialize `(:src "editor" :kind ,kind
                                                  :key ,(or (plist-get data :id) "")
                                                  :data ,data)))
      (process-send-eof proc))))

(defun nm-heal--append (rec)
  "Append the record REC to the error file as one JSON line."
  (let ((file (nm-heal--file)))
    (make-directory (file-name-directory file) t)
    (let ((coding-system-for-write 'utf-8))
      (write-region (concat (json-serialize rec) "\n") nil file t 'silent))))

(defun nm-heal--stale-files (message frames)
  "The files of this tree that FRAMES name, when MESSAGE is a stale definition."
  (when (string-match-p "void-function\\|wrong-number-of-arguments\\|Symbol.s function"
                        message)
    (delq nil (mapcar (lambda (f) (let ((s (and (symbolp f) (fboundp f)
                                                (symbol-file f 'defun))))
                                    (and s (string-prefix-p nm-dir s)
                                         (concat (file-name-sans-extension s) ".el"))))
                      (cons (and (string-match "\\(nm-[^ )]+\\)" message)
                                 (intern (match-string 1 message)))
                            frames)))))

(defun nm-heal--route (sig rec message frames)
  "Hand the new signature SIG, record REC, to the hook, the bus and a reload."
  (run-hook-with-args 'nm-heal-signal-hook rec)
  (funcall nm-heal-emit-function "error.new"
           (list :id sig :kind (format "%s" (plist-get rec :kind))
                     :source (format "%s" (plist-get rec :source))))
  (let ((files (and nm-heal--last-load
                    (< (- (float-time) nm-heal--last-load) nm-heal-stale-window)
                    (nm-heal--stale-files message frames))))
    (when files (nm-reload (delete-dups files)))))

(defun nm-heal-report (kind source message &optional frames)
  "Count one occurrence of KIND at SOURCE with MESSAGE and FRAMES (symbols).
The first of a signature is routed; the record is returned."
  (unless nm-heal--busy
    (let ((nm-heal--busy t) sig rec)
      (condition-case err
          (progn
            (setq sig (nm-heal-signature kind source message)
                  rec (gethash sig nm-heal--seen))
            (let ((n (1+ (or (plist-get rec :count) 0))))
              (setq rec (list :id sig :kind kind :source source :message message
                              :count n :first (or (plist-get rec :first) (float-time))
                              :last (float-time)))
              (puthash sig rec nm-heal--seen)
              (when (or (= n 1) (and (> n 1) (= n (expt 10 (floor (log n 10))))))
                (nm-heal--append
                 `((ts . ,(format-time-string "%FT%T%z")) (kind . ,(format "%s" kind))
                   (source . ,(format "%s" source)) (message . ,message)
                   (count . ,n) (id . ,sig) (slot . ,(or nm-heal-slot ""))
                   (frames . ,(vconcat (mapcar (lambda (f) (format "%s" f))
                                               (seq-take frames 8)))))))
              (when (= n 1) (nm-heal--route sig rec message frames))
              rec))
        (error (when (>= (cl-incf nm-heal--failures) 3) (nm-heal-stop)
                       (message "nm-heal: off after 3 failures: %s" (error-message-string err)))
               nil)))))

;;; Detectors

(defun nm-heal--frames ()
  "The function symbols of the backtrace, innermost first."
  (let (out (i 0))
    (catch 'done
      (mapbacktrace (lambda (_e fn &rest _) (when (symbolp fn) (push fn out))
                      (when (> (cl-incf i) 30) (throw 'done nil)))))
    (nreverse out)))

(defun nm-heal-user-input-p (data context)
  "Non-nil when the error DATA of CONTEXT is the user's input, not a bug.
A quit is C-g; a read-only error or a stray input event from a command the
user ran (CONTEXT empty) is a refused edit.  So is a `user-error', a
`mark-inactive' and the plain error of an empty kill ring.  The same errors of
a timer or a process filter are real."
  (or (memq (car-safe data) '(quit minibuffer-quit))
      (and (memq (car-safe data) '(text-read-only buffer-read-only
                                    beginning-of-buffer end-of-buffer
                                    user-error mark-inactive))
           (member context '(nil "")))
      (and (member context '(nil ""))
           (equal (error-message-string data) "Kill ring is empty"))
      (string-match-p "Non-character input-event" (error-message-string data))))

(defun nm-heal--command-error (data context caller)
  "Report the error DATA of CONTEXT, then let the normal handler show it."
  (unless (nm-heal-user-input-p data context)
    (nm-heal-report 'error (or this-command context "command")
                    (error-message-string data) (nm-heal--frames)))
  (funcall (or nm-heal--previous-error-function #'command-error-default-function)
           data context caller))

(defun nm-heal--warning (type message &optional level &rest _)
  "Report a warning of TYPE at :error or worse, except the compiler's."
  (when (and (eq level :error) (not (memq (if (consp type) (car type) type)
                                          '(bytecomp comp))))
    (nm-heal-report 'warning type (format "%s" message))))

(defun nm-heal--flush (orig &rest args)
  "Run ORIG, the flush, and report it when it is slower than allowed."
  (let ((start (float-time)))
    (prog1 (apply orig args)
      (let ((took (- (float-time) start)))
        (when (> took nm-heal-slow-flush)
          (nm-heal-report 'slow-flush "nm-state-flush"
                          (format "a flush took %d ms" (round (* 1000 took)))))))))

(defun nm-heal--op (kind rec)
  "An op is late or failed (KIND): report it with its text left out."
  (nm-heal-report (intern (format "op-%s" kind)) (alist-get 'op rec)
                  (format "op %s %s" (alist-get 'op rec) (or (alist-get 'error rec) kind))))

(defun nm-heal--inline (kind detail)
  "A block or widget of KIND does not draw, for DETAIL."
  (nm-heal-report 'unhandled kind detail))

(defun nm-heal--resync (paths)
  "A shim link document in PATHS changed: report a new resync."
  (dolist (p paths)
    (when (string-prefix-p "ui/shim/" (car p))
      (let* ((why (nm-get (car p) 'why)) (n (or (nm-get (car p) 'resyncs) 0)))
        (when (and (stringp why) (string-prefix-p "resync" why) (> n 0))
          (nm-heal-report 'resync (car p) why))))))

(defvar nm-heal--sub nil "The subscription to the shim link documents.")
(defvar nm-op-signal-hook)
(defvar nm-inline-signal-hook)

(defun nm-heal-start ()
  "Install the detectors."
  (unless nm-heal--on
    (setq nm-heal--on t nm-heal--failures 0
          nm-heal-slot (or nm-heal-slot (getenv "NEOMOON_SLOT"))
          nm-heal--previous-error-function command-error-function
          command-error-function #'nm-heal--command-error)
    (advice-add 'display-warning :after #'nm-heal--warning)
    (advice-add 'nm-state-flush :around #'nm-heal--flush)
    (add-hook 'nm-op-signal-hook #'nm-heal--op)
    (add-hook 'nm-inline-signal-hook #'nm-heal--inline)
    (add-hook 'nm-reload-hook #'nm-heal--loaded)
    (setq nm-heal--sub (nm-subscribe nil #'nm-heal--resync))
    (nm-heal--emit "editor.start" (list :slot (or nm-heal-slot "")))))

(defun nm-heal-stop ()
  "Remove the detectors."
  (when nm-heal--on
    (setq nm-heal--on nil command-error-function
          (if (eq command-error-function #'nm-heal--command-error)
              nm-heal--previous-error-function command-error-function))
    (advice-remove 'display-warning #'nm-heal--warning)
    (advice-remove 'nm-state-flush #'nm-heal--flush)
    (remove-hook 'nm-op-signal-hook #'nm-heal--op)
    (remove-hook 'nm-inline-signal-hook #'nm-heal--inline)
    (remove-hook 'nm-reload-hook #'nm-heal--loaded)
    (when nm-heal--sub (nm-unsubscribe nm-heal--sub) (setq nm-heal--sub nil))))

(defun nm-heal--loaded (files)
  "Note that FILES were loaded now."
  (when files (setq nm-heal--last-load (float-time))))

(defun nm-heal-list (&optional limit)
  "The signatures seen, newest first, at most LIMIT of them, as plists."
  (seq-take (sort (hash-table-values nm-heal--seen)
                  (lambda (a b) (> (plist-get a :last) (plist-get b :last))))
            (or limit 20)))

;;; Guard patches

(defun nm-heal--patch-forms (file target)
  "The forms of the patch FILE, refused unless each defines or advises TARGET only."
  (let ((forms (nm-source-forms file)) (name (intern target)))
    (unless forms (user-error "Empty patch"))
    (dolist (form forms)
      (unless (pcase form
                (`(,(or 'defun 'cl-defun) ,(pred (eq name)) . ,_) t)
                (`(advice-add ',(pred (eq name)) . ,_) t))
        (user-error "A patch may only define or advise %s: %S" target (car-safe form)))
      (run-hook-with-args 'nm-heal-patch-check-functions form name))
    forms))

(defun nm-heal-patch-apply (id file target)
  "Load FILE as the live patch ID, which may only redefine TARGET."
  (when (assoc id nm-heal--patches) (user-error "Patch %s is live" id))
  (unless (string-prefix-p "nm-" target) (user-error "Not a function of the tree"))
  (nm-heal--patch-forms file target)
  (let* ((sym (intern target)) (old (and (fboundp sym) (symbol-function sym))))
    (load file nil t t)
    (push (list id target (lambda () (when old (fset sym old)))) nm-heal--patches)
    (nm-reload--redraw)
    id))

(defun nm-heal-patch-undo (id)
  "Restore what the live patch ID replaced."
  (let ((p (or (assoc id nm-heal--patches) (user-error "No live patch %s" id))))
    (funcall (nth 2 p))
    (setq nm-heal--patches (delq p nm-heal--patches))
    (nm-reload--redraw)
    id))

(defun nm-heal-patch-ids ()
  "The ids of the live patches, newest first."
  (mapcar #'car nm-heal--patches))

(defun nm-heal--refuse (thunk)
  "The value of THUNK; a refused patch is an API error."
  (condition-case err (funcall thunk)
    (user-error (nm-api-fail 'refused "%s" (cadr err)))
    (file-error (nm-api-fail 'invalid "%s" (error-message-string err)))))

(nm-api-define "errors list" "The recent signatures (id, kind, source, message, count), newest first."
    ((limit int :default 20 :max 200))
  (json-serialize
   (vconcat (mapcar (lambda (r) `((id . ,(plist-get r :id)) (kind . ,(format "%s" (plist-get r :kind)))
                                  (source . ,(format "%s" (plist-get r :source)))
                                  (message . ,(plist-get r :message)) (count . ,(plist-get r :count))))
                    (nm-heal-list limit)))))

(nm-api-define "errors triage" "Write the triage record of a live hotfix into the error watch's store."
    ((symptom string :required t) (observation string :required t)
     (state string :default "workaround") (patch string) (undo string)
     (cause string) (files json) (agent string :default "hotfix") (id string))
  (unless (member state '("workaround" "triaged")) (nm-api-fail 'invalid "state is workaround or triaged"))
  (with-temp-buffer
    (insert (json-serialize `((symptom . ,symptom) (observation . ,observation) (state . ,state)
                              (patch . ,(or patch "")) (undo . ,(or undo "")) (cause . ,(or cause ""))
                              (files . ,(vconcat files)) (agent . ,agent) (id . ,(or id "")))))
    (unless (zerop (call-process-region (point-min) (point-max) "python3" t t nil "-I"
                                        (nm-service-file "errwatch/watch.py") "hotfix"))
      (nm-api-fail 'failed "%s" (string-trim (buffer-string))))
    (json-serialize `((id . ,(string-trim (buffer-string)))))))

(nm-api-define "patch apply""Load the guard patch PATH as the live patch ID; it may only redefine TARGET."
    ((id string :required t) (path string :required t) (target string :required t))
  (nm-heal--emit "patch.apply" (list :id id :target target))
  (nm-heal--refuse (lambda () (nm-heal-patch-apply id path target))))

(nm-api-define "patch undo" "Restore what the live patch ID replaced."
    ((id string :required t))
  (nm-heal--emit "patch.rollback" (list :id id))
  (nm-heal--refuse (lambda () (nm-heal-patch-undo id))))

(nm-api-define "patch list" "The ids of the live patches, newest first, as JSON."
    ()
  (json-serialize (vconcat (nm-heal-patch-ids))))

(nm-api-define "patch approve" "Mode ask: let the live fixer work on the error ID."
    ((id string :required t))
  (unless (string-match-p "\\`[0-9a-f]\\{6\\}\\'" id) (nm-api-fail 'invalid "not an error id: %s" id))
  (let ((file (nm-service-file (concat "livefix/approved/" id))))
    (make-directory (file-name-directory file) t)
    (write-region "" nil file nil 'silent))
  (nm-heal--emit "patch.approve" (list :id id))
  id)

(nm-api-define "patch alert" "Show TEXT as an alert: the live fixer hit a limit."
    ((text string :required t))
  (display-warning 'nm-heal text :warning)
  text)

(provide 'nm-heal)
;;; nm-heal.el ends here
