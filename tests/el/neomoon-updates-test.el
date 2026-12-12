;;; neomoon-updates-test.el --- ERT for the Updates page and the for-you list -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -L container/emacs/widgetry -l tests/el/neomoon-updates-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'neomoon-updates)
(require 'neomoon-for-you)

(defun neomoon-updates-test--set (&rest shas)
  (let ((h (make-hash-table :test #'equal))) (dolist (s shas) (puthash s t h)) h))

(ert-deftest neomoon-updates-rows-stop-at-first-all-live ()
  (let* ((all (neomoon-updates-test--set "b" "c"))
         (rows (neomoon-updates-rows '(("a" . "new") ("b" . "old") ("c" . "older"))
                                   `((published . ,(neomoon-updates-test--set "a" "b" "c"))
                                     (pin . ,all) (manager . ,all) (editor . ,all) (mechanic . ,all)))))
    (should (equal (mapcar (lambda (r) (plist-get r :sha)) rows) '("a" "b")))
    (should (equal (alist-get 'pin (plist-get (car rows) :steps)) 'todo))
    (should (equal (alist-get 'published (plist-get (car rows) :steps)) 'done))))

(ert-deftest neomoon-updates-unknown-rev-is-unknown ()
  (let ((rows (neomoon-updates-rows '(("a" . "x")) '((published . nil)))))
    (should (eq (alist-get 'published (plist-get (car rows) :steps)) 'unknown))))

(ert-deftest neomoon-updates-action-per-step ()
  (let ((row (lambda (&rest todo)
               (list :steps (mapcar (lambda (s) (cons (car s) (if (memq (car s) todo) 'todo 'done)))
                                    neomoon-updates-steps)))))
    (should (eq (plist-get (neomoon-updates-action (funcall row 'published 'pin)) :kind) 'wait))
    (should (equal (plist-get (neomoon-updates-action (funcall row 'pin 'manager)) :command) "home-manager switch"))
    (should (eq (plist-get (neomoon-updates-action (funcall row 'manager 'editor)) :kind) 'recreate))
    (should (equal (plist-get (neomoon-updates-action (funcall row 'editor)) :command) "homun editor restart"))
    (should (eq (plist-get (neomoon-updates-action (funcall row) t) :kind) 'phone))
    (should (eq (plist-get (neomoon-updates-action nil) :kind) 'none))))

(ert-deftest neomoon-updates-manifest-version-orders-like-the-gateway ()
  "Top level sorted, then widgetry sorted: the hash of \"SHA NAME\\n\" lines."
  (should (equal (neomoon-updates-manifest-version '(("widgetry/w.el" . "3") ("b.el" . "2") ("a.el" . "1")))
                 (substring (secure-hash 'sha256 "1 a.el\n2 b.el\n3 widgetry/w.el\n") 0 8))))

(defun neomoon-updates-test--draw (data)
  (let ((neomoon-updates-model-function (lambda () data)))
    (neomoon-view-render 'updates (current-buffer))))

(ert-deftest neomoon-updates-insert-from-glance-strings ()
  "The page draws the glance's JSON form (strings for kinds and steps), with the host command."
  (with-temp-buffer
    (neomoon-updates-test--draw '(:rows [(:sha "abc1234" :subject "Fix it" :steps ("done" "done" "todo" "todo" "todo" "todo"))]
                            :action (:label "Run home-manager switch" :kind "host" :command "home-manager switch")
                            :revs (:published "abc1234" :pin "0000000")
                            :phones [(:name "phone" :loaded "aaaa" :age 5)] :served "aaaa"))
    (let ((text (buffer-string)))
      (should (string-match-p "Run home-manager switch" text))
      (should (string-match-p "on the host: home-manager switch" text))
      (should (string-match-p "abc1234 Fix it" text))
      (should (string-match-p "phone .*loaded aaaa, served aaaa" text)))))

(ert-deftest neomoon-updates-fold-toggle-shows-its-lines ()
  "A fold is hidden until its glyph's command runs; only its node is redrawn."
  (with-temp-buffer
    (neomoon-updates-test--draw '(:rows [] :action (:label "Up to date" :kind "none")))
    (goto-char (point-min))
    (search-forward "Up to date")
    (should (get-text-property (match-beginning 0) 'invisible))
    (goto-char (point-min))
    (funcall (get-text-property (1- (search-forward "›")) 'neomoon-fold-command))
    (search-forward "Up to date")
    (should-not (get-text-property (match-beginning 0) 'invisible))))

;;;; The glance: a verdict, one line per channel

(defconst neomoon-updates-test--now 1796070000)
(defconst neomoon-updates-test--rev-a "396109f320dcdd225c2373b6c651bda1495acb22")
(defconst neomoon-updates-test--rev-b "ce852308a738bdba5c156bc2b7c7eebaf65537e7")

(defun neomoon-updates-test--src (&rest over)
  "Sources as the files give them: a healthy host, nothing staged."
  (let ((src (list :now neomoon-updates-test--now
                   :status `((host . ((pin . ,neomoon-updates-test--rev-a) (pin_state . "current") (pin_why . "")))
                             (sync_failed . nil))
                   :live '((state . "off") (rev . "3265ba1") (why . ""))
                   :stage (list "ready" (- neomoon-updates-test--now 600) "abc")
                   :staged nil
                   :running-rev neomoon-updates-test--rev-a
                   :log "pulling ghcr.io/dsktd/homun:396109f\nstaged abc\n"
                   :emacs 'current :emacs-at (- neomoon-updates-test--now 7200)
                   :dotfiles-ci '((conclusion . "success") (at . 1796069000))
                   :publish '((conclusion . "success") (at . 1796069000)))))
    (while over (setq src (plist-put src (pop over) (pop over))))
    src))

(defun neomoon-updates-test--ch (summary key)
  (seq-find (lambda (c) (equal (plist-get c :key) key)) (plist-get summary :channels)))

(defun neomoon-updates-test--page (summary)
  (with-temp-buffer
    (neomoon-updates-test--draw (list :verdict (plist-get summary :verdict) :channels (plist-get summary :channels)
                                :rows [] :action '(:label "Up to date" :kind "none")))
    (buffer-string)))

(ert-deftest neomoon-updates-verdict-good ()
  (let* ((s (neomoon-updates-summary (neomoon-updates-test--src)))
         (v (plist-get s :verdict)))
    (should (equal (plist-get v :kind) "good"))
    (should (equal (plist-get v :text) "All good"))
    (should-not (plist-get (plist-get v :action) :kind))))

(ert-deftest neomoon-updates-verdict-ready ()
  (let* ((s (neomoon-updates-summary
             (neomoon-updates-test--src :staged `((rev . ,neomoon-updates-test--rev-b) (built . 1796069630)))))
         (v (plist-get s :verdict)))
    (should (equal (plist-get v :kind) "ready"))
    (should (equal (plist-get v :text) "Update ready: recreate when idle"))
    (should (equal (plist-get (plist-get v :action) :kind) "recreate"))
    (should (equal (plist-get (neomoon-updates-test--ch s "image") :state) "warn"))))

(ert-deftest neomoon-updates-verdict-held-live ()
  (let* ((s (neomoon-updates-summary
             (neomoon-updates-test--src :live '((state . "held") (rev . "3265ba1") (why . "gate failed: ERT")))))
         (v (plist-get s :verdict)))
    (should (equal (plist-get v :kind) "broken"))
    (should (string-prefix-p "Broken: live code held" (plist-get v :text)))
    (should (string-match-p "gate failed: ERT" (plist-get v :text)))
    (should (equal (plist-get (plist-get v :action) :kind) "live"))
    (should (equal (plist-get (neomoon-updates-test--ch s "live") :word) "held"))))

(ert-deftest neomoon-updates-verdict-failed-build ()
  (let* ((s (neomoon-updates-summary
             (neomoon-updates-test--src :stage (list "failed" (- neomoon-updates-test--now 60) nil))))
         (v (plist-get s :verdict)))
    (should (equal (plist-get v :kind) "broken"))
    (should (string-prefix-p "Broken: image" (plist-get v :text)))
    (should (equal (plist-get (plist-get v :action) :kind) "host"))
    (should (equal (plist-get (plist-get v :action) :command) "homun host sync"))
    (should (equal (plist-get (neomoon-updates-test--ch s "image") :state) "bad"))))

(ert-deftest neomoon-updates-verdict-failed-emacs-build ()
  (let ((v (plist-get (neomoon-updates-summary (neomoon-updates-test--src :emacs 'failed)) :verdict)))
    (should (equal (plist-get v :kind) "broken"))
    (should (equal (plist-get (plist-get v :action) :kind) "emacs"))))

(ert-deftest neomoon-updates-one-line-per-channel ()
  (let* ((s (neomoon-updates-summary
             (neomoon-updates-test--src :staged `((rev . ,neomoon-updates-test--rev-b)))))
         (keys (mapcar (lambda (c) (plist-get c :key)) (plist-get s :channels)))
         (page (neomoon-updates-test--page s)))
    (should (equal keys '("pin" "image" "live" "emacs" "dotfiles ci" "publish")))
    (dolist (k keys)
      (should (= 1 (length (seq-filter (lambda (l) (string-match-p (format "\\`  %s " (regexp-quote k)) l))
                                       (split-string page "\n"))))))
    (should (string-match-p "Update ready: recreate when idle" page))))

(ert-deftest neomoon-updates-missing-source-is-unknown ()
  (let* ((s (neomoon-updates-summary (list :now neomoon-updates-test--now)))
         (v (plist-get s :verdict)))
    (dolist (c (append (plist-get s :channels) nil))
      (should (equal (plist-get c :state) "unknown"))
      (should (equal (plist-get c :word) "unknown")))
    (should (equal (plist-get v :kind) "unknown"))))

(ert-deftest neomoon-updates-image-origin-and-meter ()
  (let* ((built (neomoon-updates-test--ch
                 (neomoon-updates-summary
                  (neomoon-updates-test--src :staged `((rev . ,neomoon-updates-test--rev-b))
                                           :log "pulling ghcr.io/x\nbuilding claude:staged from launcher ce85\n"))
                 "image"))
         (pulled (neomoon-updates-test--ch
                  (neomoon-updates-summary (neomoon-updates-test--src :staged `((rev . ,neomoon-updates-test--rev-b))))
                  "image"))
         (building (neomoon-updates-test--ch
                    (neomoon-updates-summary
                     (neomoon-updates-test--src :stage (list "building" (- neomoon-updates-test--now 130) "14/28")))
                    "image")))
    (should (string-match-p "built locally" (plist-get built :detail)))
    (should (string-match-p "pulled" (plist-get pulled :detail)))
    (should (equal (plist-get building :word) "building"))
    (should (= (plist-get building :progress) 0.5))
    (should (= (plist-get building :age) 130))))

(ert-deftest neomoon-updates-tail-reads-the-last-lines ()
  (let ((file (make-temp-file "updates-log" nil nil "one\ntwo\n\nthree\n")))
    (unwind-protect
        (progn (should (equal (neomoon-updates--tail file 2) ["two" "three"]))
               (should (equal (neomoon-updates--tail (concat file "-gone") 2) [])))
      (delete-file file))))

(ert-deftest neomoon-for-you-pill-empty-at-zero ()
  (should (equal (neomoon-for-you-label 0) ""))
  (should (equal (neomoon-for-you-label 2) "2 for you")))

(ert-deftest neomoon-for-you-signin-within-a-day ()
  (should (neomoon-for-you-signin '(:expires 1500) 1000))
  (should-not (neomoon-for-you-signin (list :expires (+ 1000 90000)) 1000))
  (should-not (neomoon-for-you-signin nil 1000)))

(ert-deftest neomoon-for-you-filed-items-and-buttons ()
  (let* ((items (neomoon-for-you-filed [(:id "a" :kind "host" :title "Run x" :command "homun editor restart")
                                      (:kind "bad")]))
         (it (car items)))
    (should (= 1 (length items)))
    (should (equal (neomoon-for-you-button-label it) "Copy command"))
    (with-temp-buffer
      (neomoon-for-you--item-text (car items) nil)
      (should (string-match-p "on the host: homun editor restart" (buffer-string))))))

(ert-deftest neomoon-for-you-items-read-the-file ()
  (let* ((dir (make-temp-file "fy" t))
         (neomoon-for-you-file (expand-file-name "items.json" dir))
         (neomoon-for-you-signin-file (expand-file-name "none.json" dir)))
    (with-temp-file neomoon-for-you-file
      (insert "[{\"id\":\"p\",\"kind\":\"playtest\",\"title\":\"Try kart\",\"since\":1}]"))
    (should (member "Try kart" (mapcar (lambda (i) (plist-get i :title)) (neomoon-for-you-items))))))

(ert-deftest neomoon-updates-data-serializes ()
  "The glance carries the page: json-serialize must take it."
  (let ((neomoon-updates--cache (cons (float-time) nil)))
    (cl-letf (((symbol-function 'neomoon-updates-data)
               (lambda (&rest _) (list :rows [] :action (list :label "x" :kind (symbol-name 'wait)) :revs '(:pin :null)
                                       :phones [] :served :null :status :null :alarm :null))))
      (should (json-serialize (neomoon-updates-data) :null-object :null :false-object :false)))))

(ert-deftest neomoon-for-you-widgets-before-the-users-message-are-answered ()
  (with-temp-buffer
    (insert "ask ")
    (let ((m (copy-marker (point))))
      (insert (propertize "You" 'face 'claude-transcript-you-name) " ok")
      (setq-local claude-transcript--widget-groups (make-hash-table :test #'equal))
      (puthash '("u1" . "g") (list (list 'widgetry-button :from m)) claude-transcript--widget-groups)
      (should-not (neomoon-for-you--widgets))
      (goto-char (point-max)) (set-marker m (point)) (insert "more")
      (should (= 1 (length (neomoon-for-you--widgets)))))))

;; The 5 s pill neither searches an unchanged transcript again nor rebuilds an unchanged pill
(ert-deftest neomoon-for-you-pill-tick-reuses-what-is-unchanged ()
  (with-temp-buffer
    (insert (propertize "You" 'face 'claude-transcript-you-name) " hi\n")
    (let* ((searches 0) (buttons 0) (n 2)
           (neomoon-for-you--pill "") (neomoon-for-you--pill-count nil)
           (neomoon-for-you-items-function (lambda () (make-list n 'item))))
      (cl-letf* ((search (symbol-function 'neomoon-for-you--last-you-search))
                 ((symbol-function 'neomoon-for-you--last-you-search)
                  (lambda () (cl-incf searches) (funcall search)))
                 ((symbol-function 'neomoon-button)
                  (lambda (label &rest _) (cl-incf buttons) label)))
        (should (= (neomoon-for-you--last-you) 1))
        (should (= (neomoon-for-you--last-you) 1))
        (should (= searches 1))
        (insert (propertize "You" 'face 'claude-transcript-you-name))
        (should (= (neomoon-for-you--last-you) 8))
        (should (= searches 2))
        (neomoon-for-you-pill-update)
        (neomoon-for-you-pill-update)
        (should (= buttons 1))
        (setq n 3)
        (neomoon-for-you-pill-update)
        (should (equal neomoon-for-you--pill " 3 for you"))
        (should (= buttons 2))))))
