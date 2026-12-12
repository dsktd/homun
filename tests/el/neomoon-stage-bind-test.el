;;; neomoon-stage-bind-test.el --- ERT for live bindings and stale alarms -*- lexical-binding: t -*-

(require 'ert)
(require 'neomoon-stage-bind)
(require 'claude-bus)

(defvar neomoon-stage-bind-test--now 100.0)

(defmacro neomoon-stage-bind-test--with (&rest body)
  `(let* ((neomoon-stage-dir (file-name-as-directory (make-temp-file "stage" t)))
          (neomoon-stage-scenes (make-hash-table :test #'equal))
          (neomoon-stage-bindings (make-hash-table :test #'equal))
          (neomoon-stage-bind--times (make-hash-table :test #'equal))
          (neomoon-stage-bind--born (make-hash-table :test #'equal))
          (neomoon-stage-bind--dirty nil) (neomoon-stage-bind--alarmed nil) (neomoon-stage-stale nil)
          (neomoon-stage-bind--no-timer t)
          (neomoon-stage-bind-test--now 100.0) (alarms nil)
          (neomoon-stage-bind-time-function (lambda () neomoon-stage-bind-test--now))
          (neomoon-stage-bind-alarm-function (lambda (m) (push m alarms)))
          (neomoon-clock--clients nil))
     (cl-letf (((symbol-function 'neomoon-clock-dirty) #'ignore))
       (unwind-protect (progn ,@body)
         (dolist (b (buffer-list))
           (when (string-prefix-p "*stage " (buffer-name b)) (kill-buffer b)))
         (delete-directory neomoon-stage-dir t)))))

(defconst neomoon-stage-bind-test--root
  '((type . "meter") (id . "m") (value . ((bind . "state.job.pct"))) (label . "job")))

(ert-deftest neomoon-stage-bind-publish-updates-in-one-frame ()
  (neomoon-stage-bind-test--with
   (neomoon-stage-show "manager" "job" "Job" neomoon-stage-bind-test--root nil 1000)
   (neomoon-stage-publish "state.job.pct" 0.5)
   (funcall (cdr (assoc 'stage-bind neomoon-clock--clients)) nil)
   (should (string-match-p "50%" (with-current-buffer "*stage job*" (buffer-string))))
   (neomoon-stage-publish "state.job.pct" 0.9)
   (should (string-match-p "50%" (with-current-buffer "*stage job*" (buffer-string))))
   (funcall (cdr (assoc 'stage-bind neomoon-clock--clients)) nil)
   (should (string-match-p "90%" (with-current-buffer "*stage job*" (buffer-string))))))

(ert-deftest neomoon-stage-bind-silence-alarms-once-then-recovers ()
  (neomoon-stage-bind-test--with
   (neomoon-stage-show "manager" "job" "Job" neomoon-stage-bind-test--root nil 1000)
   (neomoon-stage-publish "state.job.pct" 0.5)
   (setq neomoon-stage-bind-test--now 100.5) (neomoon-stage-bind-check)
   (should-not alarms)
   (setq neomoon-stage-bind-test--now 102.0) (neomoon-stage-bind-check) (neomoon-stage-bind-check)
   (should (= 1 (length alarms)))
   (should (string-match-p "job" (car alarms)))
   (should (member "state.job.pct" neomoon-stage-stale))
   (should (eq 'neomoon-stage-stale
               (get-text-property 0 'face (neomoon-stage-text neomoon-stage-bind-test--root))))
   (neomoon-stage-publish "state.job.pct" 0.6)
   (should-not neomoon-stage-stale)))

(ert-deftest neomoon-stage-bind-bus-message-publishes-scalars-and-strings ()
  (neomoon-stage-bind-test--with
   (neomoon-stage-bind--message '(:alarm "state.job.pct" :msg "0.25"))
   (should (= 0.25 (gethash "state.job.pct" neomoon-stage-bindings)))
   (neomoon-stage-bind--message '(:alarm "stage.t.frac" :msg "0"))
   (neomoon-stage-bind--message '(:alarm "stage.t.phase" :msg "\"compiling 3 of 9\""))
   (neomoon-stage-bind--message '(:alarm "stage.t.raw" :msg "plain words"))
   (should (= 0 (gethash "stage.t.frac" neomoon-stage-bindings)))
   (should (equal "compiling 3 of 9" (gethash "stage.t.phase" neomoon-stage-bindings)))
   (should (equal "plain words" (gethash "stage.t.raw" neomoon-stage-bindings)))))

(ert-deftest neomoon-stage-bind-other-topics-go-to-the-unhandled-log ()
  (neomoon-stage-bind-test--with
   (let (logged)
     (cl-letf (((symbol-function 'claude-bus-unhandled)
                (lambda (_inbox m why) (push (cons (plist-get m :alarm) why) logged))))
       (neomoon-stage-bind--message '(:alarm "dashboard" :msg "hi"))
       (neomoon-stage-bind--message '(:alarm "state.x" :msg "1")))
     (should (equal (mapcar #'car logged) '("dashboard"))))))

(ert-deftest neomoon-stage-bind-dotted-path-reads-into-an-object ()
  (neomoon-stage-bind-test--with
   (let ((root '((type . "text") (id . "p") (text . ((bind . "stage.t.p.phase"))))))
     (neomoon-stage-show "manager" "path" "Path" root nil 1000)
     (should-not (neomoon-stage-value '((bind . "stage.t.p.phase"))))
     (neomoon-stage-publish "stage.t.p" '((phase . "build") (n . ((k . 2)))))
     (should (equal "build" (neomoon-stage-value '((bind . "stage.t.p.phase")))))
     (should (= 2 (neomoon-stage-value '((bind . "stage.t.p.n.k")))))
     (should-not (neomoon-stage-value '((bind . "stage.t.p.nope"))))
     (funcall (cdr (assoc 'stage-bind neomoon-clock--clients)) nil)
     (should (string-match-p "build" (with-current-buffer "*stage path*" (buffer-string))))
     (should (equal "build" (alist-get 'stage.t.p.phase (alist-get 'bound (neomoon-stage-get "path"))))))))

(ert-deftest neomoon-stage-bind-dotted-path-is-fresh-with-its-object ()
  (neomoon-stage-bind-test--with
   (neomoon-stage-show "manager" "path" "Path"
                     '((type . "text") (id . "p") (text . ((bind . "stage.t.p.phase")))) nil 1000)
   (neomoon-stage-publish "stage.t.p" '((phase . "build")))
   (setq neomoon-stage-bind-test--now 100.5) (neomoon-stage-bind-check)
   (should-not neomoon-stage-stale)
   (setq neomoon-stage-bind-test--now 102.0) (neomoon-stage-bind-check)
   (should (member "stage.t.p.phase" neomoon-stage-stale))
   (neomoon-stage-publish "stage.t.p" '((phase . "done")))
   (should-not neomoon-stage-stale)))

(ert-deftest neomoon-stage-bind-mirrors-scenes-and-topics-for-the-relay ()
  (neomoon-stage-bind-test--with
   (let* ((neomoon-root (file-name-as-directory (make-temp-file "mirror" t)))
          (neomoon-stage-bind--mirror-no-wait t))
     (neomoon-stage-show "manager" "a" "A" neomoon-stage-bind-test--root nil 1000)
     (neomoon-stage-show "manager" "b" "B" neomoon-stage-bind-test--root nil 1000)
     (neomoon-stage-publish "state.job.pct" 0.5)
     (let* ((doc (json-parse-string
                  (with-temp-buffer (insert-file-contents (neomoon-root-file ".services/emacs/next/stage.json"))
                                    (buffer-string))
                  :object-type 'alist :null-object nil))
            (scenes (alist-get 'scenes doc)))
       (should (= 0 (alist-get 'rank (alist-get 'b scenes))))
       (should (= 1 (alist-get 'rank (alist-get 'a scenes))))
       (should (equal "manager" (alist-get 'owner (alist-get 'a scenes))))
       (should (equal "B" (alist-get 'title (alist-get 'b scenes))))
       (should (= 0.5 (alist-get 'state\.job\.pct (alist-get 'topics doc)))))
     (delete-directory neomoon-root t))))

(ert-deftest neomoon-stage-bind-a-burst-walks-the-scenes-once ()
  "Thirty publishes between two frames read each scene's topics once, not thirty times."
  (neomoon-stage-bind-test--with
   (neomoon-stage-show "manager" "job" "Job" neomoon-stage-bind-test--root nil 1000)
   (let ((walks 0) (orig (symbol-function 'neomoon-stage--topics)))
     (cl-letf (((symbol-function 'neomoon-stage--topics) (lambda (n) (cl-incf walks) (funcall orig n))))
       (dotimes (i 30) (neomoon-stage-publish "state.job.pct" (/ i 30.0)))
       (funcall (cdr (assoc 'stage-bind neomoon-clock--clients)) nil)
       (should (<= walks 3))
       (should (string-match-p "97%" (with-current-buffer "*stage job*" (buffer-string))))))))
