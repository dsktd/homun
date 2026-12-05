;;; neomoon-ask.el --- One-off quick questions, with or without the session -*- lexical-binding: t -*-

;; `neomoon-ask' asks Claude one question and shows the answer in *neomoon-ask*, beside the work,
;; without taking focus.  It is the quick side question (like /btw):
;; the same prompt, but run in ~/claude with a read-only search of the chat in place of the session tail.
;;
;; The `ask' service of the manager's container (container/services/ask/serve.py, the one
;; container with a Claude sign-in) runs `claude -p --model sonnet' in ~/claude, so it has
;; CLAUDE.md and the memory index but no session history, no tools except one read-only search
;; of the past chat (container/neomoon-ask-search).  Nothing is resumed or written and the Neomoon
;; hooks skip it, so the live session, its pins, the bus and its transcript never see a question.
;; This daemon posts the question to the service's socket in the shared ~/claude.
;;
;; Emacs never waits.  Every outcome is shown in the answer's own
;; place: an answer, an error (with claude's own message) or a timeout.  The phone has no
;; `claude': it asks the daemon through the gateway entries `aside start' and `aside get'.

;;; Code:

(require 'homun-obsolete)
(require 'neomoon-paths)

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'neomoon-button)
(require 'neomoon-data)

(defvar claude-transcript-phone)
(defvar widgetry-spinner-frames)
(defvar neomoon-ask-mode-map)
(defvar neomoon-label-state)
(declare-function claude-transcript-fmt-markdown "claude-transcript")
(declare-function neomoon-layout-place "neomoon-layout")
(declare-function neomoon-layout-window "neomoon-layout")
(declare-function neomoon-layout-show "neomoon-layout")
(declare-function neomoon-layout-apply "neomoon-layout")
(defvar neomoon-layout-transcript-function)
(declare-function claude-remote-act "claude-remote")
(declare-function claude-remote-home-api-body "claude-remote-home")
(declare-function evil-define-key* "evil-core")
(declare-function evil-set-initial-state "evil-core")
(declare-function neomoon-menu-ask "neomoon-menu")

(defgroup neomoon-ask nil "One-off quick questions." :group 'homun)

(defcustom neomoon-ask-model "sonnet" "The model that answers (a `claude --model' name)."
  :type 'string)
(defcustom neomoon-ask-timeout 90 "Seconds an answer may take before it is given up as a timeout."
  :type 'integer)
(defcustom neomoon-ask-history-max 5 "Questions kept in *neomoon-ask*, newest first." :type 'integer)
(defvar neomoon-ask-socket (neomoon-service-file "ask/sock") "The socket of the manager's ask service.")

(defconst neomoon-ask-buffer "*neomoon-ask*")

(cl-defstruct (neomoon-ask--job (:constructor neomoon-ask--job-create) (:copier nil))
  id question (status 'running) answer error (started (float-time)) elapsed proc timer)

(defvar neomoon-ask--history nil "The jobs shown in *neomoon-ask*, newest first.")
(defvar neomoon-ask--counter 0)

;;;; Running a question

(defun neomoon-ask--changed (job)
  "JOB changed: draw it and keep the spinner honest."
  (when (neomoon-ask--job-p job)
    (when (memq job neomoon-ask--history) (neomoon-ask--draw))
    (neomoon-ask--spin)))

(defun neomoon-ask--finish (job status &optional answer error)
  "Set JOB to STATUS (done, error or timeout) once; later calls change nothing."
  (when (eq (neomoon-ask--job-status job) 'running)
    (when (timerp (neomoon-ask--job-timer job)) (cancel-timer (neomoon-ask--job-timer job)))
    (when (process-live-p (neomoon-ask--job-proc job)) (delete-process (neomoon-ask--job-proc job)))
    (setf (neomoon-ask--job-status job) status
          (neomoon-ask--job-answer job) answer
          (neomoon-ask--job-error job) error
          (neomoon-ask--job-elapsed job) (- (float-time) (neomoon-ask--job-started job)))
    (neomoon-ask--changed job)
    (when (memq job neomoon-ask--history) (neomoon-ask--reveal))))

(defun neomoon-ask--answer (raw)
  "The (TEXT . ERROR) of the service's HTTP answer RAW, one of them nil."
  (let* ((status (and (string-match "\\`HTTP/[0-9.]+ \\([0-9]+\\)" raw)
                      (string-to-number (match-string 1 raw))))
         (body (and (string-match "\r\n\r\n" raw)
                    (decode-coding-string (substring raw (match-end 0)) 'utf-8)))
         (reply (and body (ignore-errors (neomoon-data-json body))))
         (text (and (eql status 200) (alist-get 'text reply))))
    (if (and (stringp text) (not (string-empty-p text)))
        (cons text nil)
      (cons nil (or (alist-get 'error reply)
                    (if status (format "haiku service %d" status) "the haiku service gave no answer"))))))

(defun neomoon-ask--run (job)
  "Post JOB to the ask service, or finish it as an error at once."
  (let* ((out "")
         (body (json-serialize `((question . ,(neomoon-ask--job-question job)) (model . ,neomoon-ask-model))))
         (proc (condition-case nil
                   (make-network-process
                    :name "neomoon-ask" :family 'local :service neomoon-ask-socket
                    :coding 'binary :noquery t
                    :filter (lambda (_ s) (setq out (concat out s)))
                    :sentinel (lambda (p _event)
                                (unless (process-live-p p)
                                  (let ((answer (neomoon-ask--answer out)))
                                    (if (car answer) (neomoon-ask--finish job 'done (car answer))
                                      (neomoon-ask--finish job 'error nil (cdr answer)))))))
                 (file-error nil))))
    (if (not proc)
        (neomoon-ask--finish job 'error nil "the ask service of the manager's container is not running")
      (setf (neomoon-ask--job-proc job) proc
            (neomoon-ask--job-timer job)
            (run-at-time neomoon-ask-timeout nil
                         (lambda () (neomoon-ask--finish
                                     job 'timeout nil (format "no answer after %ds" neomoon-ask-timeout)))))
      (process-send-string
       proc (concat (format "POST / HTTP/1.0\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n"
                            (string-bytes body))
                    body)))))

;;;; The phone: the daemon asks, the phone polls

(defvar neomoon-ask--remote (make-hash-table :test #'equal) "Daemon side: id -> job of a phone's question.")

(defun neomoon-ask--job-json (job)
  "JOB as the JSON object of `aside get'."
  (json-serialize `(:id ,(neomoon-ask--job-id job) :status ,(symbol-name (neomoon-ask--job-status job))
                    :answer ,(or (neomoon-ask--job-answer job) "") :error ,(or (neomoon-ask--job-error job) "")
                    :elapsed ,(or (neomoon-ask--job-elapsed job) (- (float-time) (neomoon-ask--job-started job))))))

(defun neomoon-ask-remote-start (question)
  "Daemon side of `aside start': ask QUESTION, kept out of *neomoon-ask*; the JSON
with its id."
  (when (> (hash-table-count neomoon-ask--remote) 20) (clrhash neomoon-ask--remote))
  (let ((job (neomoon-ask--job-create :id (format "a%d-%d" (cl-incf neomoon-ask--counter) (floor (float-time)))
                                    :question question)))
    (puthash (neomoon-ask--job-id job) job neomoon-ask--remote)
    (neomoon-ask--run job)
    (neomoon-ask--job-json job)))

(defun neomoon-ask-remote-get (id)
  "Daemon side of `aside get': the JSON of the question ID, or an error entry."
  (if-let* ((job (gethash id neomoon-ask--remote)))
      (neomoon-ask--job-json job)
    (json-serialize `(:id ,id :status "error" :answer "" :error "the daemon does not know this question"
                      :elapsed 0))))

(defun neomoon-ask--phone-p () (bound-and-true-p claude-transcript-phone))

(defun neomoon-ask--remote-fail (job message)
  (neomoon-ask--finish job 'error nil message))

(defun neomoon-ask--remote-poll (job id)
  "Phone side: read the answer of ID once, and again in 2 s while it runs."
  (when (eq (neomoon-ask--job-status job) 'running)
    (claude-remote-act
     "api" nil (list "aside" "get" "id" id)
     (lambda (res)
       (if (not (plist-get res :ok))
           (neomoon-ask--remote-fail job (or (plist-get res :error) "the gateway did not answer"))
         (let* ((data (ignore-errors (json-parse-string (claude-remote-home-api-body (plist-get res :reply))
                                                        :object-type 'plist)))
                (status (plist-get data :status)))
           (cond ((null status) (neomoon-ask--remote-fail job "unreadable answer from the gateway"))
                 ((equal status "running")
                  (run-at-time 2 nil #'neomoon-ask--remote-poll job id))
                 (t (neomoon-ask--finish job (intern status)
                                       (plist-get data :answer)
                                       (let ((e (plist-get data :error))) (and (not (equal e "")) e)))))))))))

(defun neomoon-ask--run-remote (job)
  "Phone side: have the daemon run JOB, then poll it."
  (setf (neomoon-ask--job-timer job)
        (run-at-time (+ neomoon-ask-timeout 30) nil
                     (lambda () (neomoon-ask--finish job 'timeout nil "no answer from the daemon"))))
  (claude-remote-act
   "api" nil (list "aside" "start" "question" (neomoon-ask--job-question job))
   (lambda (res)
     (let ((data (and (plist-get res :ok)
                      (ignore-errors (json-parse-string (claude-remote-home-api-body (plist-get res :reply))
                                                        :object-type 'plist)))))
       (if-let* ((id (plist-get data :id)))
           (neomoon-ask--remote-poll job id)
         (neomoon-ask--remote-fail job (or (plist-get res :error) "the gateway did not start the question")))))))

;;;; The buffer

(defun neomoon-ask--frames ()
  (if (boundp 'widgetry-spinner-frames) widgetry-spinner-frames ["|" "/" "-" "\\"]))

(defvar neomoon-ask--spinner nil "The timer that redraws the mode line while a question runs.")

(defun neomoon-ask--running-p () (seq-some (lambda (j) (eq (neomoon-ask--job-status j) 'running)) neomoon-ask--history))

(defun neomoon-ask--spin ()
  "Run the spinner timer while a question runs, and stop it after."
  (if (neomoon-ask--running-p)
      (unless (timerp neomoon-ask--spinner)
        (setq neomoon-ask--spinner
              (run-at-time 0.2 0.2 (lambda ()
                                     (if (and (neomoon-ask--running-p) (get-buffer neomoon-ask-buffer))
                                         (with-current-buffer neomoon-ask-buffer (force-mode-line-update))
                                       (neomoon-ask--spin))))))
    (when (timerp neomoon-ask--spinner) (cancel-timer neomoon-ask--spinner))
    (setq neomoon-ask--spinner nil)
    (when-let* ((buffer (get-buffer neomoon-ask-buffer)))
      (with-current-buffer buffer (force-mode-line-update)))))

(defun neomoon-ask--state ()
  "The label state: the spinner and the age of the oldest running question, else
the model."
  (let ((running (seq-filter (lambda (j) (eq (neomoon-ask--job-status j) 'running)) neomoon-ask--history)))
    (if running
        (let ((frames (neomoon-ask--frames)))
          (format " · %s asking… %ds" (aref frames (mod (floor (* 5 (float-time))) (length frames)))
                  (floor (- (float-time) (apply #'min (mapcar #'neomoon-ask--job-started running))))))
      (propertize (format " · %s" neomoon-ask-model) 'face 'shadow))))

(defun neomoon-ask--render (text)
  "TEXT as the transcript renders Markdown, or plain when that renderer is not
there."
  (or (and (require 'claude-transcript nil t) (fboundp 'claude-transcript-fmt-markdown)
           (ignore-errors (claude-transcript-fmt-markdown text)))
      text))

(defun neomoon-ask--insert-job (job)
  (insert (propertize (format "○ %s"
                              (replace-regexp-in-string "\n" " " (neomoon-ask--job-question job)))
                      'face 'bold)
          (propertize (pcase (neomoon-ask--job-status job)
                        ('running "  asking…")
                        ('done (format "  %.0fs" (neomoon-ask--job-elapsed job)))
                        (_ ""))
                      'face 'shadow)
          "\n")
  (pcase (neomoon-ask--job-status job)
    ('done (insert (neomoon-ask--render (neomoon-ask--job-answer job)) "\n"))
    ('error (insert (propertize (format "Failed: %s" (neomoon-ask--job-error job)) 'face 'error) "\n"))
    ('timeout (insert (propertize (format "Timed out: %s" (neomoon-ask--job-error job)) 'face 'warning) "\n")))
  (insert "\n"))

(defun neomoon-ask--draw ()
  "Draw the history into *neomoon-ask*."
  (with-current-buffer (get-buffer-create neomoon-ask-buffer)
    (unless (derived-mode-p 'neomoon-ask-mode) (neomoon-ask-mode))
    (let ((inhibit-read-only t) (point (point)))
      (erase-buffer)
      (if neomoon-ask--history
          (mapc #'neomoon-ask--insert-job neomoon-ask--history)
        (insert (propertize "No question yet: ask one.\n" 'face 'shadow)))
      (goto-char (min point (point-max))))
    (current-buffer)))

(defun neomoon-ask--reveal ()
  "Show *neomoon-ask* in Neomoon's side or stage window, without selecting it.
On the folded phone (no stage window) it takes the transcript region, compose
stays, and Back puts the transcript back.  Nothing happens when it is already on
screen."
  (let ((buffer (neomoon-ask--draw)))
    (unless (get-buffer-window buffer t)
      (let ((main (and (neomoon-ask--phone-p) (require 'neomoon-layout nil t)
                       (not (neomoon-layout-window 'stage))
                       (neomoon-layout-window 'transcript))))
        (cond (main
               ;; the header line: the Back pill, while the question covers the transcript
               (with-current-buffer buffer
                 (setq header-line-format (neomoon-button "‹ Back" 'secondary #'neomoon-ask-back t)))
               (neomoon-layout-show buffer main))
              ((and (require 'neomoon-layout nil t) (fboundp 'neomoon-layout-place))
               (neomoon-layout-place buffer))
              (t (display-buffer buffer '((display-buffer-reuse-window display-buffer-in-side-window)
                                          (side . right) (slot . 0) (window-width . 0.35)))))))
    buffer))

(defun neomoon-ask-back ()
  "Phone: put the transcript back in its region.  A frame missing its transcript
or compose window (left by an older full-screen question) gets the layout
rebuilt."
  (interactive)
  (when-let* ((buffer (get-buffer neomoon-ask-buffer)))
    (with-current-buffer buffer (setq header-line-format nil)))
  (let ((main (neomoon-layout-window 'transcript)))
    (if (and main (neomoon-layout-window 'compose))
        (when (eq (window-buffer main) (get-buffer "*neomoon-ask*"))
          (with-selected-window main (funcall neomoon-layout-transcript-function)))
      (neomoon-layout-apply))))

;;;; Commands

(defun neomoon-ask-copy ()
  "Copy the newest answer."
  (interactive)
  (let ((job (car neomoon-ask--history)))
    (unless (and job (neomoon-ask--job-answer job)) (user-error "No answer to copy"))
    (kill-new (neomoon-ask--job-answer job))
    (message "Copied the answer")))

(defvar neomoon-ask-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map "a" #'neomoon-ask)
    (define-key map "c" #'neomoon-ask-copy)
    (define-key map "b" #'neomoon-ask-back)
    (define-key map "q" #'quit-window)
    (define-key map "?" #'neomoon-menu-ask)
    map))

(define-derived-mode neomoon-ask-mode special-mode "Ask"
  "Quick questions and their answers, newest first; the transcript never sees them."
  (setq-local neomoon-label-state '((:eval (neomoon-ask--state)))
              truncate-lines nil word-wrap t)
  (visual-line-mode 1))

(with-eval-after-load 'evil
  (evil-set-initial-state 'neomoon-ask-mode 'motion)
  (evil-define-key* 'motion neomoon-ask-mode-map
    "a" #'neomoon-ask "c" #'neomoon-ask-copy "b" #'neomoon-ask-back "q" #'quit-window "?" #'neomoon-menu-ask))

;;;###autoload
(defun neomoon-ask (question)
  "Ask QUESTION once; the answer appears in *neomoon-ask* without taking focus.
It runs in ~/claude with its CLAUDE.md and a read-only search of the past chat,
never inside a session: nothing reaches the live session or its transcript."
  (interactive (list (read-string "Ask: ")))
  (when (string-empty-p (string-trim question)) (user-error "No question"))
  (let ((job (neomoon-ask--job-create :id (format "a%d" (cl-incf neomoon-ask--counter))
                                    :question (string-trim question))))
    (push job neomoon-ask--history)
    (setq neomoon-ask--history (seq-take neomoon-ask--history neomoon-ask-history-max))
    (with-current-buffer (neomoon-ask--reveal) (goto-char (point-min)))
    (if (neomoon-ask--phone-p) (neomoon-ask--run-remote job) (neomoon-ask--run job))
    (neomoon-ask--changed job)
    job))

(defvar neomoon-ask-text-function nil
  "Asks for a line of text in the phone's own window.
Called with PROMPT and a CALLBACK for the text.  The phone's page sets it;
nil asks in the minibuffer.")

(defun neomoon-ask-text (prompt callback)
  "Ask PROMPT for a line of text and call CALLBACK with it.
It asks in the phone's window when `neomoon-ask-text-function' is set."
  (if neomoon-ask-text-function
      (funcall neomoon-ask-text-function prompt callback)
    (funcall callback (read-string (concat prompt " ")))))

;;;###autoload
(defun neomoon-ask-phone ()
  "Ask a quick question on the phone: its own text window, not the minibuffer."
  (interactive)
  (neomoon-ask-text "Quick question" (lambda (text) (unless (string-empty-p text) (neomoon-ask text)))))

(provide 'neomoon-ask)
;;; neomoon-ask.el ends here
