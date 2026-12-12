;;; nm-doctor.el --- The health checks as a stage scene; the daemon's probe -*- lexical-binding: t -*-

;; `nm-doctor' runs the checks (`neomoon-doctor json', through `nm-proc')
;; and shows the answer as the scene `doctor' of the stage (lifetime
;; system): a line of counts, then every check that is not ok with its
;; status, its facts and the one line of what to do.  A check that is ok
;; is only counted (P12).  The scene is data like any other scene, so the
;; manager can read it with the stage's entries.  The checks are run when
;; the command is, and never on a timer (P9); a run that fails or does not
;; answer in time is the scene's first line (P4).
;;
;; The daemon's own facts (`nm-doctor-probe': pid, uptime, the roles it
;; follows, the error signatures of `nm-heal') go to the script in
;; $NEOMOON_DOCTOR_PROBE, so the script does not call back into the editor
;; that is waiting for it.  Any other caller gets them from the API entry
;; `doctor probe'; `doctor get' answers the last run as lines.  The old
;; page's Restart and Open buttons are not ported: a press on a scene's
;; widget goes to the manager, and a restart is the host's.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'nm-proc)
(require 'nm-source)
(require 'nm-api)
(require 'nm-heal)
(require 'nm-stage)
(require 'nm-apps)

(defcustom nm-doctor-command '("neomoon-doctor" "json") "The command that runs the checks."
  :type '(repeat string) :group 'nm)
(defcustom nm-doctor-timeout 60 "Seconds the checks may take."
  :type 'number :group 'nm)

(defvar nm-doctor-runner #'nm-proc-run
  "Runs a command line: called with ARGV, a callback of (CODE OUTPUT), a limit.")
(defvar nm-doctor--data nil "The last answer of the checks, an alist.")
(defvar nm-doctor--problem nil "Why the last run gave no answer, or nil.")
(defvar nm-doctor--running nil "Non-nil while the checks run.")

(defvar nm-roles)

(defun nm-doctor-probe ()
  "What the daemon says about itself, an alist for `json-encode'."
  (let ((errors (nm-heal-list 50)))
    `((pid . ,(emacs-pid)) (version . ,emacs-version) (tree . "emacs-next")
      (slot . ,(or (getenv "NEOMOON_SLOT") ""))
      (uptime_s . ,(floor (float-time (time-since before-init-time))))
      (frames . ,(length (frame-list))) (buffers . ,(length (buffer-list)))
      (roles . ,(vconcat (bound-and-true-p nm-roles)))
      (errors . ,(length errors))
      (last_error . ,(truncate-string-to-width
                      (format "%s" (or (plist-get (car errors) :message) "")) 200)))))

(defun nm-doctor--status (c) "The status of the check C." (or (alist-get 'status c) "unknown"))

(defun nm-doctor--counts (checks)
  "The counts of CHECKS, as \"N ok · N warn · N fail · N unknown\"."
  (mapconcat (lambda (s) (format "%d %s" (cl-count s checks :key #'nm-doctor--status :test #'equal) s))
             '("ok" "warn" "fail" "unknown") " · "))

(defun nm-doctor--bad (checks)
  "The CHECKS that are not ok: failed first, then warnings, then unknown."
  (cl-loop for s in '("fail" "warn" "unknown")
           append (seq-filter (lambda (c) (equal (nm-doctor--status c) s)) checks)))

(defun nm-doctor--row (check)
  "The nodes of CHECK: its row and, when it has one, its hint."
  (let-alist check
    `(((type . "row") (id . ,(format "%s" .id))
       (children ((type . "text") (text . "●")
                  (face . ,(pcase .status ("fail" "err") ("warn" "warn") (_ "dim"))))
                 ((type . "text") (face . "accent") (text . ,(format "%s %s" (or .area "") (or .name .id))))
                 ((type . "text") (text . ,(or .summary "")))))
      ,@(and (stringp .hint) (not (string-empty-p .hint))
             `(((type . "text") (face . "dim") (text . ,(concat "    " .hint))))))))

(defun nm-doctor-scene ()
  "The root of the doctor scene, from the last answer."
  (let ((checks (alist-get 'checks nm-doctor--data)))
    `((type . "col")
      (children
       ((type . "text") (id . "head")
        (face . ,(cond (nm-doctor--problem "err") (nm-doctor--running "now") (t "title")))
        (text . ,(cond (nm-doctor--problem nm-doctor--problem)
                       ((null nm-doctor--data) "running the checks...")
                       (t (format "%s · seen from %s%s" (nm-doctor--counts checks)
                                  (or (alist-get 'where nm-doctor--data) "?")
                                  (if nm-doctor--running " · running again..." ""))))))
       ,@(mapcan #'nm-doctor--row (nm-doctor--bad checks))))))

(defun nm-doctor--show ()
  "Make the scene `doctor' what the last answer says."
  (nm-stage-show "doctor" "doctor" "Doctor" (nm-doctor-scene) "system"))

(defun nm-doctor--done (code out)
  "Take the answer OUT of the checks, which ended with CODE, and draw it.
The command exits 1 when a check fails, so only its output decides."
  (setq nm-doctor--running nil)
  (condition-case err
      (let ((data (json-parse-string out :object-type 'alist :array-type 'list
                                     :null-object nil :false-object nil)))
        (unless (alist-get 'checks data) (error "no checks in the answer"))
        (setq nm-doctor--data data nm-doctor--problem nil))
    (error (setq nm-doctor--problem
                 (format "the checks did not run (%s): %s" code
                         (if (string-empty-p (string-trim out)) (error-message-string err)
                           (car (split-string (string-trim out) "\n")))))))
  (nm-doctor--show))

(defun nm-doctor--served ()
  "The last answer as the relayed document \"doctor\" carries it, or nil."
  (when-let* ((checks (alist-get 'checks (nm-get "doctor"))))
    `((where . ,(nm-get "doctor" 'info 'state 'where)) (checks . ,(mapcar #'cdr checks)))))

(defun nm-doctor-refresh ()
  "Run the checks in the background; the scene is drawn when they answer.
A remote client has no checks of its own: it shows the served document."
  (interactive)
  (if (nm-source-relayed-p "doctor")
      (progn (setq nm-doctor--data (nm-doctor--served) nm-doctor--problem nil)
             (nm-doctor--show))
    (nm-doctor--run)))

(defun nm-doctor--run ()
  "Run the checks here."
  (unless nm-doctor--running
    (setq nm-doctor--running t)
    (nm-doctor--show)
    (let ((process-environment
           (cons (concat "NEOMOON_DOCTOR_PROBE=" (json-encode (nm-doctor-probe))) process-environment)))
      (funcall nm-doctor-runner nm-doctor-command #'nm-doctor--done nm-doctor-timeout))))

(defun nm-doctor ()
  "Run the health checks and show them in the stage region."
  (interactive)
  (nm-doctor-refresh)
  (nm-stage-display "doctor"))

(nm-api-define "doctor probe" "The daemon's own facts as JSON: pid, uptime, roles followed, errors."
    ()
  (json-encode (nm-doctor-probe)))

(nm-api-define "doctor get" "The last run of the checks: counts, then a line per check not ok; REFRESH runs them."
    ((refresh bool))
  (when (or refresh (and (null nm-doctor--data) (null nm-doctor--problem))) (nm-doctor-refresh))
  (cond (nm-doctor--problem nm-doctor--problem)
        ((null nm-doctor--data) "running the checks: ask again")
        (t (let ((checks (alist-get 'checks nm-doctor--data)))
             (string-join
              (cons (concat (nm-doctor--counts checks) (if nm-doctor--running " (running again)" ""))
                    (mapcar (lambda (c) (let-alist c (format "%s %s: %s%s" .status .id (or .summary "")
                                                             (if (and (stringp .hint) (not (string-empty-p .hint)))
                                                                 (concat " -> " .hint) ""))))
                            (nm-doctor--bad checks)))
              "\n")))))

(nm-app nm-doctor :commands ((nm-doctor "D" "tools" stage)))

(provide 'nm-doctor)
;;; nm-doctor.el ends here
