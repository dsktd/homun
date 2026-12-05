;;; neomoon-builds-test.el --- ERT for the Builds section of the Work page -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -L container/emacs/widgetry -l tests/el/neomoon-builds-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'cl-lib)
(require 'neomoon-work)
(require 'neomoon-builds)
(require 'neomoon-app-builds)

(defun neomoon-builds-test--json (id state &rest extra)
  "A progress record as the build wrapper writes it, with EXTRA plist overrides."
  (let ((rec (list :id id :tool "cargo" :cmd "cargo build" :cwd "/tmp/p" :total 80 :done 12
                   :current "serde" :eta_s 45 :first_error nil :state state
                   :pid 4242 :pgid 4242 :where (if (file-exists-p "/run/.containerenv") "container" "host")
                   :log "/tmp/p/b.log" :updated (float-time))))
    (while extra (setq rec (plist-put rec (pop extra) (pop extra))))
    (json-serialize rec :null-object nil)))

(defun neomoon-builds-test--write (dir id text)
  (let ((tmp (expand-file-name (concat id ".json.tmp") dir)))
    (write-region text nil tmp nil 'quiet)
    (rename-file tmp (expand-file-name (concat id ".json") dir) t)))

(defmacro neomoon-builds-test--page (&rest body)
  "Run BODY with the Work page open on a temp progress directory `dir' holding one running build."
  (declare (indent 0))
  `(let* ((dir (make-temp-file "builds" t))
          (neomoon-builds-dir dir)
          (neomoon-trains-file "/nowhere/trains.json")
          (neomoon-work--folds nil)
          (neomoon-work-groups-file "/nowhere/groups.eld")
          (neomoon-work-tracker-file "/nowhere/tracker.org")
          (neomoon-work-queue-file "/nowhere/queue.jsonl"))
     (neomoon-builds-test--write dir "p-1" (neomoon-builds-test--json "p-1" "running"))
     (unwind-protect
         (with-current-buffer (neomoon-work-page) ,@body)
       (neomoon-builds-unwatch)
       (when (get-buffer neomoon-work-buffer) (kill-buffer neomoon-work-buffer))
       (delete-directory dir t))))

(ert-deftest neomoon-builds-section-shows-meter-crate-and-eta ()
  (neomoon-builds-test--page
    (let ((text (buffer-string)))
      (should (string-match-p "Builds" text))
      (should (string-match-p "12/80" text))
      (should (string-match-p "serde" text))
      (should (string-match-p "0:45" text))
      (should (string-match-p "cargo build" text)))))

(ert-deftest neomoon-builds-no-section-without-builds ()
  (let* ((dir (make-temp-file "builds" t)) (neomoon-builds-dir dir)
         (neomoon-trains-file "/nowhere/trains.json") (neomoon-work--folds nil)
         (neomoon-work-groups-file "/nowhere/groups.eld")
         (neomoon-work-tracker-file "/nowhere/tracker.org")
         (neomoon-work-queue-file "/nowhere/queue.jsonl"))
    (unwind-protect
        (with-current-buffer (neomoon-work-page)
          (should-not (string-match-p "Builds" (buffer-string)))
          (should-not (neomoon-builds-node)))
      (neomoon-builds-unwatch)
      (when (get-buffer neomoon-work-buffer) (kill-buffer neomoon-work-buffer))
      (delete-directory dir t))))

(ert-deftest neomoon-builds-first-error-shows-as-soon-as-written ()
  (neomoon-builds-test--page
    (should-not (string-match-p "E0308" (buffer-string)))
    (neomoon-builds-test--write dir "p-1" (neomoon-builds-test--json
                                         "p-1" "running" :first_error "src/main.rs:1:25 error[E0308]: mismatched types"))
    (neomoon-builds--event (list 1 'renamed (expand-file-name "p-1.json.tmp" dir) (expand-file-name "p-1.json" dir)))
    (should (string-match-p "src/main.rs:1:25 error\\[E0308\\]" (buffer-string)))))

(ert-deftest neomoon-builds-file-change-redraws-in-place ()
  (neomoon-builds-test--page
    (neomoon-builds-test--write dir "p-1" (neomoon-builds-test--json "p-1" "running" :done 40))
    (neomoon-builds--event (list 1 'changed (expand-file-name "p-1.json" dir)))
    (should (string-match-p "40/80" (buffer-string)))
    (should-not (string-match-p "12/80" (buffer-string)))))

(ert-deftest neomoon-builds-ignores-events-of-other-files ()
  (neomoon-builds-test--page
    (let ((before (buffer-string)))
      (neomoon-builds-test--write dir "p-1" (neomoon-builds-test--json "p-1" "running" :done 40))
      (neomoon-builds--event (list 1 'changed (expand-file-name "other.txt" dir)))
      (should (equal before (buffer-string))))))

(ert-deftest neomoon-builds-watches-the-directory-while-the-page-lives ()
  (neomoon-builds-test--page
    (should (file-notify-valid-p neomoon-builds--watch))
    (let ((w neomoon-builds--watch))
      (kill-buffer neomoon-work-buffer)
      (should-not (file-notify-valid-p w)))))

(ert-deftest neomoon-builds-a-finished-build-drops-its-actions ()
  (neomoon-builds-test--page
    (should (string-match-p "Cancel" (buffer-string)))
    (neomoon-builds-test--write dir "p-1" (neomoon-builds-test--json "p-1" "done" :done 80 :eta_s 0))
    (neomoon-builds--event (list 1 'changed (expand-file-name "p-1.json" dir)))
    (should-not (string-match-p "Cancel" (buffer-string)))
    ;; nothing runs now: the section is collapsed to its summary
    (should (string-match-p "Builds · 1 finished" (buffer-string)))
    (should-not (string-match-p "80/80" (buffer-string)))))

(ert-deftest neomoon-builds-one-line-per-project-newest-first ()
  (let* ((now (float-time))
         (old (list :cwd "/w/a" :cmd "make" :state "done" :updated (- now 500)))
         (new (list :cwd "/w/a" :cmd "cargo test" :state "failed" :started (- now 112) :updated (- now 100)))
         (other (list :cwd "/w/b" :cmd "nix build" :state "running" :updated now)))
    (should (equal (mapcar (lambda (b) (plist-get b :cmd))
                           (neomoon-builds-shown (list other new old)))
                   '("nix build" "cargo test")))
    (should (equal (neomoon-builds--summary (neomoon-builds-shown (list other new old)))
                   "Builds · 1 running · 1 finished, 1 failed"))))

(ert-deftest neomoon-builds-finished-is-one-dim-line-and-fold-holds ()
  (let ((neomoon-work--folds (list (cons '(builds) t)))
        (now (float-time)))
    (with-temp-buffer
      (neomoon-builds-print (list (list :cwd "/w/a" :cmd "cargo test" :state "failed"
                                      :started (- now 112) :updated (- now 100))))
      (should (string-match-p "^  ✗ a · cargo test · 12s · 1m ago$" (buffer-string)))
      (should (eq (get-text-property (point-min) 'keymap) neomoon-fold-glyph-map))
      (should (functionp (get-text-property (point-min) 'neomoon-fold-command)))
      (should (equal (get-text-property (point-min) 'neomoon-work-fold) '(builds))))))

(ert-deftest neomoon-work-flash-on-a-changed-build-and-group ()
  "A section lights briefly when its state changed since the last draw, never on the first."
  (let ((neomoon-work--folds (list (cons '(builds) t)))
        (neomoon-work--seen (make-hash-table :test #'equal))
        (widgetry-activity--pulses nil)
        (now (float-time)))
    (cl-flet ((draw (state)
                (with-temp-buffer
                  (neomoon-builds-print (list (list :cwd "/w/a" :cmd "make" :state state
                                                    :started (- now 5) :updated now)))
                  (length widgetry-activity--pulses))))
      (should (= (draw "running") 0))
      (should (= (draw "running") 0))
      (should (= (draw "done") 1)))
    (with-temp-buffer
      (insert "group\n")
      (neomoon-work-flash-if-changed 'g "2 agents" (point-min) (point-max))
      (should (= (length widgetry-activity--pulses) 1)) ; the first sight adds none
      (neomoon-work-flash-if-changed 'g "3 agents" (point-min) (point-max))
      (should (= (length widgetry-activity--pulses) 2)))))

(ert-deftest neomoon-builds-open-by-default-only-while-running ()
  (let ((neomoon-work--folds nil))
    (should (neomoon-builds-open-p (list (list :state "running"))))
    (should-not (neomoon-builds-open-p (list (list :state "done"))))))

(ert-deftest neomoon-builds-cancel-sends-sigint-to-the-process-group ()
  (let (calls)
    (cl-letf (((symbol-function 'call-process)
               (lambda (&rest args) (push args calls) 0)))
      (neomoon-builds-cancel (list :pgid 4242 :where (neomoon-builds--where))))
    (should (equal (car calls) '("kill" nil nil nil "-INT" "--" "-4242")))))

(ert-deftest neomoon-builds-nice-renices-the-group-to-19 ()
  (let (calls)
    (cl-letf (((symbol-function 'call-process)
               (lambda (&rest args) (push args calls) 0)))
      (neomoon-builds-nice (list :pgid 4242 :where (neomoon-builds--where))))
    (should (equal (car calls) '("renice" nil nil nil "-n" "19" "-g" "4242")))))

(ert-deftest neomoon-builds-another-side-gets-a-control-file ()
  "A build in another container (its own pid space) is asked through <id>.ctl, which its
filter acts on; nothing is signalled from here."
  (let* ((dir (make-temp-file "builds" t)) (neomoon-builds-dir dir) calls)
    (unwind-protect
        (cl-letf (((symbol-function 'call-process) (lambda (&rest a) (push a calls) 0)))
          (neomoon-builds-cancel (list :id "p-1" :pgid 1 :where "elsewhere"))
          (should (equal (with-temp-buffer (insert-file-contents (expand-file-name "p-1.ctl" dir))
                                           (string-trim (buffer-string)))
                         "cancel"))
          (neomoon-builds-nice (list :id "p-1" :pgid 1 :where "elsewhere"))
          (should (equal (with-temp-buffer (insert-file-contents (expand-file-name "p-1.ctl" dir))
                                           (string-trim (buffer-string)))
                         "nice"))
          (should-not calls))
      (delete-directory dir t))))

(ert-deftest neomoon-builds-open-log-visits-the-log ()
  (let ((log (make-temp-file "b" nil ".log" "x")) opened)
    (unwind-protect
        (cl-letf (((symbol-function 'find-file-other-window) (lambda (f) (setq opened f))))
          (neomoon-builds-open-log (list :log log))
          (should (equal opened log)))
      (delete-file log))))

(ert-deftest neomoon-builds-jump-to-the-first-errors-line ()
  (let* ((dir (make-temp-file "p" t)) (src (expand-file-name "src/main.rs" dir)) opened)
    (make-directory (file-name-directory src))
    (write-region "a\nb\nc\n" nil src nil 'quiet)
    (unwind-protect
        (cl-letf (((symbol-function 'find-file-other-window) (lambda (f) (setq opened f) (set-buffer (find-file-noselect f)))))
          (neomoon-builds-jump-to-error (list :cwd dir :first_error "src/main.rs:3:1 error[E0308]: mismatched types"))
          (should (equal opened src))
          (should (= (line-number-at-pos) 3)))
      (delete-directory dir t))))

(ert-deftest neomoon-builds-jump-without-a-location-opens-the-log ()
  (let ((log (make-temp-file "b" nil ".log" "x")) opened)
    (unwind-protect
        (cl-letf (((symbol-function 'find-file-other-window) (lambda (f) (setq opened f))))
          (neomoon-builds-jump-to-error (list :cwd "/x" :log log :first_error "error: builder failed"))
          (should (equal opened log)))
      (delete-file log))))

(ert-deftest neomoon-builds-phone-line-is-the-active-build ()
  (neomoon-builds-test--page
    (let ((line (neomoon-builds-line)))
      (should (string-match-p "^cargo build .*12/80 .*serde .*0:45" line)))
    (neomoon-builds-test--write dir "p-1" (neomoon-builds-test--json "p-1" "done"))
    (should-not (neomoon-builds-line))))

(ert-deftest neomoon-builds-phone-board-shows-the-glance-line ()
  (require 'claude-glance)
  (require 'claude-phone)
  (let* ((dir (make-temp-file "builds" t)) (neomoon-builds-dir dir))
    (neomoon-builds-test--write dir "p-1" (neomoon-builds-test--json "p-1" "running"))
    (unwind-protect
        (let ((line (plist-get (claude-glance-data) :builds)))
          (should (string-match-p "12/80" line))
          (with-temp-buffer
            (claude-phone--board (list :builds line :tasks []) nil)
            (should (string-match-p (regexp-quote line) (buffer-string)))))
      (delete-directory dir t))))

(ert-deftest neomoon-builds-stale-running-records-are-dropped ()
  (let* ((dir (make-temp-file "builds" t)) (neomoon-builds-dir dir))
    (unwind-protect
        (progn
          (neomoon-builds-test--write dir "old" (neomoon-builds-test--json "old" "running" :updated (- (float-time) 7200)))
          (should-not (neomoon-builds-read)))
      (delete-directory dir t))))

(ert-deftest neomoon-builds-old-files-are-not-read ()
  (let* ((dir (make-temp-file "builds" t)) (neomoon-builds-dir dir) (read 0))
    (unwind-protect
        (progn
          (neomoon-builds-test--write dir "old" (neomoon-builds-test--json "old" "running"))
          (set-file-times (expand-file-name "old.json" dir) (time-subtract nil 7200))
          (neomoon-builds-test--write dir "new" (neomoon-builds-test--json "new" "running"))
          (cl-letf* ((parse (symbol-function 'neomoon-builds--parse-buffer))
                     ((symbol-function 'neomoon-builds--parse-buffer)
                      (lambda () (cl-incf read) (funcall parse))))
            (should (equal (mapcar (lambda (b) (plist-get b :id)) (neomoon-builds-read)) '("new")))
            (should (= read 1))
            ;; Nothing changed: neither file is read again
            (neomoon-builds-read)
            (neomoon-builds-read)
            (should (= read 1))
            ;; A rewritten record is read again
            (sleep-for 0.05)
            (neomoon-builds-test--write dir "new" (neomoon-builds-test--json "new" "running" :done 1))
            (neomoon-builds-read)
            (should (= read 2))))
      (delete-directory dir t))))

(provide 'neomoon-builds-test)
;;; neomoon-builds-test.el ends here
