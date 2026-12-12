;;; neomoon-api-test.el --- ERT for neomoon-api.el -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -l tests/el/neomoon-api-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'neomoon-api)

(defmacro neomoon-api-test--with (&rest body)
  `(let ((neomoon-api--entries nil)
         (neomoon-api-log-file (make-temp-file "neomoon-api-log"))
         (neomoon-api-timeout 1))
     (neomoon-api-define "t add" "Add." ((a int :required t) (b int :default 10)) (+ a b))
     (neomoon-api-define "t mode" "Mode." ((m enum :required t :choices ("x" "y")) (on bool)) (list m on))
     (neomoon-api-define "t slow" "Slow." () (sleep-for 5) 'late)
     (neomoon-api-define "t big" "Big." () (make-string 9000 ?a))
     (neomoon-api-define "t boom" "Boom." () (error "bang"))
     (neomoon-api-define "t data" "Data." ((d data :required t)) d)
     ,@body))

(ert-deftest neomoon-api-ok-and-default ()
  (neomoon-api-test--with
   (should (equal (neomoon-api-call '("t" "add" "a" "5")) "ok\n15"))
   (should (equal (neomoon-api-call '("t" "add" "b" "1" "a" "2")) "ok\n3"))))

(ert-deftest neomoon-api-validation ()
  (neomoon-api-test--with
   (should (string-prefix-p "err invalid" (neomoon-api-call '("t" "add"))))
   (should (string-prefix-p "err invalid" (neomoon-api-call '("t" "add" "a" "x"))))
   (should (string-prefix-p "err invalid" (neomoon-api-call '("t" "add" "a" "1" "c" "2"))))
   (should (string-prefix-p "err invalid" (neomoon-api-call '("t" "add" "a"))))
   (should (string-prefix-p "err invalid" (neomoon-api-call '("t" "mode" "m" "z"))))
   (should (equal (neomoon-api-call '("t" "mode" "m" "x" "on" "yes")) "ok\n(\"x\" t)"))
   (should (string-prefix-p "err unknown" (neomoon-api-call '("t" "nope"))))))

(ert-deftest neomoon-api-data-is-never-evaluated ()
  (neomoon-api-test--with
   (should (equal (neomoon-api-call '("t" "data" "d" "(1 \"a\" :k)")) "ok\n(1 \"a\" :k)"))
   (should (string-prefix-p "err invalid" (neomoon-api-call '("t" "data" "d" "#.(kill-emacs)"))))
   (should (string-prefix-p "err invalid" (neomoon-api-call '("t" "data" "d" "#1=(a . #1#)"))))))

(ert-deftest neomoon-api-timeout-cap-failure ()
  (neomoon-api-test--with
   ;; the timeout fires the moment it is armed, so the 5 s handler never runs and nothing waits
   (cl-letf (((symbol-function 'run-with-timer) (lambda (_secs _repeat fn &rest args) (apply fn args) nil))
             ((symbol-function 'cancel-timer) #'ignore))
     (should (string-prefix-p "err timeout" (neomoon-api-call '("t" "slow")))))
   (let ((r (neomoon-api-call '("t" "big"))))
     (should (< (length r) (+ neomoon-api-result-max 100)))
     (should (string-match-p "cut:" r)))
   (should (equal (neomoon-api-call '("t" "boom")) "err failed\nbang"))))

(ert-deftest neomoon-api-rpc-reads-args-left ()
  (neomoon-api-test--with
   (let ((server-eval-args-left (list "t" "add" "a" "1")))
     (should (equal (neomoon-rpc) "ok\n11"))
     (should (null server-eval-args-left)))
   ;; the clients still send the old name
   (let ((server-eval-args-left (list "t" "add" "a" "1")))
     (should (equal (homun-rpc) "ok\n11")))))

(ert-deftest neomoon-api-logs-one-line-per-call ()
  (neomoon-api-test--with
   (neomoon-api-call '("t" "add" "a" "1"))
   (neomoon-api-call '("t" "nope"))
   (should (= 2 (length (split-string (with-temp-buffer (insert-file-contents neomoon-api-log-file)
                                                       (buffer-string))
                                      "\n" t))))))

(ert-deftest neomoon-api-load-only-allowed-roots ()
  (should-error (neomoon-api--allowed-file "/etc/passwd") :type 'neomoon-api-error)
  (should (neomoon-api--allowed-file (locate-library "neomoon-api.el"))))

(ert-deftest neomoon-api-real-entries-registered ()
  (dolist (n '("daemon get" "load file" "transcript refresh" "board get" "compose get"
               "stage show" "stage list" "page open" "face get" "face set"
               "buffer get" "window get" "window set" "window close" "variable set" "approve demo"
               "patch apply" "patch undo" "patch approve" "patch alert" "patch list"))
    (should (assoc n neomoon-api--entries))))

(ert-deftest neomoon-api-schema-is-whole-json ()
  (let* ((neomoon-api-log-file (make-temp-file "neomoon-api-log"))
         (reply (neomoon-api-call '("api" "schema")))
         (entries (json-parse-string (substring reply 3) :object-type 'alist :array-type 'list))
         (set (seq-find (lambda (e) (equal (alist-get 'name e) "window set")) entries))
         (slot (seq-find (lambda (a) (equal (alist-get 'key a) "slot")) (alist-get 'args set))))
    (should (> (length reply) neomoon-api-result-max))
    (should (< (length entries) (length neomoon-api--entries)))
    (should (equal (alist-get 'type slot) "enum"))
    (should (member "slate" (alist-get 'choices slot)))))

(ert-deftest neomoon-api-json-rows-fit-the-cap ()
  (let* ((neomoon-api-result-max 300)
         (text (neomoon-api--json-rows (make-list 40 (make-string 20 ?a)) :k 1))
         (data (json-parse-string text :object-type 'alist)))
    (should (<= (length text) 300))
    (should (= 40 (+ (length (alist-get 'rows data)) (alist-get 'cut data))))))

(ert-deftest neomoon-api-typed-entries ()
  (let ((neomoon-api-log-file (make-temp-file "neomoon-api-log")))
    (set-window-buffer (selected-window) (get-buffer-create "*scratch*"))
    (should (string-prefix-p "err invalid" (neomoon-api-call '("variable" "get" "name" "load-path"))))
    (should (string-prefix-p "err invalid" (neomoon-api-call '("variable" "get" "name" "claude-api-token"))))
    (should (string-match-p "\"value\":\"5\"" (neomoon-api-call '("variable" "get" "name" "neomoon-api-timeout"))))
    (should (string-prefix-p "err invalid" (neomoon-api-call '("mode" "set" "mode" "homun-nope-mode" "state" "on"))))
    (should (string-prefix-p "err invalid" (neomoon-api-call '("window" "set" "buffer" "*scratch*"))))
    (should (string-prefix-p "ok" (neomoon-api-call '("window" "set" "buffer" "*scratch*"
                                                     "showing" "*scratch*"))))))

(ert-deftest neomoon-api-var-reset-takes-the-definition ()
  (let* ((dir (make-temp-file "neomoon-api" t))
         (file (expand-file-name "claude-reset-probe.el" dir))
         (neomoon-cockpit-dir dir)
         (neomoon-api-log-file (make-temp-file "neomoon-api-log")))
    (unwind-protect
        (progn
          (with-temp-file file (insert "(defvar claude-reset-probe (+ 1 1) \"Doc.\")\n"))
          (load file nil t t)
          (setq claude-reset-probe 9)
          (should (string-match-p "\"value\":\"2\"" (neomoon-api-call (quote ("variable" "set" "name" "claude-reset-probe" "reset" "yes")))))
          (should (= 2 (symbol-value 'claude-reset-probe)))
          ;; Only the cockpit's own variables
          (should (string-prefix-p "err invalid" (neomoon-api-call (quote ("variable" "set" "name" "fill-column" "reset" "yes"))))))
      (delete-directory dir t))))

(ert-deftest neomoon-api-variable-get-display-vars ()
  (let ((neomoon-api-log-file (make-temp-file "neomoon-api-log")))
    (with-current-buffer (get-buffer-create "*neomoon-api-hl*")
      (setq-local header-line-format '(" probe " "x")))
    (unwind-protect
        (let ((r (neomoon-api-call '("variable" "get" "name" "header-line-format" "buffer" "*neomoon-api-hl*"))))
          (should (string-prefix-p "ok" r))
          (should (string-match-p "probe" r))
          (should (string-match-p "\"local\":true" r))
          ;; other non-scalar variables stay closed
          (should (string-prefix-p "err invalid" (neomoon-api-call '("variable" "get" "name" "load-path")))))
      (kill-buffer "*neomoon-api-hl*"))))

(ert-deftest neomoon-api-buffer-props ()
  (let ((neomoon-api-log-file (make-temp-file "neomoon-api-log")))
    (with-current-buffer (get-buffer-create "*neomoon-api-props*")
      (erase-buffer)
      (insert "plain " (propertize "bold" 'face 'bold 'help-echo "tip") " tail")
      (overlay-put (make-overlay 7 11) 'homun-probe t))
    (unwind-protect
        (let* ((r (neomoon-api-call '("buffer" "props" "name" "*neomoon-api-props*" "match" "bold" "chars" "6")))
               (j (json-parse-string (substring r 3) :object-type 'plist)))
          (should (string-prefix-p "ok" r))
          (should (= 7 (plist-get j :start)))
          (should (equal "bold" (plist-get (aref (plist-get j :runs) 0) :text)))
          (should (string-match-p "help-echo" (plist-get (aref (plist-get j :runs) 0) :props)))
          (should (= 2 (length (plist-get j :runs))))
          (should (string-match-p "homun-probe" (plist-get (aref (plist-get j :overlays) 0) :props)))
          (should (string-prefix-p "ok" (neomoon-api-call '("buffer" "props" "name" "*neomoon-api-props*" "pos" "1"))))
          (should (string-prefix-p "err invalid" (neomoon-api-call '("buffer" "props" "name" "*neomoon-api-props*"))))
          (should (string-prefix-p "err invalid" (neomoon-api-call '("buffer" "props" "name" "*neomoon-api-props*" "pos" "999"))))
          (should (string-prefix-p "err invalid" (neomoon-api-call '("buffer" "props" "name" "*neomoon-api-props*" "match" "nope")))))
      (kill-buffer "*neomoon-api-props*"))))

(define-derived-mode neomoon-api-probe-mode special-mode "Probe")

(ert-deftest neomoon-api-view-refresh ()
  (let ((neomoon-api-log-file (make-temp-file "neomoon-api-log")) (drawn 0))
    (with-current-buffer (get-buffer-create "*neomoon-api-view*")
      (neomoon-api-probe-mode)
      (setq-local revert-buffer-function (lambda (&rest _) (cl-incf drawn))))
    (with-current-buffer (get-buffer-create "*neomoon-api-file*") (fundamental-mode))
    (unwind-protect
        (progn
          (should (string-match-p "\"refreshed\":\\[\"\\*neomoon-api-view\\*\"\\]"
                                  (neomoon-api-call '("view" "refresh" "buffer" "*neomoon-api-view*"))))
          (should (= 1 drawn))
          ;; a buffer that is no cockpit view is refused, and none shown means nothing drawn
          (should (string-prefix-p "err invalid" (neomoon-api-call '("view" "refresh" "buffer" "*neomoon-api-file*"))))
          (should (string-prefix-p "ok" (neomoon-api-call '("view" "refresh"))))
          (should (= 1 drawn)))
      (kill-buffer "*neomoon-api-view*")
      (kill-buffer "*neomoon-api-file*"))))

(ert-deftest neomoon-api-reload-keeps-other-files-entries ()
  (let ((neomoon-api--entries nil))
    (neomoon-api-define "t other" "From a second file." () 'kept)
    (load (locate-library "neomoon-api.el") nil t)
    (should (assoc "t other" neomoon-api--entries))))

(ert-deftest neomoon-api-files-register-and-survive-reloads ()
  "Every file that registers entries keeps them, in any load order, loaded twice."
  (let* ((dir (file-name-directory (locate-library "neomoon-api.el")))
         (files (seq-filter
                 (lambda (f)
                   (with-temp-buffer
                     (insert-file-contents f)
                     (re-search-forward "(neomoon-api-\\(?:define\\|register\\) \"" nil t)))
                 (append (directory-files dir t "\\.el\\'")
                         (directory-files (expand-file-name "apps" dir) t "\\.el\\'"))))
         (names (apply #'append
                       (mapcar (lambda (f)
                                 (with-temp-buffer
                                   (insert-file-contents f)
                                   (let (acc)
                                     (while (re-search-forward
                                             "^\\s-*(neomoon-api-\\(?:define\\|register\\) \"\\([^\"]+\\)\"" nil t)
                                       (push (match-string 1) acc))
                                     acc)))
                               files)))
         (order (sort (append files files) (lambda (_a _b) (zerop (random 2))))))
    (should (member "compile start" names))
    (dolist (f order) (load f nil t))
    (dolist (n names) (should (assoc n neomoon-api--entries)))))

(ert-deftest neomoon-api-allowed-file-user-config-dir ()
  "`load file' takes a .el file in `neomoon-user-config-dirs'."
  (let* ((dir (make-temp-file "user-cfg-" t))
         (f (expand-file-name "init.el" dir)))
    (unwind-protect
        (progn (write-region "(setq x 1)\n" nil f)
               (let ((neomoon-user-config-dirs nil))
                 (should-error (neomoon-api--allowed-file f) :type 'neomoon-api-error))
               (let ((neomoon-user-config-dirs (list dir)))
                 (should (neomoon-api--allowed-file f))))
      (delete-directory dir t))))

(ert-deftest neomoon-api-mode-set-allowed ()
  "`mode set' turns a known minor mode on in a buffer."
  (with-temp-buffer
    (let ((neomoon-api-log-file (make-temp-file "api-log")))
      (should (string-prefix-p "ok" (neomoon-api-call
                                     (list "mode" "set" "mode" "visual-line-mode" "state" "on"
                                           "buffer" (buffer-name)))))
      (should visual-line-mode))))

(ert-deftest neomoon-api-mode-set-denied ()
  "`mode set' leaves server-mode to the user."
  (should (string-prefix-p "err approval"
                           (neomoon-api-call '("mode" "set" "mode" "server-mode" "state" "on")))))

(ert-deftest neomoon-api-mode-set-not-a-mode ()
  "`mode set' refuses a function that is no minor mode."
  (should (string-prefix-p "err invalid"
                           (neomoon-api-call '("mode" "set" "mode" "car" "state" "on")))))

(ert-deftest neomoon-api-window-close-keeps-the-transcript ()
  (let ((neomoon-api-log-file (make-temp-file "neomoon-api-log"))
        (config (current-window-configuration)))
    (unwind-protect
        (let ((side (split-window-right)))
          (set-window-buffer side (get-buffer-create "*api-close*"))
          (set-window-parameter (selected-window) 'neomoon-region 'transcript)
          (should (string-prefix-p "err invalid" (neomoon-api-call
                                                  (list "window" "close" "showing" (buffer-name (window-buffer (selected-window)))))))
          (should (string-prefix-p "ok" (neomoon-api-call '("window" "close" "showing" "*api-close*"))))
          (should-not (window-live-p side)))
      (set-window-parameter (selected-window) 'neomoon-region nil)
      (set-window-configuration config))))
