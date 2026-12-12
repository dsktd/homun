;;; claude-remote-test.el --- ERT for the remote cockpit's transport -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -l tests/el/claude-remote-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'claude-remote)
(require 'claude-remote-report)

(ert-deftest neomoon-remote-countdown-skips-while-typing ()
  (let ((claude-remote-connected nil) (n 0))
    (cl-letf (((symbol-function 'force-mode-line-update) (lambda (&rest _) (cl-incf n))))
      (cl-letf (((symbol-function 'current-idle-time) (lambda () nil)))
        (should (claude-remote--countdown-tick)) (should (= n 0)))
      (cl-letf (((symbol-function 'current-idle-time) (lambda () '(0 1 0 0))))
        (claude-remote--countdown-tick) (should (= n 1))))))

(ert-deftest neomoon-remote-countdown-stops-when-connected ()
  (let ((claude-remote-connected t) (n 0))
    (cl-letf (((symbol-function 'force-mode-line-update) (lambda (&rest _) (cl-incf n))))
      (should-not (claude-remote--countdown-tick)) (should (= n 0)))))

(ert-deftest neomoon-remote-glide-run-respects-budget ()
  (let ((claude-remote--glide-last (float-time)) (claude-remote--glide-cost 0.0) (n 0))
    (cl-letf (((symbol-function 'claude-remote--glide-tick) (lambda (&rest _) (cl-incf n) t)))
      (claude-remote--glide-run) (should (= n 0))
      (setq claude-remote--glide-last (- (float-time) 1.0))
      (claude-remote--glide-run) (should (= n 1)))))

(ert-deftest neomoon-remote-filter-joins-a-big-event-once ()
  "A big event in small chunks is parsed once, when its end arrives."
  (let* ((claude-remote--seen nil) (claude-remote--cursor nil) (claude-remote-state-file nil)
         (neomoon-remote--backlog nil) (neomoon-remote--backlog-tail nil) (neomoon-remote--drain-timer nil)
         (parses 0) (orig (symbol-function 'claude-remote--parse-events))
         (proc (make-pipe-process :name "t-filter-big" :noquery t)))
    (process-put proc 'body t)
    (cl-letf (((symbol-function 'claude-remote--parse-events)
               (lambda (text) (cl-incf parses) (funcall orig text)))
              ((symbol-function 'neomoon-remote-state-save-soon) #'ignore))
      (unwind-protect
          (progn
            (claude-remote--filter proc "id: 1\nevent: x\ndata: {}\n\nid: 2\nevent: x\ndata: ")
            (setq parses 0)
            (dotimes (_ 50) (claude-remote--filter proc "aaaaaaaaaa"))
            (should (= parses 0))
            (claude-remote--filter proc "\n\n")
            (should (= parses 1))
            (should (= 2 (length neomoon-remote--backlog)))
            (should (equal "aaaaaaaaaa" (substring (alist-get 'data (cadr neomoon-remote--backlog)) 0 10))))
        (when (timerp neomoon-remote--drain-timer) (cancel-timer neomoon-remote--drain-timer))
        (delete-process proc)))))

(ert-deftest neomoon-remote-no-paren-in-compose ()
  (let (arg)
    (cl-letf (((symbol-function 'show-paren-local-mode) (lambda (a) (setq arg a))))
      (claude-remote--no-paren)
      (should (eql arg -1)))))

(ert-deftest neomoon-remote-filter-only-enqueues ()
  (let* ((claude-remote--seen nil) (claude-remote--cursor nil) (claude-remote-state-file nil)
         (neomoon-remote--backlog nil) (neomoon-remote--backlog-tail nil) (neomoon-remote--drain-timer nil)
         (handled nil)
         (proc (make-pipe-process :name "t-filter" :noquery t)))
    (process-put proc 'body t)
    (cl-letf (((symbol-function 'claude-remote--event) (lambda (e) (push (alist-get 'id e) handled)))
              ((symbol-function 'neomoon-remote-state-save-soon) #'ignore))
      (unwind-protect
          (progn
            (claude-remote--filter proc "id: 1\nevent: x\ndata: {}\n\nid: 2\nevent: x\ndata: {}\n\nid: 3\nev")
            (should-not handled)
            (should (= 2 (length neomoon-remote--backlog)))
            (claude-remote--filter proc "ent: x\ndata: {}\n\nid: 4\nevent: x\ndata: {}\n\n")
            (should (= 4 (length neomoon-remote--backlog)))
            ;; an empty slice still takes one event, in order
            (let ((neomoon-remote-slice 0.0)) (neomoon-remote-drain))
            (should (equal (reverse handled) '("1")))
            (when (timerp neomoon-remote--drain-timer) (cancel-timer neomoon-remote--drain-timer))
            (neomoon-remote-drain)
            (should (equal (reverse handled) '("1" "2" "3" "4")))
            (should-not neomoon-remote--backlog))
        (when (timerp neomoon-remote--drain-timer) (cancel-timer neomoon-remote--drain-timer))
        (delete-process proc)))))

(ert-deftest neomoon-remote-drain-deadline-beats-busy ()
  (let ((neomoon-remote--backlog nil) (neomoon-remote--backlog-tail nil)
        (neomoon-remote-deadline 0.05) (handled nil))
    (cl-letf (((symbol-function 'claude-remote--event)
               (lambda (e) (push (alist-get 'id e) handled)))
              ((symbol-function 'neomoon-remote-state-save-soon) #'ignore)
              ((symbol-function 'neomoon-sched-user-busy-p) (lambda () t)))
      (neomoon-remote-enqueue '(((id . "1") (event . "x"))))
      (sleep-for 0.02)
      (should-not handled)
      (let ((until (+ (float-time) 1.0)))
        (while (and (not handled) (< (float-time) until))
          (sleep-for 0.02)))
      (should (equal handled '("1"))))))

(ert-deftest claude-remote-parse-events ()
  (let ((r (claude-remote--parse-events "id: 1-2\nevent: bus\ndata: {}\n\n: beat\n\nid: 1-3\nev")))
    (should (equal (car r) '(((data . "{}") (event . "bus") (id . "1-2")))))
    (should (equal (cdr r) "id: 1-3\nev"))))

(ert-deftest claude-remote-record-once ()
  (let* ((claude-remote--seen nil)
         (claude-bus-dir (make-temp-file "bus" t)) (got nil)
         (claude-remote--tails nil)
         (claude-bus-transport claude-remote-transport)
         (rec (list :kind "bus" :source "user" :data (list :id "a" :msg "hi"))))
    (claude-bus-tail (claude-bus-path "user" "inbox.jsonl") (lambda (m) (push (plist-get m :msg) got)))
    (claude-remote--handle (list :kind "bus" :source "user" :data (list :id "old")) t)
    (claude-remote--handle rec)
    (claude-remote--handle rec)
    (claude-remote--handle (list :kind "bus" :source "user" :data (list :id "old" :msg "again")))
    (should (equal got '("hi")))))

(ert-deftest claude-remote-approval-is-the-desktop-scene ()
  (let* ((neomoon-stage-dir (file-name-as-directory (make-temp-file "stage" t)))
         (neomoon-stage-scenes (make-hash-table :test #'equal))
         (neomoon-stage-actions (make-hash-table :test #'equal))
         (claude-approve-guard 0) (claude-approve--pending nil)
         (claude-approve--shown (make-hash-table :test 'equal))
         (claude-approve-answer-function #'claude-remote--approve-answer) (sent nil)
         (fresh `((id . "1-1") (tool . "Bash") (summary . "ls") (since . ,(floor (float-time)))))
         (root (claude-approve-scene (list fresh '((id . "2-2") (tool . "Bash") (since . 1000))) 0)))
    (cl-letf (((symbol-function 'claude-remote-act) (lambda (kind args &rest _) (push (cons kind args) sent)))
              ((symbol-function 'neomoon-stage-display) #'ignore)
              ((symbol-function 'neomoon-stage-render) #'ignore))
      (claude-remote--handle
       (list :kind "scene" :source "approve.json"
             :data (list :id "approve" :title "Permissions (2)" :root (json-parse-string (neomoon-stage-encode root) :object-type 'plist))))
      ;; The expired request has no card here either
      (should (equal (mapcar (lambda (r) (alist-get 'id r)) claude-approve--pending) '("1-1")))
      (funcall (gethash "approve-1-1-deny" neomoon-stage-actions))
      (should (equal sent '(("approve" :id "1-1" :answer "deny"))))
      (should-not (gethash "approve" neomoon-stage-scenes)))))

(ert-deftest claude-remote-stale-action-asks ()
  (let* ((claude-remote-dir (file-name-as-directory (make-temp-file "remote" t)))
         (claude-remote--sending nil) (claude-remote--asking nil) (asked nil) (posted nil) (shown t))
    (cl-letf (((symbol-function 'claude-remote--request) (lambda (&rest args) (push args posted)))
              ((symbol-function 'claude-phone-confirm) (lambda (_p _yes no) (setq asked no)))
              ((symbol-function 'claude-remote--asking-open-p) (lambda () shown)))
      (claude-bus--write-atomic (expand-file-name "phone-1.eld" (claude-remote--path "outbox"))
                                (prin1-to-string (list :id "phone-1" :ts 1 :kind "alarm" :args nil)))
      (claude-remote-flush)
      (should asked)
      (should-not posted)
      (let ((first asked))
        (setq asked nil)
        (claude-remote-flush) ; still open: not asked twice
        (should-not asked)
        (setq shown nil)      ; replaced by another question: asked again
        (claude-remote-flush)
        (should asked)
        (should-not (eq first asked)))
      (funcall asked)       ; the No pill
      (should-not (claude-remote--outbox)))))

(ert-deftest claude-remote-bad-head-does-not-block ()
  "An outbox entry that does not read is set aside, the one behind it is sent."
  (let* ((claude-remote-dir (file-name-as-directory (make-temp-file "remote" t)))
         (claude-remote--sending nil) (claude-remote--asking nil) (posted nil)
         (dir (claude-remote--path "outbox")))
    (cl-letf (((symbol-function 'claude-remote--request) (lambda (&rest args) (push args posted)))
              ((symbol-function 'claude-remote--retry-send) #'ignore))
      (claude-bus--write-atomic (expand-file-name "a-bad.eld" dir) "(:id ")
      (claude-bus--write-atomic (expand-file-name "b-notime.eld" dir) "(:id \"x\")")
      (claude-bus--write-atomic
       (expand-file-name "c-ok.eld" dir)
       (prin1-to-string (list :id "c" :ts (floor (float-time)) :kind "alarm" :args nil)))
      (claude-remote-flush)
      (should (= (length posted) 1))
      (should (= (length (claude-remote--outbox)) 1))
      (should (file-exists-p (expand-file-name "a-bad.eld.bad" dir))))))

(ert-deftest claude-remote-stale-yes-sends-the-whole-batch ()
  "One Yes confirms every action queued so far, not one question per action."
  (let* ((claude-remote-dir (file-name-as-directory (make-temp-file "remote" t)))
         (claude-remote--sending nil) (claude-remote--asking nil)
         (claude-remote--stale-ok 0) (asked nil) (posted nil) (yes nil))
    (cl-letf (((symbol-function 'claude-remote--request) (lambda (&rest args) (push args posted)))
              ((symbol-function 'claude-remote--retry-send) #'ignore)
              ((symbol-function 'claude-phone-confirm)
               (lambda (p y _no) (push p asked) (setq yes y))))
      (dolist (n '("1" "2"))
        (claude-bus--write-atomic
         (expand-file-name (concat "p-" n ".eld") (claude-remote--path "outbox"))
         (prin1-to-string (list :id (concat "p-" n) :ts 1 :kind "compose" :args nil))))
      (claude-remote-flush)
      (should (string-match-p "and 1 more" (car asked)))
      (should-not posted)
      (funcall yes)
      (should (= (length posted) 1))
      (setq claude-remote--sending nil)
      (claude-remote--done (car (claude-remote--outbox)) nil)
      (claude-remote-flush)
      (should (= (length posted) 2))
      (should (= (length asked) 1)))))

(ert-deftest claude-remote-hung-send-is-resent ()
  "A send that never answers (a connection the phone's sleep cut) is given up after the timeout
and sent again, so the messages queued behind it do not wait; the bottom line counts them."
  (let* ((claude-remote-dir (file-name-as-directory (make-temp-file "remote" t)))
         (claude-remote--sending nil) (claude-remote--send-timer nil) (claude-remote-queued 0)
         (claude-remote-device "phone") (posted nil) (timers nil))
    (cl-letf (((symbol-function 'claude-remote--request) (lambda (&rest args) (push args posted) nil))
              ((symbol-function 'neomoon-sched-every)
               (lambda (_secs f _name &rest kw) (push (cons (plist-get kw :delay) f) timers)))
              ((symbol-function 'neomoon-sched-cancel) #'ignore))
      (claude-remote-act "alarm" nil)
      (claude-remote-act "alarm" nil)
      (should (= 2 claude-remote-queued))
      (should (string-match-p "queued 2" (progn (require 'claude-remote-home) (claude-remote-home--queued))))
      (should (= 1 (length posted)))      ; one at a time; the first hangs
      (should (= claude-remote-send-timeout (car (car timers))))
      (funcall (cdr (car timers)))        ; the timeout: given up, sent again
      (should (= 2 (length posted)))
      (let ((late (nth 3 (car (last posted)))) (now (nth 3 (car posted))))
        (funcall late '(200 :ok t))       ; the hung first reply, late: ignored
        (should (= 2 claude-remote-queued))
        (funcall now '(200 :ok t)))       ; the resend's: done, the next goes
      (should (= 1 claude-remote-queued))
      (should (= 3 (length posted))))))

(ert-deftest claude-remote-notify-when-active ()
  (let* ((claude-remote-dir (file-name-as-directory (make-temp-file "remote" t)))
         (claude-remote--device nil) (shown nil))
    (cl-letf (((symbol-function 'android-notifications-notify) (lambda (&rest args) (push args shown))))
      (claude-remote--notify (list :from "manager" :alarm "done" :msg "x"))
      (should-not shown)                ; never acted from here, no alarms permission
      (claude-bus--write-atomic (claude-remote--path "sent" "last") "1")
      (claude-remote--notify (list :from "manager" :alarm "done" :msg "x"))
      (should (equal (plist-get (car shown) :title) "manager: done")))))

(ert-deftest claude-remote-transcript-is-a-local-file ()
  (let* ((claude-remote-dir (file-name-as-directory (make-temp-file "remote" t)))
         (claude-remote--seen nil)
         (rec (list :kind "transcript" :source "s1" :data (list :type "user" :uuid "u1"))))
    (claude-remote--handle rec t)
    (claude-remote--handle rec t)
    (claude-remote--handle (list :kind "transcript" :source "s1" :data (list :truncated t)) t)
    (neomoon-remote-transcript-flush)
    (let ((file (expand-file-name "s1.jsonl" (claude-remote--path "transcript"))))
      (should (equal (with-temp-buffer (insert-file-contents file) (buffer-string))
                     "{\"type\":\"user\",\"uuid\":\"u1\"}\n")))))

(ert-deftest neomoon-remote-history-prepends-a-page ()
  "A copy's head fetches the lines before its first record and puts them in front."
  (let* ((claude-remote-dir (file-name-as-directory (make-temp-file "remote" t)))
         (file (expand-file-name "ops/s1.jsonl" (claude-remote--path "transcript")))
         (asked nil))
    (make-directory (file-name-directory file) t)
    (with-temp-file file (insert "{\"type\":\"user\",\"parentUuid\":\"u1\",\"uuid\":\"u2\"}\n"))
    (should-not (neomoon-remote-history-fetch (make-temp-file "elsewhere")))
    (cl-letf (((symbol-function 'claude-remote--request)
               (lambda (_method path _body callback)
                 (setq asked path)
                 (funcall callback (cons 200 (list :lines (vector (list :type "user" :uuid "u1"))))))))
      (funcall (neomoon-remote-history-fetch file)))
    (should (equal asked "history?source=ops%2Fs1&before=u2"))
    (should (equal (with-temp-buffer (insert-file-contents file) (buffer-string))
                   (concat "{\"type\":\"user\",\"uuid\":\"u1\"}\n"
                           "{\"type\":\"user\",\"parentUuid\":\"u1\",\"uuid\":\"u2\"}\n")))))

(ert-deftest claude-remote-connect-survives-a-failed-handshake ()
  "A socket that cannot even start (DNS, no route) retries, never signals."
  (let ((claude-remote-url "https://127.0.0.1:1/x/") (claude-remote--process nil)
        (_ (neomoon-sched-cancel 'remote-reconnect)) (claude-remote--retry 2) (claude-remote-key "k")
        (claude-remote-dir (file-name-as-directory (make-temp-file "remote" t))) (claude-remote--addr nil))
    (cl-letf (((symbol-function 'make-network-process) (lambda (&rest _) (error "no route"))))
      (claude-remote--connect)
      (claude-remote--connect)
      (should (neomoon-sched-next-time 'remote-reconnect))
      (should-not claude-remote--process)
      (neomoon-sched-cancel 'remote-reconnect))))

(defvar neomoon-test-var 1)

(ert-deftest claude-remote-start-loads-the-saved-settings ()
  "The phone never runs neomoon.el, so its start path loads what was saved."
  (require 'claude-settings)
  (let ((claude-settings-file (make-temp-file "settings" nil ".eld")))
    (with-temp-file claude-settings-file (prin1 '((neomoon-test-var . 7)) (current-buffer)))
    (cl-letf (((symbol-function 'claude-remote-start) #'ignore)
              ((symbol-function 'claude-remote-report-start) #'ignore))
      (homun-remote-start))
    (should (= 7 (default-value 'neomoon-test-var)))))

(ert-deftest claude-remote-compose-window-fits-buttons-and-text ()
  "On a phone layout the compose window, with a long draft and squeezed as the on-screen
keyboard does, keeps Send and Cancel in its header line and its text lines in view."
  (require 'claude-remote-home)
  (let ((neomoon-layout-phone t) (neomoon-layout-narrow-width most-positive-fixnum)
        (neomoon-layout-compose-lines claude-remote-compose-lines)
        (config (current-window-configuration)))
    (unwind-protect
        (cl-letf (((symbol-function 'frame-toggle-on-screen-keyboard) #'ignore))
          (neomoon-layout--build)
          (claude-remote-home-compose)
          (insert (mapconcat (lambda (i) (format "Line %d of a long draft" i)) (number-sequence 1 40) "\n"))
          (let ((window (neomoon-layout-window 'compose)))
            ;; the keyboard shrinks the frame: Emacs takes the lines from every window
            (window-resize window (- 2 (window-total-height window)) nil t)
            (neomoon-layout--rescale (selected-frame))
            (should (>= (window-body-height window) claude-remote-compose-lines))
            (should-not (window-parameter window 'tab-line-format))
            (should (eq 'none (window-parameter (neomoon-layout-window 'transcript) 'mode-line-format)))
            (should (equal (buffer-local-value (quote header-line-format) (window-buffer window))
                           (quote (:eval (claude-remote-home--compose-header)))))
            (should (string-match-p "To manager ▾.*Cancel.*Queue" (claude-remote-home--compose-header)))
            (let ((claude-remote-connected t))
              (should (string-match-p "Cancel.*Send *\\'" (claude-remote-home--compose-header))))
            (should-not (string-match-p "Send" (with-current-buffer (window-buffer window) (buffer-string))))))
      (when-let* ((b (get-buffer claude-remote-home-compose-buffer))) (kill-buffer b))
      (let ((ignore-window-parameters t)) (set-window-configuration config)))))

(ert-deftest claude-remote-compose-back-is-cancel ()
  "Android's Back key in the open compose box cancels: keyboard down, Talk back, draft kept."
  (require 'claude-remote-home)
  (let ((neomoon-layout-phone t) (neomoon-layout-narrow-width most-positive-fixnum)
        (neomoon-layout-compose-lines claude-remote-compose-lines)
        (config (current-window-configuration)) (hidden 0))
    (unwind-protect
        (cl-letf (((symbol-function 'frame-toggle-on-screen-keyboard)
                   (lambda (_f hide) (when hide (setq hidden (1+ hidden))))))
          (neomoon-layout--build)
          (claude-remote-home-compose)
          (with-current-buffer claude-remote-home-compose-buffer
            (insert "draft")
            (should (eq 'claude-remote-home-cancel (key-binding (kbd "<XF86Back>"))))
            (call-interactively (key-binding (kbd "<XF86Back>"))))
          (with-current-buffer claude-remote-home-compose-buffer
            (should (equal "draft" (buffer-substring-no-properties (point-min) (point-max)))))
          (should (= 1 hidden))
          (should (eq (selected-window) (neomoon-layout-window 'transcript))))
      (when-let* ((b (get-buffer claude-remote-home-compose-buffer))) (kill-buffer b))
      (let ((ignore-window-parameters t)) (set-window-configuration config)))))

(ert-deftest claude-remote-compose-idle-is-a-launcher ()
  "Not selected, the compose window is two lines with a placeholder and no action row;
selected, it has the row and its text lines (the design's Transcript and Compose)."
  (require 'claude-remote-home)
  (let ((neomoon-layout-phone t) (neomoon-layout-narrow-width most-positive-fixnum)
        (neomoon-layout-compose-lines claude-remote-compose-lines)
        (config (current-window-configuration)))
    (unwind-protect
        (cl-letf (((symbol-function 'frame-toggle-on-screen-keyboard) #'ignore))
          (neomoon-layout--build)
          (select-window (neomoon-layout-window 'transcript))
          (claude-remote-home-compose-idle)
          (let ((window (neomoon-layout-window 'compose)))
            (with-current-buffer (window-buffer window)
              (should-not header-line-format)
              (should (string-match-p "Write to manager"
                                      (overlay-get claude-remote-home--placeholder 'before-string))))
            (should (>= (window-body-height window) 2))
            ;; idle: the tabs are the main window's mode line, just above the launcher
            (should (equal '(:eval (neomoon-layout-narrow-tabs))
                           (window-parameter (neomoon-layout-window 'transcript) 'mode-line-format)))
            (should-not (window-parameter (neomoon-layout-window 'transcript) 'tab-line-format))
            (claude-remote-home-compose)
            (with-current-buffer (window-buffer window)
              (should header-line-format)
              (should-not (overlay-get claude-remote-home--placeholder 'before-string)))
            (should (eq 'none (window-parameter (neomoon-layout-window 'transcript) 'mode-line-format)))
            (should (= neomoon-layout-compose-lines
                       (claude-remote-home--full-lines (window-frame window))))
            (should (> (window-body-height window) 1))))
      (when-let* ((b (get-buffer claude-remote-home-compose-buffer))) (kill-buffer b))
      (let ((ignore-window-parameters t)) (set-window-configuration config)))))

(ert-deftest claude-remote-compose-typing-never-resizes ()
  "A change in the compose buffer redraws its placeholder only: no window resize
runs under a live touch sequence."
  (require 'claude-remote-home)
  (let ((neomoon-layout-phone t) (neomoon-layout-narrow-width most-positive-fixnum)
        (neomoon-layout-compose-lines claude-remote-compose-lines)
        (config (current-window-configuration))
        (fits 0))
    (unwind-protect
        (cl-letf (((symbol-function 'frame-toggle-on-screen-keyboard) #'ignore))
          (neomoon-layout--build)
          (claude-remote-home-compose)
          (advice-add 'neomoon-layout-fit-compose :before (lambda (&rest _) (cl-incf fits))
                      '((name . test-count)))
          (with-current-buffer (window-buffer (neomoon-layout-window 'compose))
            (should-not (memq #'claude-remote-home--compose-draw after-change-functions))
            (insert "hello") (delete-char -2) (insert "p me"))
          (should (= 0 fits)))
      (advice-remove 'neomoon-layout-fit-compose 'test-count)
      (when-let* ((b (get-buffer claude-remote-home-compose-buffer))) (kill-buffer b))
      (let ((ignore-window-parameters t)) (set-window-configuration config)))))

(ert-deftest claude-remote-compose-open-takes-the-frame ()
  "An open compose window is the frame less the header, mode and one transcript line."
  (require 'claude-remote-home)
  (cl-letf (((symbol-function 'frame-height) (lambda (&rest _) 40)))
    (should (= 37 (claude-remote-home--full-lines nil)))))

(ert-deftest neomoon-layout-no-dividers-on-android ()
  "On Android the layout leaves window dividers off: a finger on one breaks the
touch-screen code; elsewhere they stay on."
  (unwind-protect
      (progn (let ((system-type 'android)) (load (locate-library "neomoon-layout") nil t))
             (should-not window-divider-mode))
    (load (locate-library "neomoon-layout") nil t))
  (should window-divider-mode))

;; synthetic touch-screen-scroll events, 10 px each 16 ms: 625 px/s
(defun claude-remote-test--drag (t0 n)
  (dotimes (i n) (claude-remote--glide-note (list 'touchscreen-scroll (selected-window) 0 10) (+ t0 (* i 0.016)))))

(ert-deftest claude-remote-glide-velocity-from-timestamps ()
  (let ((claude-remote--glide-samples nil) (claude-remote--glide-timer t))
    (claude-remote-test--drag 100.0 10)
    ;; only the last 80 ms count, and a slow start does not drag the speed down
    (push (cons 99.0 1) (cdr (last claude-remote--glide-samples)))
    (should (< (abs (- (claude-remote--glide-velocity claude-remote--glide-samples) 625.0)) 1.0))
    (should-not (claude-remote--glide-velocity (list (cons 1.0 10))))))

(ert-deftest claude-remote-glide-decay-curve ()
  (let ((claude-remote-glide-friction 2.0) (claude-remote-glide-stop 20.0))
    (should (< (abs (- (claude-remote--glide-decay 1000.0 0.5) (* 1000 (exp -1.0)))) 1e-9))
    ;; steps compose: two halves are one whole
    (should (< (abs (- (claude-remote--glide-decay (claude-remote--glide-decay 1000.0 0.25) 0.25)
                       (claude-remote--glide-decay 1000.0 0.5)))
               1e-9))
    (should (= 0.0 (claude-remote--glide-decay 21.0 0.1)))
    (should (< (claude-remote--glide-decay -1000.0 0.1) 0))))

(ert-deftest claude-remote-glide-steps-and-stops ()
  (let ((claude-remote--glide-samples nil) (claude-remote--glide-timer t) (claude-remote--glide-speed 0.0)
        (claude-remote--glide-carry 0.0) (claude-remote--glide-rest 0.0) (moved 0)
        (touch-screen-current-tool nil))
    (cl-letf (((symbol-function 'pixel-scroll-precision-scroll-down-page) (lambda (n) (cl-incf moved n)))
              ((symbol-function 'cancel-timer) #'ignore))
      (claude-remote-test--drag 0.0 10)
      (should (claude-remote--glide-tick 0.15))  ; lift
      (should (< (abs (- claude-remote--glide-speed 625.0)) 1.0))
      (let ((now 0.15)) (while (claude-remote--glide-tick (cl-incf now 0.008))))
      ;; integral of v0 e^-kt down to the stop speed
      (should (< (abs (- moved (/ (- 625.0 20.0) claude-remote-glide-friction))) 5))
      (should (null claude-remote--glide-timer))
      ;; a finger catches a glide and a flick the same way adds to it
      (setq claude-remote--glide-timer t)
      (claude-remote-test--drag 1.0 10)
      (claude-remote--glide-tick 1.15)
      (setq touch-screen-current-tool '(1))
      (claude-remote--glide-tick 1.16)
      (should (zerop claude-remote--glide-speed))
      (setq touch-screen-current-tool nil)
      (claude-remote-test--drag 1.2 10)
      (claude-remote--glide-tick 1.35)
      (should (> claude-remote--glide-speed 1200)))))

(ert-deftest claude-remote-mirrors-any-homund-scene ()
  "A scene record of the gateway that is not an approval is shown, patched and closed here."
  (let ((neomoon-stage-dir (file-name-as-directory (make-temp-file "stage" t)))
        (neomoon-stage-scenes (make-hash-table :test #'equal))
        (rec (lambda (text)
               (list :kind "scene" :source "roll.json"
                     :data (list :id "roll" :owner_role "manager" :title "Roll" :lifetime "turn"
                                 :root (list :type "text" :id "t" :text text))))))
    (cl-letf (((symbol-function 'neomoon-stage-render) #'ignore))
      (claude-remote--handle (funcall rec "one"))
      (should (equal "one" (alist-get 'text (neomoon-stage-scene-root (neomoon-stage-scene "roll")))))
      (should (equal "manager" (neomoon-stage-scene-owner (neomoon-stage-scene "roll"))))
      (claude-remote--handle (list :kind "closed" :source "roll.json" :data (list :id "roll")))
      (should-not (gethash "roll" neomoon-stage-scenes)))))


;;; Recovery: a stream the phone's sleep cut, a gateway that drops it, a request that signals

(defmacro claude-remote-test--gateway (accepts beat &rest body)
  "Run BODY with a local plain gateway that answers each stream with 200 and, when BEAT,
one beat, then goes silent; ACCEPTS (a symbol) holds its connections, newest first."
  (declare (indent 2))
  `(let* ((,accepts nil)
          (server (make-network-process
                   :name "gw" :server t :host "127.0.0.1" :service t :family 'ipv4
                   :log (lambda (_s conn _m)
                          (push conn ,accepts)
                          (process-send-string conn (concat "HTTP/1.0 200 OK\r\n\r\n" (if ,beat ": beat\n\n" ""))))))
          (claude-remote-url (format "http://127.0.0.1:%d/x/" (process-contact server :service)))
          (claude-remote-key "k") (claude-remote-dir (file-name-as-directory (make-temp-file "remote" t)))
          (claude-remote-state-file nil) (claude-remote--cursor "c")
          (claude-remote--process nil) (_ (neomoon-sched-cancel 'remote-reconnect)) (claude-remote--watchdog nil)
          (claude-remote--lost nil) (claude-remote--retry 2) (claude-remote-connected nil)
          (claude-remote--sending nil) (claude-remote-connected-hook nil)
          ;; the device's error report would POST the log lines of a lost stream to this
          ;; gateway at once (an extra connection); nothing queued, nothing sent
          (claude-remote-report--queue nil) (claude-remote-report--sending t)
          (inhibit-message t))
     (unwind-protect (progn ,@body)
       (claude-remote-stop)
       (dolist (c ,accepts) (delete-process c))
       (delete-process server))))

(defun claude-remote-test--until (pred)
  (let ((end (+ (float-time) 5)))
    (while (and (not (funcall pred)) (< (float-time) end)) (accept-process-output nil 0.05))
    (funcall pred)))

(defun claude-remote-test--logged (re)
  (with-current-buffer (messages-buffer)
    (save-excursion (goto-char (point-min)) (re-search-forward re nil t))))

(ert-deftest claude-remote-silent-stream-reconnects ()
  "A stream that hears no beat for `claude-remote-stream-idle' (the phone slept, the connection
was cut without a FIN) is dropped, logged and opened again; the recovery is logged too."
  (claude-remote-test--gateway accepts t
    (claude-remote--connect)
    (should (claude-remote-test--until (lambda () claude-remote-connected)))
    (should (gethash 'remote-watchdog neomoon-sched--timers))
    (let ((old claude-remote--process))
      (claude-remote--watch)                    ; heard just now: kept
      (should (eq old claude-remote--process))
      (process-put old 'heard (- (float-time) 300))
      (claude-remote--watch)
      (should-not (process-live-p old))
      (should-not claude-remote-connected)
      (should claude-remote--lost)
      (should (neomoon-sched-next-time 'remote-reconnect))
      (should (claude-remote-test--logged "stream lost (silent for 3[0-9][0-9] s), reconnecting in 2 s"))
      (claude-remote--connect)                  ; the reconnect timer
      (should (claude-remote-test--until (lambda () claude-remote-connected)))
      (should-not claude-remote--lost)
      (should (= 2 (length accepts)))
      (should (claude-remote-test--logged "stream back after [0-9]+ s, 1 tries")))))

(ert-deftest claude-remote-connect-does-not-block ()
  "The connect returns before the socket is open (a gateway that never answers must not
hold the UI); the request goes out when the sentinel reports open."
  (claude-remote-test--gateway accepts t
    (let ((start (float-time)))
      (claude-remote--connect)
      (should (< (- (float-time) start) 0.5))
      (should (process-live-p claude-remote--process))
      (should-not (process-get claude-remote--process 'sent)))
    (should (claude-remote-test--until (lambda () claude-remote-connected)))
    (should (process-get claude-remote--process 'sent))))

(ert-deftest claude-remote-connect-failure-backs-off ()
  "A refused connection ends in `claude-remote--down': logged, retry timer set."
  (let* ((server (make-network-process :name "gw0" :server t :host "127.0.0.1" :service t :family 'ipv4))
         (port (process-contact server :service)))
    (delete-process server)
    (let ((claude-remote-url (format "http://127.0.0.1:%d/x/" port)) (claude-remote-key "k")
          (claude-remote-dir (file-name-as-directory (make-temp-file "remote" t)))
          (claude-remote--cursor "c") (claude-remote--process nil) (_ (neomoon-sched-cancel 'remote-reconnect))
          (claude-remote--watchdog nil) (claude-remote--lost nil) (claude-remote--retry 2)
          (claude-remote-connected nil) (claude-remote-report--queue nil) (claude-remote-report--sending t)
          (inhibit-message t))
      (unwind-protect
          (progn (claude-remote--connect)
                 (should (claude-remote-test--until (lambda () (null claude-remote--process))))
                 (should (neomoon-sched-next-time 'remote-reconnect))
                 (should claude-remote--lost))
        (claude-remote-stop)))))

(defun claude-remote-test--openssl (&rest args)
  (should (= 0 (apply #'call-process "openssl" nil nil nil args))))

(defun claude-remote-test--ca (dir name)
  "A CA called NAME in DIR: (CERT . KEY) files."
  (let ((key (expand-file-name (concat name ".key") dir)) (crt (expand-file-name (concat name ".crt") dir)))
    (claude-remote-test--openssl "req" "-x509" "-newkey" "rsa:2048" "-nodes" "-keyout" key "-out" crt
                                 "-days" "2" "-subj" (concat "/CN=" name)
                                 "-addext" "basicConstraints=critical,CA:TRUE"
                                 "-addext" "keyUsage=critical,keyCertSign,cRLSign")
    (cons crt key)))

(defun claude-remote-test--leaf (dir ca)
  "A server certificate for 127.0.0.1 signed by CA: (CERT . KEY)."
  (let ((key (expand-file-name "leaf.key" dir)) (csr (expand-file-name "leaf.csr" dir))
        (crt (expand-file-name "leaf.crt" dir)) (ext (expand-file-name "leaf.ext" dir)))
    (with-temp-file ext (insert "subjectAltName=IP:127.0.0.1\nextendedKeyUsage=serverAuth\n"))
    (claude-remote-test--openssl "req" "-newkey" "rsa:2048" "-nodes" "-keyout" key "-out" csr "-subj" "/CN=127.0.0.1")
    (claude-remote-test--openssl "x509" "-req" "-in" csr "-CA" (car ca) "-CAkey" (cdr ca) "-CAcreateserial"
                                 "-out" crt "-days" "2" "-extfile" ext)
    (cons crt key)))

(defmacro claude-remote-test--tls-gateway (pinned &rest body)
  "Run BODY against a TLS gateway whose certificate a CA signed, the client pinning the
CA PINNED (`good' or `other')."
  (declare (indent 1))
  `(let* ((dir (make-temp-file "tls" t))
          (good (claude-remote-test--ca dir "good")) (other (claude-remote-test--ca dir "other"))
          (leaf (claude-remote-test--leaf dir good))
          (probe (make-network-process :name "p" :server t :host "127.0.0.1" :service t :family 'ipv4))
          (port (process-contact probe :service))
          (_ (delete-process probe))
          (server (start-process "s_server" nil "openssl" "s_server" "-accept" (number-to-string port)
                                 "-cert" (car leaf) "-key" (cdr leaf) "-www" "-quiet"))
          (claude-remote-url (format "https://127.0.0.1:%d/x/" port)) (claude-remote-key "k")
          (claude-remote-ca-file (car (if (eq ,pinned 'good) good other)))
          (claude-remote-dir (file-name-as-directory (make-temp-file "remote" t)))
          (claude-remote--cursor "c") (claude-remote--process nil) (_ (neomoon-sched-cancel 'remote-reconnect))
          (claude-remote--watchdog nil) (claude-remote--lost nil) (claude-remote--retry 2)
          (claude-remote--addr nil) (claude-remote-state-file nil)
          (claude-remote-connected nil)
          ;; s_server -www answers once and closes: the hook is what saw the stream open
          (seen nil) (claude-remote-connected-hook (list (lambda () (setq seen t))))
          (claude-remote-report--queue nil) (claude-remote-report--sending t)
          (inhibit-message t))
     (unwind-protect (progn (sleep-for 0.5) ,@body)
       (claude-remote-stop)
       (delete-process server))))

(ert-deftest claude-remote-tls-connect-pinned-ca ()
  "The async TLS connect succeeds when the gateway's certificate chains to the pinned CA."
  (skip-unless (and (executable-find "openssl") (gnutls-available-p)))
  (claude-remote-test--tls-gateway 'good
    (claude-remote--connect)
    (should (claude-remote-test--until (lambda () seen)))))

(ert-deftest claude-remote-tls-connect-wrong-ca-fails ()
  "A certificate that does not chain to the pinned CA never connects, never sends the
request (the key) and retries with backoff."
  (skip-unless (and (executable-find "openssl") (gnutls-available-p)))
  (claude-remote-test--tls-gateway 'other
    (claude-remote--connect)
    (should (claude-remote-test--until (lambda () claude-remote--lost)))
    (should-not seen)
    (should-not claude-remote-connected)
    (should (neomoon-sched-next-time 'remote-reconnect))
    (should (claude-remote-test--logged "stream lost (cannot connect (failed"))))

(defun claude-remote-test--http (sent)
  "Run one background request; return its reply, SENT counting what was written."
  (let (reply)
    (cl-letf* ((orig (symbol-function 'process-send-string))
               ((symbol-function 'process-send-string)
                (lambda (&rest a) (cl-incf (car sent)) (apply orig a))))
      (claude-remote--http "GET" "x" nil nil (lambda (r) (setq reply r)))
      (claude-remote-test--until (lambda () reply)))
    reply))

(ert-deftest claude-remote-http-pinned-ca-answers ()
  "A background request over the async TLS path returns the status and body."
  (skip-unless (and (executable-find "openssl") (gnutls-available-p)))
  (claude-remote-test--tls-gateway 'good
    (let* ((sent (list 0)) (reply (claude-remote-test--http sent)))
      (should (eql (car reply) 200))
      (should (= 1 (car sent))))))

(ert-deftest claude-remote-http-wrong-ca-sends-nothing ()
  "A certificate off the pinned CA fails the request and nothing (the key) is sent."
  (skip-unless (and (executable-find "openssl") (gnutls-available-p)))
  (claude-remote-test--tls-gateway 'other
    (let* ((sent (list 0)) (reply (claude-remote-test--http sent)))
      (should reply)
      (should-not (car reply))
      (should (= 0 (car sent))))))

(ert-deftest claude-remote-cut-stream-reconnects-and-resends ()
  "The gateway ends the stream mid-way (a restart, a TLS abort): the sentinel logs why and
reconnects with backoff; a send in flight across the cut is resent when the stream is back."
  (claude-remote-test--gateway accepts nil
    (claude-remote--connect)
    (should (claude-remote-test--until (lambda () claude-remote-connected)))
    (delete-process (car accepts))
    (should (claude-remote-test--until (lambda () claude-remote--lost)))
    (should (claude-remote-test--logged "stream lost (.+), reconnecting in 2 s"))
    (should (= 4 claude-remote--retry))         ; backoff doubles
    (let ((posted nil))
      (setq claude-remote--sending (list (expand-file-name "a1.eld" claude-remote-dir)))
      (cl-letf (((symbol-function 'claude-remote-flush) (lambda () (push 'flush posted))))
        (claude-remote--connect)
        (should (claude-remote-test--until (lambda () claude-remote-connected))))
      (should-not claude-remote--sending)       ; given up, the flush on connect resends it
      (should (memq 'flush posted))
      (should (claude-remote-test--logged "send a1 in flight across the reconnect, resending")))))

(ert-deftest claude-remote-signalling-send-retries-soon ()
  "url.el signals before it has a connection (GnuTLS -110 in the handshake): the send is
logged and tried again in 5 s, not left in flight."
  (let* ((claude-remote-dir (file-name-as-directory (make-temp-file "remote" t)))
         (claude-remote--sending nil) (claude-remote--send-timer nil) (claude-remote-queued 0)
         (claude-remote-device "phone") (timers nil) (inhibit-message t))
    (cl-letf (((symbol-function 'claude-remote--request)
               (lambda (&rest _) (signal 'gnutls-error '("GnuTLS error: #<process x>, -110"))))
              ((symbol-function 'neomoon-sched-every)
               (lambda (_secs f _name &rest kw) (push (cons (plist-get kw :delay) f) timers)))
              ((symbol-function 'neomoon-sched-cancel) #'ignore))
      (claude-remote-act "alarm" nil)
      (should-not claude-remote--sending)
      (should (= 5 (car (car timers))))
      (should (= 1 claude-remote-queued))
      (should (claude-remote-test--logged "send phone-[0-9]+ failed: .*-110")))))

(ert-deftest claude-remote-signalling-snapshot-reconnects ()
  (let ((_ (neomoon-sched-cancel 'remote-reconnect)) (claude-remote--retry 2) (inhibit-message t))
    (cl-letf (((symbol-function 'claude-remote--request) (lambda (&rest _) (error "boom"))))
      (claude-remote--snapshot t)
      (should (neomoon-sched-next-time 'remote-reconnect))
      (neomoon-sched-cancel 'remote-reconnect)
      (should (claude-remote-test--logged "snapshot failed: boom")))))

(ert-deftest claude-remote-lost-stream-drops-url-pool ()
  "url.el pools every answered connection, keep-alive or not: a lost stream empties the pool."
  (let* ((proc (make-pipe-process :name "pooled" :noquery t))
         (url-http-open-connections (make-hash-table :test #'equal)))
    (puthash '("h" 1) (list proc) url-http-open-connections)
    (claude-remote--drop-pool)
    (should-not (process-live-p proc))
    (should (zerop (hash-table-count url-http-open-connections)))))

(ert-deftest claude-remote-roles-rows-equal-width ()
  (require 'claude-remote-home)
  (let ((claude-remote-home-role "main"))
    (cl-letf (((symbol-function 'claude-remote-home--roles) (lambda () '("main" "helper" "dispatcher")))
              ((symbol-function 'claude-role-name) (lambda (r) (if (equal r "helper") "He" r))))
      (let ((widths (mapcar (lambda (r) (string-width (cdr r))) (claude-remote-home--roles-labels))))
        (should (= 3 (length widths)))
        (should (apply #'= widths))))))

(ert-deftest claude-remote-seen-is-bounded-and-newest-first ()
  (let ((claude-remote--seen nil) (claude-remote--seen-max 4))
    (should-not (claude-remote--seen-p "a"))
    (should (claude-remote--seen-p "a"))
    (dolist (k '("b" "c" "d" "e")) (claude-remote--seen-p k))
    (should (equal (claude-remote--seen-list) '("e" "d" "c" "b")))
    (should (= (hash-table-count (car claude-remote--seen)) 4))
    (should-not (claude-remote--seen-p "a"))))

(ert-deftest claude-remote-seen-loads-the-saved-list ()
  (let* ((claude-remote--seen nil) (claude-remote--cursor nil) (claude-remote--device nil)
         (claude-remote-state-file (make-temp-file "state")))
    (with-temp-file claude-remote-state-file
      (prin1 '(:cursor "c" :seen ("new" "mid" "old")) (current-buffer)))
    (claude-remote--state-load)
    (should (equal (claude-remote--seen-list) '("new" "mid" "old")))
    (should (claude-remote--seen-p "mid"))
    (should-not (claude-remote--seen-p "fresh"))))

(ert-deftest claude-remote-start-with-a-cursor-keeps-the-role-names ()
  "A restart with a saved cursor streams on without a snapshot; the phone has no roles
file, so the names the last snapshot gave must come back from the state, not the
capitalised role key (the phone showed \"Manager\" after every restart)."
  (let* ((claude-remote--seen nil) (claude-remote--cursor nil) (claude-remote--device nil)
         (claude-role-names nil) (claude-agent-name "Manager") (neomoon-remote--state-stamp nil)
         (claude-remote-state-file (make-temp-file "state")))
    (claude-remote--names-set (claude-remote--role-names '(:manager "Tally" :mechanic "Bolt")))
    (setq claude-remote--cursor "c")
    (claude-remote--state-save)
    (setq claude-role-names nil claude-agent-name "Manager" claude-remote--cursor nil)
    (claude-remote--state-load)
    (should (equal claude-remote--cursor "c"))
    (should (equal claude-agent-name "Tally"))
    (should (equal (claude-role-name 'manager) "Tally"))
    (should (equal (claude-role-name "mechanic") "Bolt"))))

(ert-deftest claude-remote-state-without-names-keeps-the-current-ones ()
  "A state file written before names were saved does not blank them."
  (let* ((claude-remote--seen nil) (claude-remote--cursor nil) (claude-remote--device nil)
         (claude-role-names '(("manager" . "Tally"))) (claude-agent-name "Tally")
         (claude-remote-state-file (make-temp-file "state")))
    (with-temp-file claude-remote-state-file (prin1 '(:cursor "c" :seen ("k")) (current-buffer)))
    (claude-remote--state-load)
    (should (equal claude-agent-name "Tally"))
    (should (equal (claude-role-name 'manager) "Tally"))))

(ert-deftest claude-remote-seen-adopts-old-hash-table-on-reload ()
  "Loading the file over the old table-shaped state keeps its keys as the new list."
  (let ((claude-remote--seen (make-hash-table :test #'equal)))
    (puthash "old" t claude-remote--seen) (puthash "newer" t claude-remote--seen)
    (load (locate-library "claude-remote") nil t)
    (should (equal (claude-remote--seen-list) '("newer" "old")))
    (should (claude-remote--seen-p "old"))))

(ert-deftest claude-remote-upload-link-opens-in-emacs ()
  (let* ((path (expand-file-name "~/claude/.services/uploads/phone/1-a.png"))
         (s (claude-transcript--fmt-web-links (format "see [a.png](%s) ok" path))))
    (should (equal (get-text-property 6 'claude-transcript-url s) (concat "file://" path)))
    (should (null (get-text-property 1 'claude-transcript-url
                                     (claude-transcript--fmt-web-links "see [x](/etc/passwd)"))))))

(ert-deftest claude-remote-scroll-guard-survives-dead-marker ()
  "A page scroll that dies with a marker error is dropped, the window's start and
point set again and the error recorded through errwatch; end-of-buffer passes."
  (with-temp-buffer
    (insert "one\ntwo\n")
    (set-window-buffer (selected-window) (current-buffer))
    (let (recorded)
      (cl-letf (((symbol-function 'claude-errwatch-record)
                 (lambda (kind source data &rest _) (push (list kind source data) recorded))))
        (should-not (claude-remote--scroll-guard
                     (lambda (_) (error "Marker does not point anywhere")) 10))
        (should (equal recorded '(("error" "claude-remote--scroll-guard"
                                   (error "Marker does not point anywhere")))))
        (should (= (window-start) (point-min)))
        (should (eq (window-buffer) (current-buffer)))
        (should-error (claude-remote--scroll-guard (lambda (_) (signal 'end-of-buffer nil)) 10)
                      :type 'end-of-buffer)
        (should (= 1 (length recorded)))))))

(ert-deftest claude-remote-scroll-guard-starts-from-middle-row ()
  "A page scroll of a read-only page starts with point on the window's middle row,
not on the edge row pixel-scroll left it on (redisplay recentered from there next
to a tall row); text being written keeps its point."
  (with-temp-buffer
    (insert (make-string 40 ?\n))
    (set-window-buffer (selected-window) (current-buffer))
    (let (asked seen)
      (cl-letf (((symbol-function 'posn-at-x-y)
                 (lambda (_x y &rest _) (setq asked y) (list (selected-window) 20 '(0 . 0) 0))))
        (goto-char (point-max))
        (claude-remote--scroll-guard (lambda (_) (setq seen (point))) 10)
        (should (= seen (point-max)))
        (setq buffer-read-only t)
        (claude-remote--scroll-guard (lambda (_) (setq seen (point))) 10))
      (should (= asked (/ (window-body-height nil t) 2)))
      (should (= seen 20)))))

(ert-deftest claude-remote-strict-ignores-saved-nsm ()
  "A saved leaf fingerprint is neither read nor prompted for: NSM starts empty and is non-interactive."
  (let ((nsm-permanent-host-settings '(((:host "10.0.2.50:443" :fingerprint "old") . nil)))
        (nsm-noninteractive nil) (claude-remote-ca-file "/tmp/ca.pem"))
    (claude-remote--strict
     (should-not nsm-permanent-host-settings)
     (should nsm-noninteractive)
     (should gnutls-verify-error)
     (should (eq network-security-level 'high))
     (should (equal gnutls-trustfiles '("/tmp/ca.pem"))))
    (should nsm-permanent-host-settings)))

(ert-deftest claude-remote-nsm-forget-drops-gateway-host ()
  (let ((claude-remote-url "https://10.0.2.50:8789/")
        (nsm-settings-file (make-temp-file "nsm"))
        (nsm-permanent-host-settings (list (list "10.0.2.50:8789" :fingerprint "x") (list "other:1" :fingerprint "y")))
        (nsm-temporary-host-settings nil))
    (claude-remote-nsm-forget)
    (should (equal (mapcar #'car nsm-permanent-host-settings) '("other:1")))))

(ert-deftest claude-remote-popups-hidden-and-closable ()
  (let ((display-buffer-alist nil) (buf (get-buffer-create "*Warnings*")))
    (unwind-protect
        (progn
          (claude-remote-popups-setup)
          (should (string-match-p claude-remote-hidden-buffers "*Messages*"))
          (should-not (string-match-p claude-remote-hidden-buffers "*claude-compose*"))
          (should-not (display-buffer buf))
          (let ((w (split-window)))
            (claude-remote--close-pills)
            (should (window-parameter w 'header-line-format))
            ;; The header line is drawn with its window selected; the pill is a neomoon-button
            ;; whose tap, mouse or touch, closes that window whatever is selected then
            (let* ((pill (with-selected-window w (claude-remote--close-header)))
                   (pos (string-match "Close" pill)))
              (should (eq (get-text-property pos 'neomoon-button-role pill) 'secondary))
              (should (lookup-key (get-text-property pos 'keymap pill) [header-line touchscreen-begin]))
              (funcall (lookup-key (get-text-property pos 'keymap pill) [header-line mouse-1]))
              (should-not (window-live-p w)))))
      (remove-hook 'window-configuration-change-hook #'claude-remote--close-pills)
      (kill-buffer buf))))

(ert-deftest claude-remote-compose-header-keeps-send-when-narrow ()
  "A narrow pane (the unfolded phone's left side) drops secondary buttons, never Send."
  (require 'claude-remote-home)
  (let ((claude-remote-connected t) (claude-remote-home-role "manager"))
    (should (string-match-p "Cancel.*Attach.*Send *\\'" (claude-remote-home--compose-header 100000)))
    (let ((narrow (claude-remote-home--compose-header (* 20 (frame-char-width)))))
      (should (string-match-p "Send *\\'" narrow))
      (should-not (string-match-p "Attach" narrow)))
    (should (string-match-p "\\` *Send *\\'" (claude-remote-home--compose-header 1)))))

(ert-deftest claude-remote-state-keeps-every-remembered-key ()
  "A restart must not replay transcript lines: the state file holds every key the phone remembers."
  (should (>= neomoon-remote-state-keys claude-remote--seen-max)))

(ert-deftest claude-remote-state-save-skips-an-unchanged-state ()
  "The phone printed 8000 keys each save; with nothing new it writes nothing."
  (let* ((claude-remote--seen nil) (claude-remote--cursor "c") (claude-remote--device "d")
         (neomoon-remote--state-stamp nil)
         (claude-remote-state-file (make-temp-file "state")) (writes 0))
    (claude-remote--seen-p "k1")
    (cl-letf (((symbol-function 'claude-bus--write-atomic) (lambda (&rest _) (cl-incf writes))))
      (claude-remote--state-save)
      (claude-remote--state-save)
      (should (= writes 1))
      (claude-remote--seen-p "k2")
      (claude-remote--state-save)
      (should (= writes 2))
      (setq claude-remote--cursor "c2")
      (claude-remote--state-save)
      (should (= writes 3)))))

(defmacro claude-remote-test--with-plain(reply-fn &rest body)
  "Run BODY against a plain HTTP/1.0 gateway on a free port; REPLY-FN gets the client
of each request and sends the reply."
  (declare (indent 1))
  `(let* ((server (make-network-process
                   :name "gwh" :server t :host "127.0.0.1" :service t :family 'ipv4
                   :noquery t :coding 'binary
                   :filter (lambda (c s) (when (string-match-p "\r\n\r\n" s) (funcall ,reply-fn c)))))
          (claude-remote-url (format "http://127.0.0.1:%d/x/" (process-contact server :service)))
          (claude-remote-key "k") (claude-remote-ca-file nil)
          (claude-remote--addr nil) (claude-remote-state-file nil) (inhibit-message t))
     (unwind-protect (progn ,@body) (delete-process server))))

(ert-deftest claude-remote-http-truncated-body-fails ()
  "A reply that closes before its Content-Length is an error, a whole one is not."
  (claude-remote-test--with-plain
      (lambda (c) (process-send-string c "HTTP/1.0 200 OK\r\nContent-Length: 10\r\n\r\nabc") (delete-process c))
    (let (reply)
      (claude-remote--http "GET" "x" nil nil (lambda (r) (setq reply r)))
      (should (claude-remote-test--until (lambda () reply)))
      (should-not (car reply))
      (should (string-match-p "closed early (3 of 10" (cdr reply)))))
  (claude-remote-test--with-plain
      (lambda (c) (process-send-string c "HTTP/1.0 200 OK\r\ncontent-length: 3\r\n\r\nabc") (delete-process c))
    (let (reply)
      (claude-remote--http "GET" "x" nil nil (lambda (r) (setq reply r)))
      (should (claude-remote-test--until (lambda () reply)))
      (should (equal reply '(200 . "abc"))))))

(ert-deftest claude-remote-download-truncated-writes-nothing ()
  (let ((file (make-temp-name (expand-file-name "dl" temporary-file-directory))) res)
    (claude-remote-test--with-plain
        (lambda (c) (process-send-string c "HTTP/1.0 200 OK\r\nContent-Length: 10\r\n\r\nabc") (delete-process c))
      (claude-remote-download "n" file (lambda (r) (setq res r)))
      (should (claude-remote-test--until (lambda () res)))
      (should-not (car res))
      (should-not (file-exists-p file)))))

(ert-deftest claude-remote-http-steady-slow-download-outlives-timeout ()
  "Bytes keep arriving: the transfer outlasts the inactivity timeout; silence still times out."
  (let ((claude-remote-http-timeout 2))
    (claude-remote-test--with-plain
        (lambda (c)
          (process-send-string c "HTTP/1.0 200 OK\r\nContent-Length: 8\r\n\r\n")
          (dotimes (i 8)
            (run-at-time (* 0.6 (1+ i)) nil
                         (lambda () (when (process-live-p c) (process-send-string c "x")
                                           (when (= i 7) (delete-process c)))))))
      (let ((t0 (float-time)) reply)
        (claude-remote--http "GET" "x" nil nil (lambda (r) (setq reply r)))
        (should (claude-remote-test--until (lambda () reply)))
        (should (> (- (float-time) t0) 2))
        (should (equal reply '(200 . "xxxxxxxx"))))))
  (let ((claude-remote-http-timeout 1))
    (claude-remote-test--with-plain (lambda (_c) nil)
      (let (reply)
        (claude-remote--http "GET" "x" nil nil (lambda (r) (setq reply r)))
        (should (claude-remote-test--until (lambda () reply)))
        (should (equal (cdr reply) "the gateway timed out"))))))

(ert-deftest claude-remote-home-opens-on-any-system ()
  "The home view is set up for a laptop client too, not only Android."
  (let ((system-type 'gnu/linux) (after-init-time nil) (inhibit-startup-screen nil)
        (emacs-startup-hook nil) (claude-remote-connected-hook nil) (calls nil))
    (cl-letf (((symbol-function 'claude-remote-home-text-restore) (lambda () (push 'restore calls))))
      (claude-remote--home-open))
    (should (memq 'restore calls))
    (should (fboundp 'claude-remote-home))
    (should inhibit-startup-screen)
    (should (memq 'claude-remote-home emacs-startup-hook))
    (should (memq 'claude-remote-home-draw claude-remote-connected-hook))))
