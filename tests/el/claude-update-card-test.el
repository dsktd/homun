;;; claude-update-card-test.el --- ERT for the update card (claude-update.el) -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -L container/emacs/widgetry -l tests/el/claude-update-card-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'claude-update)

(ert-deftest claude-update-card-phases ()
  (let ((claude-update-card--dismissed 0))
    (should-not (claude-update-card-phase nil nil nil 1000))
    (should (equal (claude-update-card-phase '("building" 990 "14/31") nil nil 1000)
                   '(:phase building :since 990 :step 14 :total 31)))
    (should (null (plist-get (claude-update-card-phase '("building" 990 "0/0") nil nil 1000) :step)))
    (should-not (claude-update-card-phase '("building" 1 "3/4") nil nil 5000))
    (should (eq (plist-get (claude-update-card-phase '("ready" 990 "x") nil t 1000) :phase) 'staged))
    (should (eq (plist-get (claude-update-card-phase '("ready" 100 "x") nil t 9999) :phase) 'staged))
    (should-not (claude-update-card-phase '("ready" 100 "x") nil nil 9999))
    (should (eq (plist-get (claude-update-card-phase nil '("running" . 995) t 1000) :phase) 'recreating))
    (should (eq (plist-get (claude-update-card-phase nil '("done" . 990) nil 1000) :phase) 'done))
    (should-not (claude-update-card-phase nil '("done" . 900) nil 1000))
    (should (plist-get (claude-update-card-phase '("failed" 100 nil) nil nil 9999) :failed))
    (let ((claude-update-card--dismissed 200))
      (should-not (claude-update-card-phase '("failed" 100 nil) nil nil 9999)))))

;; The stepper marks steps before the phase done, the phase now (both recreates at once).
(ert-deftest claude-update-card-steps ()
  (should (equal (mapcar #'cdr (claude-update-card-step-states 'building)) '(now next next next next)))
  (should (equal (mapcar #'cdr (claude-update-card-step-states 'staged)) '(done now next next next)))
  (should (equal (mapcar #'cdr (claude-update-card-step-states 'recreating)) '(done done now now next)))
  (should (equal (mapcar #'cdr (claude-update-card-step-states 'done)) '(done done done done done)))
  (should (eq (cdar (claude-update-card-step-states 'failed)) 'failed)))

(ert-deftest claude-update-card-eta ()
  (should (= (claude-update-card-eta 10 30 100) 200.0))
  (should-not (claude-update-card-eta nil nil 100))
  (should-not (claude-update-card-eta 0 30 100))
  (should-not (claude-update-card-eta 30 30 100)))

;; The card is a valid Stage scene in each phase, with its buttons, and draws in a buffer.
(ert-deftest claude-update-card-draws ()
  (dolist (info '((:phase building :since 900 :step 14 :total 31) (:phase staged :since 990)
                  (:phase recreating :since 990) (:phase done :since 990)
                  (:phase failed :since 990 :failed t)))
    (let* ((scene (neomoon-stage-validate (claude-update-card-scene info 1000)))
           (text (neomoon-stage-text scene)))
      (should (string-match-p "launcher" text))
      (should (string-match-p "Show log" text))
      (should (eq (and (string-match-p "Dismiss" text) t) (eq (plist-get info :phase) 'failed)))
      (with-temp-buffer
        (neomoon-stage-insert scene 400)
        (should (string-match-p "Build  →" (buffer-string)))))))

;; The 3 s tick builds the card again only when what it shows changed
(ert-deftest claude-update-card-root-is-kept-while-unchanged ()
  (let ((claude-update-card--built nil) (built 0)
        (info '(:phase building :since 900 :step 14 :total 31)))
    (cl-letf* ((scene (symbol-function 'claude-update-card-scene))
               ((symbol-function 'claude-update-card-scene)
                (lambda (i now) (cl-incf built) (funcall scene i now)))
               ((symbol-function 'claude-update-card--rev) (lambda () "abcdef01")))
      (let ((root (claude-update-card--root info 1000)))
        (should (eq (claude-update-card--root info 1000.5) root))
        (should (= built 1))
        (should-not (eq (claude-update-card--root '(:phase building :since 900 :step 15 :total 31) 1001)
                        root))
        (should (= built 2))))))

(ert-deftest claude-update-live-toggle-writes-only-the-live-request ()
  "The desktop toggle files `live' with on or off in the cockpit spool, after a Yes."
  (let* ((dir (make-temp-file "host" t))
         (claude-update-host-dir dir))
    (make-directory (expand-file-name "requests/cockpit" dir) t)
    (with-temp-file (expand-file-name "live.json" dir) (insert "{\"state\":\"on\",\"rev\":\"abcdef0123\"}"))
    (with-temp-file (expand-file-name "state.json" dir) (insert "{\"pin\":\"1234567890\"}"))
    (should (equal (claude-update-code) '(:state "on" :rev "abcdef0" :pin "1234567" :why nil)))
    (should (equal (claude-update-live-target) "off"))
    (should (member "update-live" (mapcar (lambda (b) (alist-get 'id b)) (claude-update-card--buttons 'staged))))
    (cl-letf (((symbol-function 'claude-confirm) (lambda (&rest _) nil)))
      (claude-update-live-toggle))
    (should-not (directory-files (expand-file-name "requests/cockpit" dir) nil "\\.json\\'"))
    (cl-letf (((symbol-function 'claude-confirm) (lambda (&rest _) t)))
      (claude-update-live-toggle))
    (let* ((files (directory-files (expand-file-name "requests/cockpit" dir) t "\\.json\\'"))
           (req (with-temp-buffer (insert-file-contents (car files))
                  (json-parse-buffer :object-type 'alist))))
      (should (= 1 (length files)))
      (should (equal (alist-get 'kind req) "live"))
      (should (equal (alist-get 'action (alist-get 'args req)) "off")))))

(provide 'claude-update-card-test)

(ert-deftest claude-glance-update-is-null-when-idle ()
  (require 'claude-glance)
  (cl-letf (((symbol-function 'claude-update-card--current) (lambda () nil)))
    (should (eq (claude-glance--update) :null)))
  (cl-letf (((symbol-function 'claude-update-card--current)
             (lambda () '(:phase staged :since 990)))
            ((symbol-function 'claude-update-card--rev) (lambda () "abc12345"))
            ((symbol-function 'claude-update--restart-block) (lambda () nil)))
    (let ((u (claude-glance--update)))
      (should (equal (plist-get u :phase) "staged"))
      (should (equal (plist-get u :rev) "abc12345")))))

(ert-deftest claude-update-card-tick-looks-rarely-while-calm ()
  (let ((looks 0) (phase nil) (claude-update-card--calm-at nil))
    (cl-letf (((symbol-function 'claude-update-card--current) (lambda () (cl-incf looks) phase))
              ((symbol-function 'claude-update-card--show) #'ignore))
      (dotimes (_ 5) (claude-update-card--tick))
      (should (= looks 1))
      ;; A build is looked at every tick
      (setq claude-update-card--calm-at nil phase '(:phase building :since 1 :step 1 :total 2) looks 0)
      (dotimes (_ 3) (claude-update-card--tick))
      (should (= looks 3))
      ;; Dismissing looks at once
      (setq phase nil claude-update-card--calm-at (float-time) looks 0)
      (claude-update-card-dismiss)
      (should (= looks 1)))))

(ert-deftest claude-update-read-parses-an-unchanged-file-once ()
  (let* ((dir (make-temp-file "upd" t)) (claude-update-dir dir)
         (claude-update--paths (make-hash-table :test #'equal)) (parses 0))
    (unwind-protect
        (progn
          (write-region "ready 5 x" nil (expand-file-name "stage-state" dir) nil 'quiet)
          (cl-letf (((symbol-function 'claude-update--trimmed)
                     (lambda () (cl-incf parses) (string-trim (buffer-string)))))
            (dotimes (_ 4) (should (equal (claude-update--stage) '("ready" 5 "x"))))
            (should (= parses 1))))
      (delete-directory dir t))))

(ert-deftest claude-update-stage-and-state-parse-an-unchanged-file-once ()
  (let* ((dir (make-temp-file "upd" t)) (claude-update-dir dir)
         (claude-update--paths (make-hash-table :test #'equal))
         (claude-update--parsed (make-hash-table :test #'eq)))
    (unwind-protect
        (progn
          (write-region "ready 5 x" nil (expand-file-name "stage-state" dir) nil 'quiet)
          (write-region "done 7" nil (expand-file-name "state" dir) nil 'quiet)
          (should (eq (claude-update--stage) (claude-update--stage)))
          (should (eq (claude-update--state) (claude-update--state)))
          (should (equal (claude-update--state) '("done" . 7)))
          ;; A changed file is parsed again
          (write-region "failed 9" nil (expand-file-name "state" dir) nil 'quiet)
          (should (equal (claude-update--state) '("failed" . 9))))
      (delete-directory dir t))))

(ert-deftest claude-update-code-builds-unchanged-files-once ()
  (let* ((dir (make-temp-file "host" t)) (claude-update-host-dir dir))
    (unwind-protect
        (progn
          (write-region "{\"state\":\"on\",\"rev\":\"abcdef0123\"}" nil (expand-file-name "live.json" dir) nil 'quiet)
          (write-region "{\"pin\":\"1234567890\"}" nil (expand-file-name "state.json" dir) nil 'quiet)
          (let ((code (claude-update-code)))
            (should (eq code (claude-update-code)))
            (should (equal (plist-get code :pin) "1234567"))
            ;; A changed file builds it again
            (write-region "{\"state\":\"off\",\"rev\":\"abcdef0123\"}" nil (expand-file-name "live.json" dir) nil 'quiet)
            (should (equal (plist-get (claude-update-code) :state) "off"))))
      (delete-directory dir t))))

(ert-deftest claude-update-busy-splits-an-unchanged-file-once ()
  (let* ((file (make-temp-file "busy")) (claude-update-busy-file file) (claude-update--busy-lines nil))
    (unwind-protect
        (progn
          (write-region "agent a\nagent b\n" nil file nil 'quiet)
          (should (equal (claude-update--busy) '("agent a" "agent b")))
          (should (eq (claude-update--busy) (claude-update--busy)))
          (write-region "agent c\n" nil file nil 'quiet)
          (should (equal (claude-update--busy) '("agent c"))))
      (delete-file file))))
