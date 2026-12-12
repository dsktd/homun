;;; nm-api.el --- The registry of typed calls and its door -*- lexical-binding: t -*-

;; Agents and the CLI never splice Lisp into `emacsclient --eval'.  They send
;; the constant form (nm-rpc) with the call as arguments, or put the words
;; in a request on the bus, which `nm-api-serve' answers.  The first words
;; name an entry (object verb), the rest are `key value' pairs checked
;; against the registry before a handler runs.  An entry is defined by
;; `nm-api-define' in the module it acts on (P2).  A call is cut off after
;; `nm-api-timeout' seconds, its answer is capped, and the reply is one
;; string: "ok\nBODY" or "err CODE\nMESSAGE", CODE one of unknown, invalid,
;; timeout, failed, refused.  This file holds the registry, the door and the
;; entries about Emacs itself.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'seq)
(require 'subr-x)
(require 'nm-paths)

(defvar nm-api-timeout 5 "Seconds a handler may run.")
(defvar nm-api-result-max 4000 "Characters of an answer that are returned.")
(defvar nm-api--entries nil "Alist of (NAME . plist), the registry.")
(defvar nm-api--tail nil "The process that follows the bus requests.")
(define-error 'nm-api-error "API error")

(defun nm-api-register (name doc args handler)
  "Register NAME with DOC, ARGS (KEY TYPE . PROPS) and HANDLER.
TYPE is string, int, bool, symbol, enum, data or json; PROPS are
:required, :default, :choices and :max."
  (setf (alist-get name nm-api--entries nil nil #'equal)
        (list :doc doc :args args :handler handler)))

(defmacro nm-api-define (name doc args &rest body)
  "Define the entry NAME with DOC; BODY runs with each of ARGS bound."
  (declare (indent 3))
  `(nm-api-register ,name ,doc ',args (lambda ,(mapcar #'car args) ,@body)))

(defun nm-api-fail (code fmt &rest args)
  "Signal an API error CODE with the message FMT and ARGS."
  (signal 'nm-api-error (list code (apply #'format fmt args))))

(defun nm-api--coerce (key type props text)
  "TEXT as the value of TYPE for the argument KEY."
  (pcase type
    ('string text)
    ('int (unless (string-match-p "\\`-?[0-9]+\\'" text)
            (nm-api-fail 'invalid "%s: not an integer: %s" key text))
          (let ((n (string-to-number text)) (max (plist-get props :max)))
            (when (and max (> n max)) (nm-api-fail 'invalid "%s: at most %d" key max))
            n))
    ('bool (cond ((member text '("yes" "true" "t" "1" "on")) t)
                 ((member text '("no" "false" "nil" "0" "off")) nil)
                 (t (nm-api-fail 'invalid "%s: yes or no, not %s" key text))))
    ('symbol (unless (string-match-p "\\`[a-z][a-z0-9-]*\\'" text)
               (nm-api-fail 'invalid "%s: not a plain symbol: %s" key text))
             (intern text))
    ('enum (unless (member text (plist-get props :choices))
             (nm-api-fail 'invalid "%s: one of %s, not %s" key
                          (string-join (plist-get props :choices) " ") text))
           text)
    ('data (let ((form (condition-case nil (let ((read-circle nil)) (car (read-from-string text)))
                         (error (nm-api-fail 'invalid "%s: not readable data" key)))))
             (unless (nm-api--plain-p form) (nm-api-fail 'invalid "%s: data only" key))
             form))
    ('json (condition-case nil
               (json-parse-string text :object-type 'alist :array-type 'list
                                  :null-object nil :false-object :false)
             (error (nm-api-fail 'invalid "%s: not JSON" key))))
    (_ (error "Bad argument type %S" type))))

(defun nm-api--plain-p (x)
  "Non-nil when X is data: strings, numbers, symbols and lists of them."
  (cond ((or (stringp x) (numberp x) (symbolp x)) t)
        ((vectorp x) (seq-every-p #'nm-api--plain-p x))
        ((proper-list-p x) (seq-every-p #'nm-api--plain-p x))
        ((consp x) (and (nm-api--plain-p (car x)) (nm-api--plain-p (cdr x))))))

(defun nm-api--bind (entry words)
  "The handler arguments of ENTRY from the `key value' list WORDS."
  (let ((spec (plist-get entry :args)) given)
    (when (cl-oddp (length words))
      (nm-api-fail 'invalid "arguments come as key value pairs, last is %s" (car (last words))))
    (while words
      (let ((arg (assoc (intern (car words)) spec)))
        (unless arg (nm-api-fail 'invalid "unknown key %s" (car words)))
        (when (assq (car arg) given) (nm-api-fail 'invalid "key %s twice" (car words)))
        (push (cons (car arg) (nm-api--coerce (car arg) (cadr arg) (cddr arg) (cadr words)))
              given)
        (setq words (cddr words))))
    (mapcar (lambda (arg)
              (let ((hit (assq (car arg) given)))
                (cond (hit (cdr hit))
                      ((plist-get (cddr arg) :required) (nm-api-fail 'invalid "missing %s" (car arg)))
                      (t (plist-get (cddr arg) :default)))))
            spec)))

(defun nm-api--cap (value)
  "VALUE as a string of at most `nm-api-result-max' characters."
  (let* ((text (if (stringp value) (substring-no-properties value)
                 (let ((print-length 60) (print-level 5)) (prin1-to-string value))))
         (n (length text)))
    (if (> n nm-api-result-max)
        (format "%s\n[cut: %d more characters]" (substring text 0 nm-api-result-max)
                (- n nm-api-result-max))
      text)))

(defun nm-api-call (argv)
  "Run the call ARGV, a list of strings; return the reply string."
  (condition-case err
      (let* ((nm-api-result-max nm-api-result-max)
             (hit (seq-some (lambda (n)
                              (when (>= (length argv) n)
                                (let ((e (assoc (string-join (take n argv) " ") nm-api--entries)))
                                  (and e (list e (nthcdr n argv))))))
                            '(2 1)))
             (_ (unless hit (nm-api-fail 'unknown "no entry %s (api list)"
                                         (string-join (seq-take argv 2) " "))))
             (args (nm-api--bind (cdar hit) (cadr hit)))
             (gone (list 'timeout))
             (value (with-timeout (nm-api-timeout gone)
                      (apply (plist-get (cdar hit) :handler) args))))
        (when (eq value gone) (nm-api-fail 'timeout "%s took more than %d s" (caar hit) nm-api-timeout))
        (concat "ok\n" (nm-api--cap value)))
    (nm-api-error (format "err %s\n%s" (cadr err) (nth 2 err)))
    (user-error (format "err refused\n%s" (cadr err)))
    (error (format "err failed\n%s" (error-message-string err)))))

(defvar server-eval-args-left)

(defun nm-rpc ()
  "The only form the CLI evaluates: the call is in `server-eval-args-left'."
  (let ((argv (prog1 server-eval-args-left (setq server-eval-args-left nil))))
    (nm-api-call (if (and argv (seq-every-p #'stringp argv)) argv '("api" "list")))))
(defalias 'homun-rpc #'nm-rpc)

;;; The bus: requests of the rpc call for this slot's daemon

(defun nm-api--daemon ()
  "The name this daemon answers to on the bus: b for slot b, else neomacs."
  (if (equal (getenv "NEOMOON_SLOT") "b") "b" "neomacs"))

(defun nm-api--bus (&rest parts)
  "The file PARTS under the bus directory of the editor's rpc."
  (apply #'file-name-concat (nm-service-file "bus/editor/rpc") parts))

(defun nm-api--answer (line)
  "Answer the bus request LINE when it is for this daemon and still awaited."
  (let* ((m (condition-case nil (json-parse-string line :object-type 'plist :array-type 'list)
              (error nil)))
         (id (plist-get m :id)) (body (plist-get m :body)))
    (when (and m (equal (plist-get m :to) (nm-api--daemon)) (equal (plist-get m :topic) "rpc")
               (stringp id) (string-match-p "\\`[A-Za-z0-9-]+\\'" id)
               (< (- (float-time) (or (plist-get m :ts) 0)) (or (plist-get body :timeout) 25)))
      (let* ((words (plist-get body :words))
             (reply (nm-api-call (if (seq-every-p #'stringp words) words '("api" "list"))))
             (file (nm-api--bus "replies" (concat id ".json"))))
        (make-directory (file-name-directory file) t)
        (write-region (json-serialize `((id . ,(concat id "-r")) (ts . ,(floor (float-time)))
                                        (from . ,(nm-api--daemon)) (to . ,(or (plist-get m :from) ""))
                                        (topic . "rpc") (kind . "result") (reply_to . ,id)
                                        (body . ((reply . ,reply)))))
                      nil (concat file ".tmp") nil 'silent)
        (rename-file (concat file ".tmp") file t)))))

(defun nm-api-serve ()
  "Serve the registry over the bus: a registry file, and the request journal."
  (nm-api-stop)
  (let ((journal (nm-api--bus "requests.jsonl")) (acc ""))
    (make-directory (file-name-directory journal) t)
    (setq nm-api--tail
          (make-process :name "nm-api-tail" :noquery t :connection-type 'pipe
                        :command (list "tail" "-n" "0" "-F" journal)
                        :filter (lambda (_p s)
                                  (setq acc (concat acc s))
                                  (while (string-match "\n" acc)
                                    (let ((line (substring acc 0 (match-beginning 0))))
                                      (setq acc (substring acc (match-end 0)))
                                      (condition-case err (nm-api--answer line)
                                        (error (display-warning 'nm-api (error-message-string err)
                                                                :error))))))))
    (let ((reg (nm-api--bus (format "registry-%s.json" (nm-api--daemon)))))
      (write-region (json-serialize `((ts . ,(floor (float-time))) (pid . ,(emacs-pid))
                                      (daemon . ,(nm-api--daemon)) (slot . ,(or (getenv "NEOMOON_SLOT") ""))
                                      (entries . ,(vconcat (mapcar #'car nm-api--entries)))))
                    nil reg nil 'silent))
    (add-hook 'kill-emacs-hook #'nm-api-stop)))

(defun nm-api-stop ()
  "Stop serving: callers fall back to emacsclient."
  (ignore-errors (delete-file (nm-api--bus (format "registry-%s.json" (nm-api--daemon)))))
  (when (process-live-p nm-api--tail) (delete-process nm-api--tail))
  (setq nm-api--tail nil))

;;; The registry describes itself

(defun nm-api--schema (entry)
  "ENTRY, (NAME . PLIST), as an object for `api schema'."
  `((name . ,(car entry)) (doc . ,(plist-get (cdr entry) :doc))
    (args . ,(vconcat (mapcar (lambda (a)
                                (let ((p (cddr a)))
                                  `((key . ,(symbol-name (car a))) (type . ,(symbol-name (cadr a)))
                                    ,@(and (plist-get p :required) '((required . t)))
                                    ,@(and (plist-member p :default) `((default . ,(plist-get p :default))))
                                    ,@(and (plist-get p :max) `((max . ,(plist-get p :max))))
                                    ,@(and (plist-get p :choices)
                                           `((choices . ,(vconcat (plist-get p :choices))))))))
                              (plist-get (cdr entry) :args))))))

(nm-api-define "api list" "List the entries, or only those of the object named by OBJECT."
    ((object string))
  (mapconcat (lambda (e) (format "%s  %s" (car e) (car (split-string (plist-get (cdr e) :doc) "\n"))))
             (seq-filter (lambda (e) (or (null object) (string-prefix-p (concat object " ") (car e))))
                         (sort (copy-sequence nm-api--entries) (lambda (a b) (string< (car a) (car b)))))
             "\n"))

(nm-api-define "api schema" "The entries as JSON for generated clients: name, doc and args."
    ((object string))
  (setq nm-api-result-max 400000)
  (json-serialize (vconcat (mapcar #'nm-api--schema
                                   (seq-filter (lambda (e) (or (null object) (string-prefix-p (concat object " ") (car e))))
                                               (sort (copy-sequence nm-api--entries)
                                                     (lambda (a b) (string< (car a) (car b)))))))))

;;; Entries about Emacs itself

(defconst nm-api--secret "secret\\|token\\|passw\\|credential\\|auth\\|kill-ring"
  "Variables never read.")

(defun nm-api--var (name)
  "The symbol NAME, a variable that may be read or set."
  (let ((sym (intern name)))
    (when (string-match-p nm-api--secret name) (nm-api-fail 'refused "%s is never read" name))
    (unless (boundp sym) (nm-api-fail 'invalid "%s is not a variable" name))
    sym))

(defun nm-api--buffer (name)
  "The live buffer NAME, or the current one when NAME is nil."
  (if name (or (get-buffer name) (nm-api-fail 'invalid "no buffer %s" name)) (current-buffer)))

(nm-api-define "variable get" "The value of the variable NAME (in BUFFER when given), printed and capped."
    ((name string :required t) (buffer string))
  (with-current-buffer (nm-api--buffer buffer) (symbol-value (nm-api--var name))))

(nm-api-define "variable set" "Set the variable NAME of the tree (nm- prefix) to VALUE, or RESET it."
    ((name string :required t) (value data) (reset bool))
  (let ((sym (nm-api--var name)))
    (unless (string-prefix-p "nm-" name) (nm-api-fail 'refused "only nm- variables are set"))
    (if reset (set-default sym (eval (car (get sym 'standard-value)) t)) (set-default sym value))
    (symbol-value sym)))

(nm-api-define "buffer get" "With NAME: its size, mode and CHARS characters from FROM; without: the buffers."
    ((name string) (chars int :default 300) (from int :default 1) (match string) (max int :default 40))
  (if (null name)
      (mapconcat (lambda (b) (format "%s  %s" (buffer-name b) (buffer-local-value 'major-mode b)))
                 (seq-take (buffer-list) max) "\n")
    (with-current-buffer (nm-api--buffer name)
      (let ((beg (if match (save-excursion (goto-char (point-min))
                                           (if (re-search-forward match nil t) (match-beginning 0) from))
                   from)))
        (format "%d chars, %s\n%s" (buffer-size) major-mode
                (buffer-substring-no-properties (min beg (point-max)) (min (+ beg chars) (point-max))))))))

(nm-api-define "buffer props" "The text properties of buffer NAME from POS for CHARS characters."
    ((name string :required t) (pos int :default 1) (chars int :default 40))
  (with-current-buffer (nm-api--buffer name)
    (let (out (p (min pos (point-max))))
      (while (< p (min (+ pos chars) (point-max)))
        (let ((next (or (next-property-change p nil (point-max)) (point-max))))
          (push (list p next (text-properties-at p)) out)
          (setq p next)))
      (nreverse out))))

(nm-api-define "window get" "Every window of every frame: buffer, file and edges in columns and lines."
    ()
  (mapcan (lambda (f)
            (mapcar (lambda (w) (list (frame-parameter f 'name) (buffer-name (window-buffer w))
                                      (window-edges w)))
                    (window-list f 'no-minibuf)))
          (frame-list)))

(nm-api-define "face get" "The attributes a face sets."
    ((face string :required t))
  (let ((f (intern face)))
    (unless (facep f) (nm-api-fail 'invalid "no face %s" face))
    (face-all-attributes f (selected-frame))))

(nm-api-define "library check" "Is NAME a loaded feature, where is its library, what does it define."
    ((name string :required t))
  (let ((s (intern name)))
    (list :feature (featurep s) :library (locate-library name)
          :function (fboundp s) :variable (boundp s))))

(nm-api-define "daemon get" "Look at the daemon: ping (up, version, pid), probe (uptime, errors)."
    ((view string :required t) (max int :default 20))
  (pcase view
    ("ping" (list :up t :version emacs-version :pid (emacs-pid)
                  :slot (getenv "NEOMOON_SLOT") :tree "emacs-next"))
    ("probe" (list :pid (emacs-pid) :uptime (round (float-time (time-since before-init-time)))
                   :messages (with-current-buffer "*Messages*"
                               (buffer-substring-no-properties
                                (max (point-min) (- (point-max) (* 30 max))) (point-max)))))
    ("stats" (list :gcs gc-elapsed :cons gc-cons-threshold :buffers (length (buffer-list))))
    (_ (nm-api-fail 'invalid "view is ping, probe or stats"))))

(nm-api-define "load file" "Load a .el file of this tree, by name under its directory."
    ((path string :required t))
  (let ((file (expand-file-name path nm-dir)))
    (unless (string-prefix-p (expand-file-name nm-dir) file) (nm-api-fail 'refused "outside the tree"))
    (load file nil t) (format "loaded %s" file)))

(nm-api-define "mode set" "Turn the minor mode MODE on or off, in BUFFER or everywhere."
    ((mode symbol :required t) (state string :required t) (buffer string))
  (unless (and (fboundp mode) (string-prefix-p "nm-" (symbol-name mode)))
    (nm-api-fail 'invalid "%s is not a mode of the tree" mode))
  (with-current-buffer (nm-api--buffer buffer) (funcall mode (if (equal state "on") 1 -1)))
  (format "%s %s" mode state))

;;; Jobs: a batch Emacs or a command in the background, asked for later

(defvar nm-api--jobs (make-hash-table :test #'equal) "Job id to (PROCESS . BUFFER).")

(defun nm-api--job (id dir command)
  "Run COMMAND, a list, in DIR as the job ID, its output kept for a later ask."
  (let ((default-directory (file-name-as-directory (expand-file-name dir))) (buf (generate-new-buffer " *nm job*")))
    (unless (string-prefix-p (nm-root-file "") (expand-file-name dir))
      (nm-api-fail 'refused "%s is outside the workspace" dir))
    (puthash id (cons (make-process :name id :buffer buf :command command :noquery t
                                    :connection-type 'pipe)
                      buf)
             nm-api--jobs)
    id))

(defun nm-api--batch (dir args)
  "A batch Emacs in DIR with ARGS."
  (cons (expand-file-name invocation-name invocation-directory)
        (append '("-Q" "--batch" "-L" ".") (list "-L" (expand-file-name "container/emacs-next" dir)) args)))

(nm-api-define "compile result" "The run ID of compile start, ert run or compile check: running, or exit and tail."
    ((id string :required t))
  (let ((job (or (gethash id nm-api--jobs) (nm-api-fail 'invalid "no job %s" id))))
    (if (process-live-p (car job)) "running"
      (format "exit %d\n%s" (process-exit-status (car job))
              (with-current-buffer (cdr job)
                (buffer-substring-no-properties (max (point-min) (- (point-max) 1500)) (point-max)))))))

(nm-api-define "compile start" "Run COMMAND (words) in DIR in the background as the run ID."
    ((dir string :required t) (command string :required t) (id string :required t))
  (nm-api--job id dir (split-string-and-unquote command)))

(nm-api-define "compile check" "Byte-compile FILES (space separated, in one checkout) in a batch Emacs."
    ((files string :required t))
  (let ((fs (split-string files)))
    (nm-api--job (format "check-%d" (random 100000)) (file-name-directory (expand-file-name (car fs)))
                 (nm-api--batch (file-name-directory (expand-file-name (car fs)))
                                (append '("--eval" "(setq byte-compile-error-on-warn t)"
                                          "-f" "batch-byte-compile")
                                        fs)))))

(nm-api-define "ert run" "Run the ERT tests of FILE that SELECTOR picks, in a batch Emacs."
    ((file string :required t) (selector string :default "."))
  (let ((dir (locate-dominating-file (expand-file-name file) "container")))
    (nm-api--job (format "ert-%d" (random 100000)) (or dir default-directory)
                 (nm-api--batch (or dir default-directory)
                                (list "-L" (expand-file-name "tests/el-next" (or dir default-directory))
                                      "-l" (expand-file-name file)
                                      "--eval" (format "(ert-run-tests-batch-and-exit %S)" selector))))))

(provide 'nm-api)
;;; nm-api.el ends here
