;;; neomoon-ask-test.el --- ERT for neomoon-ask.el -*- lexical-binding: t -*-
(require 'ert)
(require 'neomoon-ask)
(require 'neomoon-layout)

(defconst neomoon-ask-tests--root
  (expand-file-name "../../container/" (file-name-directory (or load-file-name buffer-file-name))))

(defmacro neomoon-ask-tests--with-service (reply &rest body)
  "Run BODY against a fake ask service on a temporary socket; no live window.
REPLY is a function of the request body that returns the HTTP answer, or nil
to never answer.  The bodies the service got are in `requests'."
  (declare (indent 1))
  `(let* ((dir (make-temp-file "neomoon-ask" t))
          (neomoon-ask-socket (expand-file-name "sock" dir))
          (neomoon-ask--history nil)
          (neomoon-ask-timeout 5)
          (requests nil)
          (server (make-network-process
                   :name "fake-ask" :server t :family 'local :service neomoon-ask-socket
                   :coding 'binary :noquery t
                   :filter (let ((in ""))
                             (lambda (p s)
                               (setq in (concat in s))
                               (when (string-match "\r\n\r\n\\(.*\\)\\'" in)
                                 (let ((body (match-string 1 in)))
                                   (when (string-match-p "}\\'" body)
                                     (push body requests)
                                     (when-let* ((answer (funcall ,reply body)))
                                       (process-send-string p answer)
                                       (delete-process p))))))))))
     (cl-letf (((symbol-function 'neomoon-ask--reveal) (lambda () (neomoon-ask--draw))))
       (unwind-protect (progn ,@body)
         (delete-process server)
         (delete-directory dir t)
         (when (get-buffer neomoon-ask-buffer) (kill-buffer neomoon-ask-buffer))))))

(defun neomoon-ask-tests--http (status body)
  (format "HTTP/1.0 %d X\r\nContent-Type: application/json\r\n\r\n%s" status body))

(defun neomoon-ask-tests--wait (job)
  (let ((n 0)) (while (and (eq (neomoon-ask--job-status job) 'running) (< (cl-incf n) 100))
                 (accept-process-output nil 0.1))))

(ert-deftest neomoon-ask-asks-the-service-and-draws ()
  "The question goes to the manager's ask service (issue 282: this container has no sign-in)."
  (neomoon-ask-tests--with-service (lambda (_) (neomoon-ask-tests--http 200 "{\"text\":\"**hi**\"}"))
    (let ((job (neomoon-ask "why?")))
      (neomoon-ask-tests--wait job)
      (should (eq 'done (neomoon-ask--job-status job)))
      (should (string-match-p "hi" (neomoon-ask--job-answer job)))
      (let ((req (json-parse-string (car requests) :object-type 'alist)))
        (should (equal "why?" (alist-get 'question req)))
        (should (equal "sonnet" (alist-get 'model req))))
      (with-current-buffer neomoon-ask-buffer
        (should (string-match-p "why\\?" (buffer-string)))))))

(ert-deftest neomoon-ask-leaves-no-side-effects ()
  "The hooks skip a neomoon-ask run: is-role.sh refuses, usage and follow hooks write nothing."
  (let* ((root neomoon-ask-tests--root)
         (env '("HOMUN_ASK=1" "CLAUDE_ROLE=manager" "CLAUDE_ROLE_PID=1"))
         (dir (make-temp-file "ask-hooks" t)))
    (unwind-protect
        (let ((process-environment (append env (list (concat "CLAUDE_FOLLOW_DIR=" dir "/follow")
                                                     (concat "CLAUDE_USAGE_DB_DIR=" dir "/usage")
                                                     (concat "HOME=" dir))
                                           process-environment)))
          (should-not (eq 0 (call-process "sh" nil nil nil (expand-file-name "is-role.sh" root) "primary")))
          (dolist (hook '("follow-hook.sh" "usage-hook.sh"))
            (with-temp-buffer
              (insert "{\"session_id\":\"abc\",\"hook_event_name\":\"Stop\",\"cwd\":\"/x\"}")
              (call-process-region (point-min) (point-max) "sh" nil nil nil (expand-file-name hook root))))
          (should-not (file-exists-p (concat dir "/follow")))
          (should-not (file-exists-p (concat dir "/usage"))))
      (delete-directory dir t))))

(ert-deftest neomoon-ask-search-reads-user-and-assistant-text-only ()
  (skip-unless (and (executable-find "rg") (executable-find "jq")))
  (let* ((root neomoon-ask-tests--root)
         (dir (make-temp-file "ask-search" t)))
    (unwind-protect
        (progn
          (with-temp-file (expand-file-name "s1.jsonl" dir)
            (insert "{\"type\":\"user\",\"message\":{\"content\":\"find the needle\"}}\n"
                    "{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"tool_use\",\"name\":\"needle\"},{\"type\":\"text\",\"text\":\"a needle here\"}]}}\n"
                    "{\"type\":\"system\",\"content\":\"needle system\"}\n"))
          (let* ((process-environment (cons (concat "NEOMOON_ASK_PROJECTS=" dir) process-environment))
                 (out (with-output-to-string
                        (call-process "sh" nil standard-output nil (expand-file-name "neomoon-ask-search" root) "needle"))))
            (should (string-match-p "user: find the needle" out))
            (should (string-match-p "assistant: a needle here" out))
            (should-not (string-match-p "system" out))))
      (delete-directory dir t))))

(ert-deftest neomoon-ask-error-and-missing-and-timeout-are-shown ()
  (neomoon-ask-tests--with-service (lambda (_) (neomoon-ask-tests--http 502 "{\"error\":\"claude exited 3: boom\"}"))
    (let ((job (neomoon-ask "q")))
      (neomoon-ask-tests--wait job)
      (should (eq 'error (neomoon-ask--job-status job)))
      (should (string-match-p "boom" (neomoon-ask--job-error job)))
      (with-current-buffer neomoon-ask-buffer (should (string-match-p "Failed: .*boom" (buffer-string))))))
  (neomoon-ask-tests--with-service #'ignore
    (let* ((neomoon-ask-timeout 1) (job (neomoon-ask "q")))
      (neomoon-ask-tests--wait job)
      (should (eq 'timeout (neomoon-ask--job-status job)))
      (with-current-buffer neomoon-ask-buffer (should (string-match-p "Timed out" (buffer-string))))))
  (let ((neomoon-ask--history nil) (neomoon-ask-socket "/nonexistent/ask/sock"))
    (cl-letf (((symbol-function 'neomoon-ask--reveal) (lambda () (neomoon-ask--draw))))
      (let ((job (neomoon-ask "q")))
        (should (eq 'error (neomoon-ask--job-status job)))
        (should (string-match-p "not running" (neomoon-ask--job-error job)))))
    (when (get-buffer neomoon-ask-buffer) (kill-buffer neomoon-ask-buffer))))

(ert-deftest neomoon-ask-history-bounded-and-remote-entries ()
  (neomoon-ask-tests--with-service (lambda (_) (neomoon-ask-tests--http 200 "{\"text\":\"ok\"}"))
    (let ((neomoon-ask-history-max 2))
      (dotimes (i 3) (neomoon-ask (format "q%d" i)))
      (should (= 2 (length neomoon-ask--history))))
    (let* ((data (json-parse-string (neomoon-ask-remote-start "r") :object-type 'plist))
           (id (plist-get data :id)) st)
      (dotimes (_ 50) (unless (equal st "done")
                        (accept-process-output nil 0.1)
                        (setq st (plist-get (json-parse-string (neomoon-ask-remote-get id) :object-type 'plist) :status))))
      (should (equal st "done"))
      (should-not (cl-find-if (lambda (j) (equal (neomoon-ask--job-id j) id)) neomoon-ask--history)))))

(ert-deftest neomoon-ask-keys-and-menu ()
  (require 'claude-transcript) (require 'claude-compose) (require 'neomoon-menu)
  (should (eq 'neomoon-ask (lookup-key claude-transcript-mode-map (kbd "C-c a"))))
  (should (eq 'neomoon-ask (lookup-key claude-compose-mode-map (kbd "C-c a"))))
  (should (commandp 'neomoon-menu-ask))
  (should (string-match-p "neomoon-ask" (alist-get 'stage (list (cons 'x 1) (cons 'stage (format "%S" neomoon-layout-regions)))))))

(ert-deftest neomoon-ask-phone-fold-round-trip-keeps-transcript-and-compose ()
  "On the phone a question never takes the transcript or compose window away:
folded it covers the transcript until Back, unfolded it goes to the right pane,
and a fold or unfold rebuilds both.  Back on a frame left with one window rebuilds."
  (require 'neomoon-ask)
  (require 'neomoon-layout)
  (let* ((config (current-window-configuration))
         (claude-transcript-phone t) (neomoon-layout-phone t) (neomoon-layout-lock t)
         (neomoon-layout-saved-file (make-temp-name (expand-file-name "ask-saved" temporary-file-directory)))
         (tr (get-buffer-create "*transcript: ask-test*"))
         (co (get-buffer-create "*claude-compose homun*"))
         (st (get-buffer-create "*homun*"))
         (neomoon-layout-transcript-function (lambda () (neomoon-layout-show tr (neomoon-layout-window 'transcript))))
         (neomoon-layout-compose-function (lambda () (neomoon-layout-show co (neomoon-layout-window 'compose))))
         (neomoon-layout-stage-function (lambda () (neomoon-layout-show st (neomoon-layout-window 'stage))))
         (both (lambda ()
                 (should (neomoon-layout-window 'compose))
                 (should (eq co (window-buffer (neomoon-layout-window 'compose))))
                 (should (neomoon-layout-window 'transcript))))
         (shows (lambda (region) (buffer-name (window-buffer (neomoon-layout-window region))))))
    (unwind-protect
        (progn
          (setq neomoon-layout-phone-mode 'single)
          (neomoon-layout-apply) (funcall both)
          (neomoon-ask--reveal)
          (funcall both)
          (should (equal "*neomoon-ask*" (funcall shows 'transcript)))
          (with-current-buffer "*neomoon-ask*" (neomoon-ask-back))
          (funcall both)
          (should (eq tr (window-buffer (neomoon-layout-window 'transcript))))
          (setq neomoon-layout-phone-mode 'split)
          (neomoon-layout-apply) (funcall both)
          (kill-buffer "*neomoon-ask*")
          (neomoon-ask--reveal)
          (funcall both)
          (should (equal "*neomoon-ask*" (funcall shows 'stage)))
          (should (eq tr (window-buffer (neomoon-layout-window 'transcript))))
          (setq neomoon-layout-phone-mode 'single)
          (neomoon-layout-apply) (funcall both)
          (should (eq tr (window-buffer (neomoon-layout-window 'transcript))))
          ;; the frame an older full-screen question left: one window
          (let ((ignore-window-parameters t))
            (dolist (w (window-list nil 'never)) (set-window-dedicated-p w nil))
            (delete-other-windows (neomoon-layout-window 'transcript)))
          (with-current-buffer "*neomoon-ask*" (neomoon-ask-back))
          (funcall both))
      (setq neomoon-layout-phone-mode 'auto)
      (when (file-exists-p neomoon-layout-saved-file) (delete-file neomoon-layout-saved-file))
      (set-window-configuration config)
      (dolist (w (window-list nil 'never))
        (set-window-dedicated-p w nil)
        (dolist (p '(neomoon-region neomoon-shape no-delete-other-windows delete-window mode-line-format
                     tab-line-format header-line-format))
          (set-window-parameter w p nil))))))
