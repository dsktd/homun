;;; neomoon-trains-test.el --- ERT for the Trains section of the Work page -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -L container/emacs/widgetry -l tests/el/neomoon-trains-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'neomoon-work)
(require 'neomoon-trains)
(require 'neomoon-app-trains)
(require 'neomoon-api)

(defun neomoon-trains-test--json (r1-state)
  (format "{\"trains\":[
 {\"id\":\"R1\",\"name\":\"Local update\",\"state\":\"%s\",\"eta\":\"17:30\",\"items\":[
  {\"t\":\"Board flicker\",\"kind\":\"bug\",\"state\":\"landed\",\"must\":true},
  {\"t\":\"Suite green\",\"kind\":\"gate\",\"state\":\"queued\",\"must\":true},
  {\"t\":\"Selector glitch\",\"kind\":\"bug\",\"state\":\"working\",\"must\":false}]},
 {\"id\":\"R2\",\"name\":\"Sync\",\"state\":\"planned\",\"eta\":\"tonight\",\"items\":[
  {\"t\":\"Pending overlay\",\"kind\":\"feature\",\"state\":\"queued\",\"must\":true}]}]}"
          r1-state))

(defmacro neomoon-trains-test--page (&rest body)
  "Run BODY with the Work page open on a temp schedule; `file' is its path."
  (declare (indent 0))
  `(let* ((dir (make-temp-file "trains" t))
          (file (expand-file-name "trains.json" dir))
          (neomoon-trains-file file)
          (neomoon-work--folds nil)
          (neomoon-work-groups-file "/nowhere/groups.eld")
          (neomoon-work-tracker-file "/nowhere/tracker.org")
          (neomoon-work-queue-file "/nowhere/queue.jsonl"))
     (write-region (neomoon-trains-test--json "boarding") nil file nil 'quiet)
     (unwind-protect
         (with-current-buffer (neomoon-work-page) ,@body)
       (neomoon-trains-unwatch)
       (when (get-buffer neomoon-work-buffer) (kill-buffer neomoon-work-buffer))
       (delete-directory dir t))))

(defun neomoon-trains-test--write (file text)
  "Replace FILE by TEXT the way bin/homun-trains does: a temp file, then a rename."
  (let ((tmp (concat file ".tmp")))
    (write-region text nil tmp nil 'quiet)
    (rename-file tmp file t)))

(ert-deftest neomoon-trains-meter-counts-must-items-landed ()
  (let ((trains (neomoon-trains-read (let ((f (make-temp-file "t"))) (write-region (neomoon-trains-test--json "boarding") nil f) f))))
    (should (equal (neomoon-trains-meter (car trains)) '(1 . 2)))
    (should (equal (plist-get (neomoon-trains-current trains) :id) "R1"))))

(ert-deftest neomoon-trains-section-opens-the-boarding-train-only ()
  "The boarding train lists its items with kind and state; a later one is one line."
  (neomoon-trains-test--page
    (let ((text (buffer-string)))
      (should (string-match "Trains" text))
      (should (string-match-p "R1 +●.*→.*R2 ○" text))
      (should (string-match-p "R1 Local update +● open +17:30" text))
      (should (string-match-p "1/2 must" text))
      (should (string-match-p "Board flicker" text))
      (should (string-match-p "Selector glitch +optional" text))
      (should (string-match-p "R2 Sync +○ planned +tonight" text))
      (should-not (string-match-p "Pending overlay" text)))
    (goto-char (point-min))
    (re-search-forward "R1 Local update")
    (should (get-text-property (match-beginning 0) 'neomoon-work-fold))
    ;; The glyph is a hold button, as on the other fold lines.
    (let ((glyph (line-beginning-position)))
      (should (eq (get-text-property glyph 'keymap) neomoon-fold-glyph-map))
      (should (functionp (get-text-property glyph 'neomoon-fold-command))))))

(ert-deftest neomoon-trains-tab-opens-a-later-train ()
  (neomoon-trains-test--page
    (goto-char (point-min))
    (re-search-forward "R2 Sync")
    (neomoon-work-toggle)
    (should (string-match-p "Pending overlay" (buffer-string)))
    (should (looking-at-p ".*") )
    (goto-char (point-min))
    (re-search-forward "R2 Sync")
    (neomoon-work-toggle)
    (should-not (string-match-p "Pending overlay" (buffer-string)))))

(ert-deftest neomoon-trains-file-change-redraws-in-place-and-keeps-point ()
  "A rewrite of the file changes the section only: point stays on its row."
  (neomoon-trains-test--page
    (goto-char (point-min))
    (re-search-forward "Selector glitch")
    (let ((row (buffer-substring (line-beginning-position) (line-end-position)))
          (before (buffer-string)))
      (neomoon-trains-test--write file (neomoon-trains-test--json "leaving"))
      (neomoon-trains--event (list 1 'renamed (concat file ".tmp") file))
      (should (string-match-p "R1 Local update +▶ closed" (buffer-string)))
      (should-not (equal before (buffer-string)))
      (should (equal row (buffer-substring (line-beginning-position) (line-end-position))))
      (should (looking-at-p ".*")))))

(ert-deftest neomoon-trains-ignores-other-files-of-the-directory ()
  (neomoon-trains-test--page
    (let ((before (buffer-string)))
      (neomoon-trains-test--write file (neomoon-trains-test--json "leaving"))
      (neomoon-trains--event (list 1 'changed (expand-file-name "other.json" (file-name-directory file))))
      (should (equal before (buffer-string))))))

(ert-deftest neomoon-trains-watches-the-directory-while-the-page-lives ()
  (neomoon-trains-test--page
    (should (file-notify-valid-p neomoon-trains--watch))
    (let ((w neomoon-trains--watch))
      (kill-buffer neomoon-work-buffer)
      (should-not (file-notify-valid-p w)))))

(ert-deftest neomoon-trains-phone-line ()
  (neomoon-trains-test--page
    (let ((line (neomoon-trains-line)))
      (should (string-match-p "^R1 Local update .* 1/2 · 17:30$" line)))))

(ert-deftest neomoon-trains-phone-board-shows-the-glance-line ()
  "The glance carries the one line; the phone's Board starts with it, and without it nothing."
  (require 'claude-glance)
  (require 'claude-phone)
  (let* ((dir (make-temp-file "trains" t))
         (neomoon-trains-file (expand-file-name "trains.json" dir)))
    (write-region (neomoon-trains-test--json "boarding") nil neomoon-trains-file nil 'quiet)
    (unwind-protect
        (let ((line (plist-get (claude-glance-data) :trains)))
          (should (string-match-p "^R1 Local update" line))
          (with-temp-buffer
            (claude-phone--board (list :trains line :tasks []) nil)
            (goto-char (point-min))
            (should (looking-at-p (regexp-quote line))))
          (with-temp-buffer
            (claude-phone--board (list :trains :null :tasks []) nil)
            (should-not (string-match-p "Local update" (buffer-string)))))
      (delete-directory dir t))))

(ert-deftest neomoon-trains-api-entry ()
  (neomoon-trains-test--page
    (let ((data (json-parse-string (funcall (plist-get (cdr (assoc "trains get" neomoon-api--entries)) :handler))
                                   :object-type 'alist :array-type 'list)))
      (should (equal (alist-get 'landed (car (alist-get 'trains data))) 1))
      (should (equal (alist-get 'must (car (alist-get 'trains data))) 2))
      (should (eq t (alist-get 'current (car (alist-get 'trains data))))))))

(ert-deftest neomoon-trains-state-faces ()
  "Each item state maps to its own colour face; failed states share one."
  (let ((faces (mapcar (lambda (s) (cdr (assoc s neomoon-trains-item-faces)))
                       '("landed" "working" "queued" "blocked" "failed"))))
    (should (= 5 (length (delete-dups (copy-sequence faces)))))
    (should (eq (cdr (assoc "gate-failed" neomoon-trains-item-faces)) 'neomoon-trains-failed))
    (dolist (f faces) (should (facep f)))
    (should (eq (nth 2 (assoc "open" neomoon-trains-state-looks)) 'neomoon-trains-working))
    (should (eq (nth 2 (assoc "released" neomoon-trains-state-looks)) 'neomoon-trains-landed))
    (should (eq (nth 2 (assoc "planned" neomoon-trains-state-looks)) 'neomoon-trains-queued))))

(ert-deftest neomoon-trains-rows-use-widgetry-chips ()
  "An item's kind and state are widgetry chips, the state's pill in its own colour."
  (with-temp-buffer
    (neomoon-trains--chip "task" "failed")
    (let ((w (seq-some (lambda (o) (overlay-get o 'widgetry))
                       (overlays-in (point-min) (point-max)))))
      (should (eq (car w) 'widgetry-chips))
      (should (eq (cdr (assq 'failed (widget-get w :faces))) 'neomoon-trains-failed))
      (should (eq (cdr (assq 'task (widget-get w :faces))) 'neomoon-trains-kind)))))

(defun neomoon-trains-test--attr (face attribute &rest _)
  "ATTRIBUTE of FACE from its theme or default spec, as a graphic frame would
give it (a batch frame degrades every colour to black or white)."
  (if (consp face)
      (or (plist-get face attribute)
          (and (plist-get face :inherit) (neomoon-trains-test--attr (plist-get face :inherit) attribute)))
    (let* ((spec (or (cadr (car (get face 'theme-face))) (get face 'face-defface-spec)))
           (plist (let ((entry (car spec))) (if (consp (cadr entry)) (cadr entry) (cdr entry))))
           (value (plist-get plist attribute))
           (inherit (plist-get plist :inherit)))
      (cond (value value)
            ((and inherit (symbolp inherit)) (neomoon-trains-test--attr inherit attribute))
            ((consp inherit) (seq-some (lambda (f) (neomoon-trains-test--attr f attribute)) inherit))))))

(defun neomoon-trains-test--rgb (hex)
  (mapcar (lambda (i) (/ (string-to-number (substring hex i (+ i 2)) 16) 255.0)) '(1 3 5)))

(defun neomoon-trains-test--contrasts ()
  "A list of (FACE LIT FILL TEXT RATIO) for every face the Trains chips use."
  (let (rows)
    (cl-letf (((symbol-function 'widgetry--face-attribute) #'neomoon-trains-test--attr)
              ;; color-values on a batch frame snaps hex colours to eight
              ((symbol-function 'widgetry--color)
               (lambda (color _frame fallback) (if (stringp color) (upcase color) fallback)))
              ((symbol-function 'widgetry--blend)
               (lambda (a b n)
                 (apply #'format "#%02X%02X%02X"
                        (cl-mapcar (lambda (x y) (round (* 255 (+ x (* n (- y x))))))
                                   (neomoon-trains-test--rgb a) (neomoon-trains-test--rgb b)))))
              ((symbol-function 'widgetry-theme-colour)
               (lambda (face &optional attribute _frame)
                 (or (neomoon-trains-test--attr face (or attribute :foreground))
                     (neomoon-trains-test--attr 'default (or attribute :foreground))))))
      (widgetry-theme-apply)
     (with-temp-buffer
      (dolist (face (append (mapcar #'cdr neomoon-trains-item-faces) '(neomoon-trains-kind)))
        (dolist (on '(nil t))
          (let* ((w (widget-create 'widgetry-chips :tag "" :choices '(x) :value (and on '(x))
                                   :read-only t :faces (list (cons 'x face))))
                 (f (widgetry-chips--face w 'x on))
                 (fill (widgetry--color (widgetry--face-attribute f :background nil) nil nil))
                 (text (widgetry--color (widgetry--face-attribute f :foreground nil) nil nil)))
            (push (list face on fill text (widgetry-chips-contrast text fill)) rows))))))
    (nreverse rows)))

(ert-deftest neomoon-trains-chip-contrast-aa ()
  "Every chip's text reads at 4.5:1 on its fill in modus-vivendi and modus-operandi."
  (dolist (theme '(modus-vivendi modus-operandi))
    (mapc #'disable-theme custom-enabled-themes)
    (load-theme theme t)
    (widgetry-theme-apply)
    (dolist (row (neomoon-trains-test--contrasts))
      (message "%s %S" theme row)
      (should (>= (nth 4 row) 4.5)))))

(ert-deftest neomoon-trains-sort-by-state-then-latest-and-fold-released ()
  (let* ((mk (lambda (id state upd) (list :id id :name id :state state :eta "" :updated upd :items nil)))
         (trains (list (funcall mk "R1" "released" 5.0) (funcall mk "R2" "planned" 9.0)
                       (funcall mk "R3" "closed" 1.0) (funcall mk "R4" "open" 1.0)
                       (funcall mk "R5" "open" 7.0) (funcall mk "R6" "released" 8.0))))
    (should (equal (mapcar (lambda (tr) (plist-get tr :id)) (neomoon-trains-sort trains))
                   '("R5" "R4" "R3" "R2" "R6" "R1")))
    (should (equal (plist-get (neomoon-trains-current trains) :id) "R5"))
    (let ((neomoon-work--folds nil))
      (with-temp-buffer
        (neomoon-trains-print trains)
        (should (string-match-p "released › R6, R1" (buffer-string)))
        (should (< (string-match "R5 R5" (buffer-string)) (string-match "R2 R2" (buffer-string))))))))

(ert-deftest neomoon-trains-rail-is-sorted-without-released-and-changes-flash ()
  (let* ((mk (lambda (id state)
               (list :id id :name id :state state :eta "" :updated 1.0
                     :items (list (list :t "x" :kind "bug" :state "queued" :must t)))))
         (neomoon-trains--seen (make-hash-table :test #'equal))
         (neomoon-work--folds nil)
         (widgetry-activity--pulses nil))
    (with-temp-buffer
      (neomoon-trains-print (list (funcall mk "R1" "released") (funcall mk "R2" "planned")
                                (funcall mk "R3" "open")))
      (should (string-match-p "Trains  R3 ●.*→.*R2 ○ +1 open · 1 planned · 1 released" (buffer-string)))
      (should-not (string-match-p "R1 ✓" (buffer-string)))
      (should-not widgetry-activity--pulses))
    (with-temp-buffer
      (neomoon-trains-print (list (funcall mk "R2" "planned") (funcall mk "R3" "closed")))
      (should (= (length widgetry-activity--pulses) 1)))))

(ert-deftest neomoon-trains-tasks-source-reads-items-from-the-records ()
  (let* ((dir (make-temp-file "trains" t))
         (file (expand-file-name "trains.json" dir))
         (neomoon-trains-records-dir (expand-file-name "records" dir)))
    (unwind-protect
        (progn
          (make-directory neomoon-trains-records-dir)
          (write-region (concat "{\"trains\":[{\"id\":\"R1\",\"name\":\"L\",\"state\":\"open\",\"eta\":\"\"}],"
                                "\"plan\":{\"cmd-b\":{\"must\":true,\"order\":0}}}")
                        nil file nil 'quiet)
          (dolist (r '(("agent-a" "Fix A" "done" "R1") ("cmd-b" "Run B" "lost" "R1")
                       ("build-c" "Other" "running" "R2")))
            (write-region (format "{\"v\":1,\"id\":%S,\"kind\":\"cmd\",\"title\":%S,\"state\":%S,\"train\":%S}"
                                  (nth 0 r) (nth 1 r) (nth 2 r) (nth 3 r))
                          nil (expand-file-name (concat (car r) ".json") neomoon-trains-records-dir) nil 'quiet))
          (let ((neomoon-trains-source 'json))
            (should (null (plist-get (car (neomoon-trains-read file)) :items))))
          (let* ((neomoon-trains-source 'tasks)
                 (items (plist-get (car (neomoon-trains-read file)) :items)))
            (should (equal (mapcar (lambda (i) (list (plist-get i :task) (plist-get i :state) (plist-get i :must)))
                                   items)
                           '(("cmd-b" "lost" t) ("agent-a" "landed" nil))))
            (should (equal (neomoon-trains-meter (car (neomoon-trains-read file))) '(0 . 1)))))
      (delete-directory dir t))))

(ert-deftest neomoon-trains-read-builds-an-unchanged-schedule-once ()
  (let* ((file (make-temp-file "trains")) (neomoon-trains-source 'json) (builds 0))
    (unwind-protect
        (progn
          (write-region "{\"trains\":[{\"id\":\"T1\",\"name\":\"n\",\"items\":[]}]}" nil file nil 'quiet)
          (cl-letf* ((build (symbol-function 'neomoon-trains--build))
                     ((symbol-function 'neomoon-trains--build) (lambda () (cl-incf builds) (funcall build))))
            (dotimes (_ 3) (should (equal (plist-get (car (neomoon-trains-read file)) :id) "T1")))
            (should (= builds 1))))
      (delete-file file))))

(ert-deftest neomoon-trains-line-is-built-once-for-an-unchanged-schedule ()
  (let* ((file (make-temp-file "trains")) (neomoon-trains-file file) (neomoon-trains-source 'json)
         (neomoon-trains--line nil))
    (unwind-protect
        (progn
          (write-region "{\"trains\":[{\"id\":\"T1\",\"name\":\"n\",\"state\":\"open\",\"items\":[]}]}" nil file nil 'quiet)
          (let ((line (neomoon-trains-line)))
            (should (string-prefix-p "T1 n" line))
            (should (eq line (neomoon-trains-line)))
            (write-region "{\"trains\":[{\"id\":\"T2\",\"name\":\"n\",\"state\":\"open\",\"items\":[]}]}" nil file nil 'quiet)
            (should (string-prefix-p "T2 n" (neomoon-trains-line)))))
      (delete-file file))))

(ert-deftest neomoon-trains-filed-for-you-and-glance-build-once ()
  (require 'claude-glance)
  (let* ((file (make-temp-file "items")) (neomoon-for-you-file file)
         (neomoon-for-you--filed nil) (claude-glance--for-you nil))
    (unwind-protect
        (progn
          (write-region "[{\"id\":\"a\",\"kind\":\"k\",\"title\":\"t\"}]" nil file nil 'quiet)
          (let ((items (neomoon-for-you-filed)))
            (should (eq items (neomoon-for-you-filed)))
            (should (equal (mapcar (lambda (i) (plist-get i :id)) items) '("a"))))
          (cl-letf (((symbol-function 'neomoon-for-you-items) (lambda () (neomoon-for-you-filed))))
            (let ((vec (claude-glance--for-you)))
              (should (= 1 (length vec)))
              (should (eq vec (claude-glance--for-you)))))
          (write-region "[]" nil file nil 'quiet)
          (should-not (neomoon-for-you-filed)))
      (delete-file file))))

(provide 'neomoon-trains-test)
;;; neomoon-trains-test.el ends here
