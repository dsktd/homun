;;; neomoon-stage-store-test.el --- ERT for the Stage store and its API entries -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -l tests/el/neomoon-stage-store-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'neomoon-api)
(require 'neomoon-stage-store)
(require 'neomoon-app-tree)
(require 'neomoon-stage-livepage)
(require 'neomoon-dock)

(ert-deftest neomoon-stage-tab-show-uses-stage-window ()
  "A tab opens in the stage region's window, never the selected one."
  (let (target)
    (with-temp-buffer
      (cl-letf (((symbol-function 'neomoon-layout-window) (lambda (r) (and (eq r 'stage) 'stage-w)))
                ((symbol-function 'neomoon-layout-show) (lambda (_b w) (setq target w))))
        (neomoon-stage--tab-show (current-buffer))
        (should (eq target 'stage-w))))))

(defvar neomoon-work-tracker-file)
(defvar neomoon-work-groups-file)
(defvar neomoon-agenda--watches)
(defvar neomoon-agenda--built)
(defvar claude-todos-dir)
(ert-deftest neomoon-stage-tab-tool-buttons-open-pages ()
  "Pressing a tool tab whose page does not exist opens it, never an empty buffer.
The tracker and the session's todo file each hold one item, as on a host in use."
  (let* ((dir (make-temp-file "stage-tools" t))
         (neomoon-work-tracker-file (expand-file-name "tracker.org" dir))
         (neomoon-work-groups-file (expand-file-name "groups.eld" dir))
         (claude-todos-dir dir)
         (neomoon-agenda--watches nil) (neomoon-agenda--built nil)
         (before (buffer-list)))
    (with-temp-file neomoon-work-tracker-file (insert "* Homun\n** TODO one item\n"))
    (with-temp-file (expand-file-name "current.org" dir) (insert "* TODO one todo\n"))
    (unwind-protect
        (dolist (spec (neomoon-stage-tool-specs))
          (ert-info ((nth 1 spec) :prefix "tool tab: ")
            (let ((neomoon-stage-tools (list (car spec)))
                  shown)
              (when-let* ((old (funcall (nth 2 spec)))) (kill-buffer old))
              (save-window-excursion
                (cl-letf (((symbol-function 'neomoon-stage--tab-show) (lambda (buf) (setq shown buf)))
                          ((symbol-function 'claude-main-session-id) (lambda () nil))
                          ((symbol-function 'neomoon-agenda--watch) #'ignore))
                  (with-temp-buffer
                    (let* ((row (neomoon-dock--row (neomoon-dock--entries (current-buffer)) 200))
                           (map (get-text-property (string-search (nth 1 spec) row) 'keymap row)))
                      (funcall (lookup-key map [mouse-1]))))))
              (should (buffer-live-p shown))
              (should (> (buffer-size shown) 0))
              ;; the page it made is the tab's own: the next row marks it active
              (should (eq (funcall (nth 2 spec)) shown)))))
      (dolist (b (buffer-list)) (unless (memq b before) (kill-buffer b)))
      (delete-directory dir t))))


(defconst neomoon-stage-store-test--root
  "{\"type\":\"col\",\"id\":\"root\",\"children\":[
     {\"type\":\"text\",\"id\":\"t\",\"text\":\"Roll\"},
     {\"type\":\"stepper\",\"id\":\"s\",\"steps\":[\"pull\",\"build\"],\"current\":0},
     {\"type\":\"table\",\"id\":\"tb\",\"rows\":[]}]}")

(defmacro neomoon-stage-store-test--with (&rest body)
  `(let* ((neomoon-stage-dir (file-name-as-directory (make-temp-file "stage" t)))
          (neomoon-stage-scenes (make-hash-table :test #'equal))
          (neomoon-api-log-file (make-temp-file "api-log")))
     (unwind-protect (progn ,@body)
       ;; homund's subscription writes into the directory (panels.json, ...): stop it before the delete
       (when (process-live-p neomoon-stage--subscription) (delete-process neomoon-stage--subscription))
       (setq neomoon-stage--subscription nil)
       (dolist (b (buffer-list))
         (when (string-prefix-p "*stage " (buffer-name b)) (kill-buffer b)))
       (delete-directory neomoon-stage-dir t))))

(defun neomoon-stage-store-test--call (&rest argv) (neomoon-api-call argv))

(defun neomoon-stage-store-test--show (&optional id caller)
  (neomoon-stage-store-test--call "stage" "show" "id" (or id "roll") "title" "Roll"
                                "root" neomoon-stage-store-test--root "caller" (or caller "manager")))

(defun neomoon-stage-store-test--patch (ops &rest more)
  (apply #'neomoon-stage-store-test--call "stage" "patch" "id" "roll" "ops" ops more))

(defun neomoon-stage-store-test--err (reply)
  (should (string-prefix-p "err invalid\n" reply))
  (json-parse-string (substring reply 12) :object-type 'alist))

(ert-deftest neomoon-stage-store-build-and-patch ()
  (neomoon-stage-store-test--with
   (should (equal (neomoon-stage-store-test--show) "ok\n{\"ok\":true,\"version\":1}"))
   (should (equal (neomoon-stage-store-test--patch
                   "[{\"path\":\"/s/steps\",\"set\":[\"pull\",\"build\",\"roll\"]},
                     {\"path\":\"/s/current\",\"animate\":{\"to\":2,\"ms\":400}},
                     {\"path\":\"/root/children/-\",\"insert\":{\"type\":\"md\",\"id\":\"why\",\"text\":\"gate\"}},
                     {\"path\":\"/root/children/t\",\"remove\":true},
                     {\"path\":\"/tb/rows\",\"set\":[[\"a\",\"b\"]]}]")
                  "ok\n{\"ok\":true,\"version\":2}"))
   (should (equal (neomoon-stage-text (neomoon-stage-scene-root (neomoon-stage-scene "roll")))
                  "✓ pull\n✓ build\n▸ roll\na │ b\ngate"))
   (should (string-match-p "▸ roll" (with-current-buffer "*stage roll*" (buffer-string))))))

(ert-deftest neomoon-stage-store-revert-redraws ()
  "g (revert-buffer) in a scene buffer redraws the scene instead of erroring."
  (neomoon-stage-store-test--with
   (neomoon-stage-store-test--show)
   (with-current-buffer "*stage roll*"
     (let ((inhibit-read-only t)) (erase-buffer))
     (revert-buffer)
     (should (string-match-p "roll" (buffer-string))))))

(ert-deftest neomoon-stage-store-all-or-nothing ()
  (neomoon-stage-store-test--with
   (neomoon-stage-store-test--show)
   (let ((e (neomoon-stage-store-test--err
             (neomoon-stage-store-test--patch
              "[{\"path\":\"/s/current\",\"set\":1},{\"path\":\"/s/nope/x\",\"set\":1}]"))))
     (should (equal (alist-get 'field e) "/s/nope")))
   (should (= 1 (neomoon-stage-scene-version (neomoon-stage-scene "roll"))))
   (should (equal (alist-get 'current (car (neomoon-stage--find (neomoon-stage-scene-root (neomoon-stage-scene "roll")) "s"))) 0))
   ;; a patch that leaves an invalid tree names the field and changes nothing
   (let ((e (neomoon-stage-store-test--err (neomoon-stage-store-test--patch "[{\"path\":\"/s/type\",\"set\":\"blob\"}]"))))
     (should (string-match-p "type" (alist-get 'field e))))
   (should (equal (alist-get 'field (neomoon-stage-store-test--err (neomoon-stage-store-test--patch "[{\"path\":\"/zz/a\",\"set\":1}]")))
                  "/zz"))))

(ert-deftest neomoon-stage-store-owner-version-limits ()
  (neomoon-stage-store-test--with
   (neomoon-stage-store-test--show)
   (should (equal (alist-get 'error (neomoon-stage-store-test--err
                                     (neomoon-stage-store-test--patch "[{\"path\":\"/s/current\",\"set\":1}]" "caller" "mechanic")))
                  "not owner"))
   (should (equal (alist-get 'error (neomoon-stage-store-test--err (neomoon-stage-store-test--show "roll" "mechanic")))
                  "not owner"))
   (should (equal (alist-get 'field (neomoon-stage-store-test--err
                                     (neomoon-stage-store-test--patch "[{\"path\":\"/s/current\",\"set\":1}]" "if_version" "7")))
                  "if_version"))
   (let ((many (concat "[" (mapconcat #'identity (make-list 65 "{\"path\":\"/s/current\",\"set\":1}") ",") "]")))
     (should (equal (alist-get 'limit (neomoon-stage-store-test--err (neomoon-stage-store-test--patch many))) "max_ops")))
   ;; The rate is per second of wall time, so the test holds the clock: on a loaded
   ;; machine 20 patches took over a second and the 21st was let through
   (let* ((now (float-time)) (clock (lambda (&rest _) now))
          (patch (lambda () (cl-letf (((symbol-function 'float-time) clock))
                              (neomoon-stage-store-test--patch "[{\"path\":\"/s/current\",\"set\":1}]")))))
     (setq now (+ now 2))               ; clear of the patches above
     (dotimes (_ neomoon-stage-max-rate)
       (should (string-prefix-p "ok\n" (funcall patch))))
     (should (equal (alist-get 'limit (neomoon-stage-store-test--err (funcall patch))) "patch_rate"))
     ;; still refused within the second, let through after it
     (setq now (+ now 0.9))
     (should (equal (alist-get 'limit (neomoon-stage-store-test--err (funcall patch))) "patch_rate"))
     (setq now (+ now 0.2))
     (should (string-prefix-p "ok\n" (funcall patch))))
   (let ((big (format "{\"type\":\"text\",\"text\":\"%s\"}" (make-string (* 300 1024) ?x))))
     (should (equal (alist-get 'limit (neomoon-stage-store-test--err
                                       (neomoon-stage-store-test--call "stage" "show" "id" "big" "title" "b" "root" big)))
                    "max_bytes")))
   (should (equal (alist-get 'field (neomoon-stage-store-test--err
                                     (neomoon-stage-store-test--call "stage" "show" "id" "bad" "title" "b" "root" "{\"type\":\"blob\"}")))
                  "root/type"))))

(ert-deftest neomoon-stage-store-close-list-persist-tabs ()
  (neomoon-stage-store-test--with
   (neomoon-stage-store-test--show)
   (should (file-exists-p (expand-file-name "roll.json" neomoon-stage-dir)))
   (neomoon-stage-load)
   (should (= 1 (neomoon-stage-scene-version (neomoon-stage-scene "roll"))))
   (neomoon-stage-pin "manager" "roll")
   (dotimes (i 7) (neomoon-stage-store-test--show (format "s%d" i)))
   (should (= 7 (hash-table-count neomoon-stage-scenes)))
   (should (gethash "roll" neomoon-stage-scenes))
   (should-not (gethash "s0" neomoon-stage-scenes))
   (should (equal (alist-get 'error (neomoon-stage-store-test--err
                                     (neomoon-stage-store-test--call "stage" "close" "id" "roll" "caller" "mechanic")))
                  "not owner"))
   (should (string-prefix-p "ok" (neomoon-stage-store-test--call "stage" "close" "id" "s6" "caller" "cal")))
   (should (file-exists-p (expand-file-name "closed/s6.json" neomoon-stage-dir)))
   (should-not (file-exists-p (expand-file-name "s6.json" neomoon-stage-dir)))
   (should (= 6 (length (json-parse-string (substring (neomoon-stage-store-test--call "stage" "list") 3)))))
   (let ((got (json-parse-string (substring (neomoon-stage-store-test--call "stage" "get" "id" "roll") 3) :object-type 'alist)))
     (should (equal (alist-get 'lifetime got) "pinned"))
     (should (string-match-p "▸ pull" (alist-get 'text got))))))

(ert-deftest neomoon-stage-store-schema-hides-caller ()
  (let* ((schema (json-parse-string (substring (neomoon-api-call '("api" "schema" "object" "stage")) 3)
                                    :object-type 'alist :array-type 'list))
         (show (seq-find (lambda (e) (equal (alist-get 'name e) "stage show")) schema)))
    (should (eq (alist-get 'caller show) t))
    (should-not (seq-find (lambda (a) (equal (alist-get 'key a) "caller")) (alist-get 'args show)))
    ;; no entry shows the argument, and the entries a caller relies on are all there
    (dolist (e schema)
      (should-not (seq-find (lambda (a) (equal (alist-get 'key a) "caller")) (alist-get 'args e))))
    (dolist (name '("stage show" "stage patch" "stage publish" "stage focus" "stage get"
                    "stage snapshot" "stage close" "stage reset" "stage list"))
      (should (seq-find (lambda (e) (equal (alist-get 'name e) name)) schema)))))

(ert-deftest neomoon-stage-default-buffer-resumes-last-shown-scene ()
  "After a restart (scenes loaded, no buffers) the stage shows the scene used last."
  (neomoon-stage-store-test--with
   (neomoon-stage-show "x" "old" "Old" (json-parse-string neomoon-stage-store-test--root :object-type 'alist :array-type 'list) "pinned")
   (neomoon-stage-show "x" "new" "New" (json-parse-string neomoon-stage-store-test--root :object-type 'alist :array-type 'list) "pinned")
   (setf (neomoon-stage-scene-used (gethash "old" neomoon-stage-scenes)) (+ (float-time) 10))
   (dolist (b (buffer-list))
     (when (string-prefix-p "*stage " (buffer-name b)) (kill-buffer b)))
   (let ((neomoon-stage-tools '(questions live todos)) (neomoon-stage-default nil))
     (should (equal "*stage old*" (buffer-name (neomoon-stage-default-buffer)))))))

(defmacro neomoon-stage-store-test--activity (&rest body)
  "Run BODY with an activity tab and no live activity buffer, which it kills after."
  `(unwind-protect
       (let ((neomoon-stage-tools '(activity work todos)) (neomoon-stage-default 'activity))
         (when (get-buffer "*homun: activity*") (kill-buffer "*homun: activity*"))
         ,@body)
     (when (get-buffer "*homun: activity*") (kill-buffer "*homun: activity*"))))

(ert-deftest neomoon-stage-default-is-activity ()
  "The stage opens on the activity feed, the first tab."
  (neomoon-stage-store-test--with
   (neomoon-stage-store-test--activity
    (should (equal "*homun: activity*" (buffer-name (neomoon-stage-default-buffer))))
    (should (eq (neomoon-stage-default-buffer) (car (neomoon-stage-pinned-buffers))))
    (let ((neomoon-stage-default 'work) (neomoon-work-groups-file "/nowhere/groups.eld"))
      (unwind-protect
          (should (equal "*stage work*" (buffer-name (neomoon-stage-default-buffer))))
        (when (get-buffer "*stage work*") (kill-buffer "*stage work*")))))))

(ert-deftest neomoon-stage-closing-the-last-tab-falls-back-to-activity ()
  "Closing the last page tab shows the activity feed in its window."
  (neomoon-stage-store-test--with
   (neomoon-stage-store-test--activity
    (let ((page (generate-new-buffer "*stage test page*")) (config (current-window-configuration)))
      (unwind-protect
          (progn
            (with-current-buffer page (setq neomoon-stage-tab "page"))
            (switch-to-buffer page)
            (neomoon-stage--forget page)
            (should-not (buffer-live-p page))
            (should (equal "*homun: activity*" (buffer-name (window-buffer (selected-window))))))
        (set-window-configuration config)
        (when (buffer-live-p page) (kill-buffer page)))))))

(ert-deftest neomoon-stage-default-buffer-placeholder-only-without-scenes ()
  (neomoon-stage-store-test--with
   (let ((neomoon-stage-tools '(questions live todos)) (neomoon-stage-default nil))
     (should (equal "*claude-layout*" (buffer-name (neomoon-stage-default-buffer)))))))

(defvar neomoon-work-groups-file)
(defvar neomoon-work--stamps)
(defvar neomoon-work--sources)
(ert-deftest neomoon-stage-default-buffer-is-the-work-page ()
  (neomoon-stage-store-test--with
   (let ((neomoon-stage-tools '(work todos)) (neomoon-stage-default 'work)(neomoon-work-groups-file "/nowhere/groups.eld"))
     ;; A page another test drew earlier read other files: forget that
     (when (get-buffer "*stage work*") (kill-buffer "*stage work*"))
     (setq neomoon-work--stamps nil neomoon-work--sources nil)
     (unwind-protect
         (with-current-buffer (neomoon-stage-default-buffer)
           (should (equal (buffer-name) "*stage work*"))
           (should (string-match-p "nowhere" (buffer-string))))
       (when (get-buffer "*stage work*") (kill-buffer "*stage work*"))))))

;;; The homund backend (skipped without a `homund' on PATH)

(defmacro neomoon-stage-store-test--homund (&rest body)
  `(progn
     (skip-unless (executable-find "homund"))
     (neomoon-stage-store-test--with
      (let ((neomoon-stage-backend 'homund)) ,@body))))

(ert-deftest neomoon-stage-store-homund-survives-restart ()
  (neomoon-stage-store-test--homund
   (should (equal (neomoon-stage-store-test--show) "ok\n{\"ok\":true,\"version\":1}"))
   (neomoon-stage-store-test--patch "[{\"path\":\"/t/text\",\"set\":\"Rolled\"}]")
   ;; an Emacs restart: the in-memory store is gone, the files homund wrote are not
   (clrhash neomoon-stage-scenes)
   (neomoon-stage-load)
   (let ((s (neomoon-stage-scene "roll")))
     (should (= 2 (neomoon-stage-scene-version s)))
     (should (equal "Rolled" (alist-get 'text (cadr (assq 'children (neomoon-stage-scene-root s)))))))
   (should (equal "manager" (neomoon-stage-scene-owner (neomoon-stage-scene "roll"))))))

(ert-deftest neomoon-stage-store-homund-refuses-whole ()
  (neomoon-stage-store-test--homund
   (neomoon-stage-store-test--show)
   (let ((e (neomoon-stage-store-test--err
             (neomoon-stage-store-test--patch "[{\"path\":\"/t/text\",\"set\":\"x\"},{\"path\":\"/zz/a\",\"set\":1}]"))))
     (should (equal (alist-get 'error e) "no such node")))
   (should (= 1 (neomoon-stage-scene-version (neomoon-stage-scene "roll"))))))

(ert-deftest neomoon-stage-store-homund-subscription-mirrors-others ()
  (neomoon-stage-store-test--homund
   (neomoon-stage-load)
   (should (process-live-p neomoon-stage--subscription))
   (unwind-protect
       (progn
         ;; another writer (the CLI) shows a scene: the subscription brings it in
         (let ((process-environment (cons (concat "HOMUN_STAGE=" (directory-file-name neomoon-stage-dir))
                                          process-environment)))
           (with-temp-buffer
             (insert neomoon-stage-store-test--root)
             (call-process-region (point-min) (point-max) "homund" nil nil nil
                                  "stage" "store" "manager" "other" "Other" "turn")))
         (with-timeout (5 (ert-fail "no event"))
           (while (not (gethash "other" neomoon-stage-scenes)) (accept-process-output nil 0.1)))
         (should (equal "Other" (neomoon-stage-scene-title (neomoon-stage-scene "other")))))
     (delete-process neomoon-stage--subscription))))

(defconst neomoon-stage-store-test--shapes
  "{\"type\":\"col\",\"id\":\"root\",\"children\":[
     {\"type\":\"shape\",\"kind\":\"circle\",\"x\":5,\"y\":5,\"r\":4,\"fill\":\"accent\",\"opacity\":0.5},
     {\"type\":\"shape\",\"kind\":\"rect\",\"x\":1,\"y\":2,\"w\":30,\"h\":10,\"stroke\":\"fg\"},
     {\"type\":\"shape\",\"kind\":\"line\",\"x\":0,\"y\":0,\"x2\":20,\"y2\":9},
     {\"type\":\"shape\",\"kind\":\"arrow\",\"x\":0,\"y\":0,\"x2\":20,\"y2\":9},
     {\"type\":\"shape\",\"kind\":\"polygon\",\"points\":[[0,0],[40,10],[10,40]],\"fill\":\"ok\"},
     {\"type\":\"shape\",\"kind\":\"path\",\"d\":\"M0 0 L10 10\"},
     {\"type\":\"shape\",\"kind\":\"text\",\"text\":\"hi\",\"size\":12}]}"
  "One shape node of every kind, polygon with points as an array of arrays.")

(ert-deftest neomoon-stage-store-shapes-round-trip ()
  "Every shape kind survives show, the stored file and get, polygon points included."
  (neomoon-stage-store-test--with
   (let ((root (neomoon-stage-parse neomoon-stage-store-test--shapes)))
     (should (equal root (neomoon-stage-parse (neomoon-stage-encode root))))
     (should (equal (sort (mapcar (lambda (n) (alist-get 'kind n)) (alist-get 'children root)) #'string<)
                    (sort (copy-sequence neomoon-stage-shape-kinds) #'string<)))
     (let ((reply (neomoon-stage-store-test--call "stage" "show" "id" "sh" "title" "Shapes"
                                                "root" neomoon-stage-store-test--shapes "caller" "manager")))
       (should-not (string-prefix-p "err" reply)))
     (let ((got (neomoon-stage-parse (substring (neomoon-stage-store-test--call "stage" "get" "id" "sh") 3))))
       (should (equal root (alist-get 'root got)))))))

(ert-deftest neomoon-stage-store-pinned-not-capped-by-tabs ()
  "Pinned scenes live past the 6 tab slots; only turn and ephemeral ones are closed for room."
  (neomoon-stage-store-test--with
   (dotimes (i 8)
     (neomoon-stage-show "manager" (format "p%d" i) "P" (neomoon-stage-parse neomoon-stage-store-test--root) "pinned"))
   (dotimes (i 8)
     (neomoon-stage-show "manager" (format "e%d" i) "E" (neomoon-stage-parse neomoon-stage-store-test--root) "ephemeral"))
   (should (= 8 (length (neomoon-stage-livepage-scenes))))
   (should (= 6 (cl-count-if (lambda (s) (equal (neomoon-stage-scene-lifetime s) "ephemeral"))
                             (hash-table-values neomoon-stage-scenes))))
   (should-not (gethash "e0" neomoon-stage-scenes))
   (should (gethash "e7" neomoon-stage-scenes))))

(ert-deftest neomoon-stage-store-pinned-limit-names-scenes-to-unpin ()
  "Past the pinned limit a new pinned scene is refused naming the oldest, none is dropped."
  (neomoon-stage-store-test--with
   (let ((neomoon-stage-max-pinned 3))
     (dotimes (i 3)
       (neomoon-stage-show "manager" (format "p%d" i) "P" (neomoon-stage-parse neomoon-stage-store-test--root) "pinned"))
     (let ((err (should-error (neomoon-stage-show "manager" "p9" "P" (neomoon-stage-parse neomoon-stage-store-test--root) "pinned")
                              :type 'neomoon-stage-refused)))
       (should (string-match-p "unpin p0, p1, p2" (cadr err))))
     (should (= 3 (hash-table-count neomoon-stage-scenes))))))

(ert-deftest neomoon-stage-kill-keeps-the-stage-window ()
  "Killing the scene a stage window shows puts another scene there; the window stays."
  (neomoon-stage-store-test--with
   (let ((neomoon-stage-tools '(questions live todos)) (config (current-window-configuration)))
     (unwind-protect
         (let ((w (split-window)))
           (neomoon-stage-show "x" "a" "A" (neomoon-stage-parse neomoon-stage-store-test--root) "pinned")
           (neomoon-stage-show "x" "b" "B" (neomoon-stage-parse neomoon-stage-store-test--root) "pinned")
           (set-window-parameter w 'neomoon-region 'stage)
           (set-window-buffer w "*stage a*")
           (kill-buffer "*stage a*")
           (should (window-live-p w))
           (should (equal "*stage b*" (buffer-name (window-buffer w)))))
       (set-window-configuration config)))))

(ert-deftest neomoon-stage-display-splits-a-new-stage-window ()
  "With the stage window closed, a scene opens in a new split; nothing else moves."
  (neomoon-stage-store-test--with
   (neomoon-stage-show "x" "a" "A" (neomoon-stage-parse neomoon-stage-store-test--root) "pinned")
   (let ((noninteractive nil) (neomoon-layout-phone nil) (config (current-window-configuration)))
     (unwind-protect
         (progn
           (delete-other-windows)
           (set-window-parameter (selected-window) 'neomoon-region 'transcript)
           (let ((w (neomoon-stage-display "a")))
             (should (window-live-p w))
             (should (eq 'stage (window-parameter w 'neomoon-region)))
             (should (equal "*stage a*" (buffer-name (window-buffer w))))
             (should (= 2 (length (window-list))))))
       (set-window-parameter (selected-window) 'neomoon-region nil)
       (set-window-configuration config)))))

(defun neomoon-stage-store-test--nine (active)
  "Nine tab alists as the stage lists them, ACTIVE the name of the selected one."
  (mapcar (lambda (n)
            `((name . ,(concat " " n " ")) (rare . ,(equal n "todos"))
              (selected . ,(equal n active)) (select . ignore)))
          '("activity" "work" "agenda" "tree" "questions" "live" "Settings" "alpha" "todos")))

(ert-deftest neomoon-stage-tab-row-one-line-with-overflow ()
  "At 40, 60 and 100 columns the row is one line, shows the active tab and
puts the rest behind a +N pill; Settings and todos go first."
  (dolist (active '("activity" "todos" "Settings"))
    (dolist (width '(40 60 100))
      (cl-letf (((symbol-function 'neomoon-dock--entries)
                 (lambda (&optional _) (neomoon-stage-store-test--nine active))))
        (with-temp-buffer
          (let* ((row (substring-no-properties (neomoon-dock--row (neomoon-dock--entries) width)))
                 (text (string-trim-right row "\n")))
            (should (= 1 (length (split-string row "\n" t))))
            (should (<= (string-width text) width))
            (should (string-match-p (regexp-quote active) text))
            (when (= width 40) (should (string-match-p "\\+[0-9]+ ▾" text)))
            (when (and (= width 100) (equal active "activity"))
              (should (string-match-p "Settings" text)))
            (when (and (= width 60) (equal active "activity"))
              (should-not (string-match-p "todos" text)))))))))
