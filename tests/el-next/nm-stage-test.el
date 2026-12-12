;;; nm-stage-test.el --- scenes: validator, store, patches, binds, drawing, API -*- lexical-binding: t -*-

(require 'ert)
(require 'nm-stage)
(require 'nm-test-util)

(defconst nm-stage-test--root
  "{\"type\":\"col\",\"children\":[{\"type\":\"text\",\"id\":\"head\",\"text\":\"Build\"},{\"type\":\"bar\",\"id\":\"p\",\"label\":\"build\",\"value\":{\"bind\":\"stage.job.pct\"},\"max\":100},{\"type\":\"stepper\",\"id\":\"s\",\"steps\":[\"read\",\"patch\"],\"states\":[\"done\",\"now\"]},{\"type\":\"widget\",\"id\":\"go\",\"kind\":\"button\",\"label\":\"Go\"},{\"type\":\"widget\",\"id\":\"t\",\"kind\":\"toggle\",\"label\":\"Loud\"}]}")

(defmacro nm-stage-test--with (&rest body)
  "Run BODY on a fresh replica and a temporary root; `said' collects the events."
  (declare (indent 0))
  `(let ((nm-root (make-temp-file "nmstage" t)) (nm-state--docs (make-hash-table :test #'equal))
         (nm-state--dirty nil) (nm-state--subs nil) (nm-view--live nil) (nm-stage--rates (make-hash-table :test #'equal))
         (nm-stage--events (make-hash-table :test #'equal)) said)
     (unwind-protect
         (cl-letf (((symbol-function 'nm-op-say) (lambda (role text) (push (list role text) said)))
                   ((symbol-function 'nm-region-pin) #'ignore)
                   ((symbol-function 'nm-region-window) #'ignore)
                   ((symbol-function 'get-buffer-window) (lambda (&rest _) t))
                   ((symbol-function 'get-buffer-window-list) (lambda (&rest _) nil)))
           ,@body)
       (delete-directory nm-root t))))

(defun nm-stage-test--refusal (thunk)
  "The (ERROR FIELD) THUNK is refused with."
  (condition-case e (progn (funcall thunk) nil) (nm-stage-refused (take 2 (cdr e)))))

(defun nm-stage-test--press (label)
  "Press the button LABEL of the current buffer."
  (goto-char (point-min)) (search-forward label) (backward-char 1) (nm-widget-press))

(ert-deftest nm-stage-show-stores-a-scene-and-replacing-bumps-its-version ()
  (nm-stage-test--with
    (should (= 1 (nm-stage-show "manager" "build" "Build" nm-stage-test--root)))
    (should (= 2 (nm-stage-show "manager" "build" "Build" nm-stage-test--root "pinned")))
    (should (equal (alist-get 'lifetime (nm-stage-scene "build")) "pinned"))
    (should (= 1 (length (nm-stage-scenes))))
    (should (equal (nm-stage-test--refusal (lambda () (nm-stage-show "other" "build" "x" nm-stage-test--root)))
                   '("not owner" "id")))))

(ert-deftest nm-stage-refuses-a-bad-tree-whole-and-names-the-field ()
  (nm-stage-test--with
    (let ((show (lambda (root) (lambda () (nm-stage-show "m" "x" "X" root)))))
      (should (equal (nm-stage-test--refusal (funcall show "{\"type\":\"blob\"}")) '("unknown type blob" "/root/type")))
      (should (equal (nm-stage-test--refusal (funcall show "{\"type\":\"text\"}")) '("text needs text" "/root/text")))
      (should (equal (nm-stage-test--refusal (funcall show "{\"type\":\"col\",\"children\":[{\"type\":\"text\",\"id\":\"a\",\"text\":\"1\"},{\"type\":\"text\",\"id\":\"a\",\"text\":\"2\"}]}"))
                     '("duplicate id a" "/root/children/1/id")))
      (should (equal (nm-stage-test--refusal (funcall show "{\"type\":\"text\",\"text\":{\"bind\":3}}")) '("bind is not a string" "/root/text")))
      (should (equal (nm-stage-test--refusal (funcall show "{\"type\":\"widget\",\"kind\":\"slider\"}"))
                     '("widget kind: one of button, toggle, check, selector, chips, meter" "/root/kind")))
      (should (equal (nm-stage-test--refusal (funcall show "nope")) '("not JSON" "root")))
      (should (equal (nm-stage-test--refusal (lambda () (nm-stage-show "m" "x" "X" nm-stage-test--root "forever")))
                     '("lifetime: one of turn, ephemeral, pinned, system" "lifetime")))
      (should-not (nm-stage-scenes)))))

(ert-deftest nm-stage-refuses-a-picture-that-widgetry-scene-refuses ()
  (skip-unless (fboundp 'widgetry-scene-parse))
  (nm-stage-test--with
    (should (nm-stage-test--refusal
             (lambda () (nm-stage-show "m" "x" "X" "{\"type\":\"ring\",\"colour\":\"plaid\",\"value\":1}"))))))

(ert-deftest nm-stage-patch-is-all-or-none-by-id ()
  (nm-stage-test--with
    (nm-stage-show "m" "b" "B" nm-stage-test--root)
    (should (= 2 (nm-stage-patch "m" "b" "[{\"path\":\"/head/text\",\"set\":\"Done\"}]")))
    (should (equal (alist-get 'text (car (nm-stage--find (alist-get 'root (nm-stage-scene "b")) "head"))) "Done"))
    ;; the second op fails: the first is not applied either
    (should (nm-stage-test--refusal
             (lambda () (nm-stage-patch "m" "b" "[{\"path\":\"/head/text\",\"set\":\"X\"},{\"path\":\"/nope/text\",\"set\":\"Y\"}]"))))
    (should (equal (alist-get 'text (car (nm-stage--find (alist-get 'root (nm-stage-scene "b")) "head"))) "Done"))
    (should (= 2 (alist-get 'version (nm-stage-scene "b"))))
    ;; a list item appended by `-', then removed by id
    (nm-stage-patch "m" "b" "[{\"path\":\"/s/steps/-\",\"insert\":\"ship\"}]")
    (should (equal (alist-get 'steps (car (nm-stage--find (alist-get 'root (nm-stage-scene "b")) "s"))) '("read" "patch" "ship")))))

(ert-deftest nm-stage-patch-keeps-version-owner-and-rate-rules ()
  (nm-stage-test--with
    (nm-stage-show "m" "b" "B" nm-stage-test--root)
    (should (equal (nm-stage-test--refusal (lambda () (nm-stage-patch "m" "b" "[{\"path\":\"/head/text\",\"set\":\"x\"}]" 9)))
                   '("stale version" "if_version")))
    (should (equal (nm-stage-test--refusal (lambda () (nm-stage-patch "other" "b" "[{\"path\":\"/head/text\",\"set\":\"x\"}]")))
                   '("not owner" "id")))
    (let* ((now 100.0) (nm-stage-time-function (lambda () now)))
      (dotimes (_ nm-stage-max-rate) (nm-stage-patch "m" "b" "[{\"path\":\"/head/text\",\"set\":\"x\"}]"))
      (should (equal (nm-stage-test--refusal (lambda () (nm-stage-patch "m" "b" "[{\"path\":\"/head/text\",\"set\":\"y\"}]")))
                     '("too many patches a second" "ops")))
      (setq now 101.5)
      (should (nm-stage-patch "m" "b" "[{\"path\":\"/head/text\",\"set\":\"y\"}]")))))

(ert-deftest nm-stage-keeps-six-tabs-the-least-recently-used-goes ()
  (nm-stage-test--with
    (dotimes (i 7) (nm-stage-show "m" (format "s%d" i) "S" "{\"type\":\"text\",\"text\":\"x\"}"))
    (should (equal (mapcar (lambda (s) (alist-get 'id s)) (nm-stage-scenes)) '("s6" "s5" "s4" "s3" "s2" "s1")))
    (should (file-exists-p (nm-ui-file "stage-closed/s0")))
    (nm-stage-show "m" "p" "P" "{\"type\":\"text\",\"text\":\"x\"}" "pinned")
    (should (= 7 (length (nm-stage-scenes))))))

(ert-deftest nm-stage-close-is-for-the-owner-or-a-user-and-keeps-the-last-state ()
  (nm-stage-test--with
    (nm-stage-show "m" "b" "B" nm-stage-test--root)
    (should (nm-stage-test--refusal (lambda () (nm-stage-close "other" "b"))))
    (nm-stage-close "user" "b")
    (should-not (nm-stage-scene "b"))
    (should (file-exists-p (nm-ui-file "stage-closed/b")))))

(ert-deftest nm-stage-a-publish-redraws-only-the-node-bound-to-it ()
  (nm-stage-test--with
    (nm-stage-show "m" "b" "B" nm-stage-test--root)
    (nm-stage-publish "stage.job.pct" "40")
    (let ((buf (nm-view-open 'stage "b")))
      (unwind-protect
          (with-current-buffer buf
            (should (string-match-p "build.* 40" (nm-test-visible (buffer-string))))
            (should (string-match-p "✓ read" (nm-test-visible (buffer-string))))
            (nm-stage-publish "stage.job.pct" "80")
            (nm-state-flush)
            (should (equal nm-view-drawn '("p")))
            (should (string-match-p "build.* 80" (nm-test-visible (buffer-string)))))
        (kill-buffer buf)))))

(ert-deftest nm-stage-describe-says-the-value-of-the-node-at-point ()
  (nm-stage-test--with
    (nm-stage-show "m" "b" "B" nm-stage-test--root)
    (nm-stage-publish "stage.job.pct" "40")
    (let ((buf (nm-view-open 'stage "b")) said)
      (unwind-protect
          (with-current-buffer buf
            (goto-char (point-min)) (let ((case-fold-search nil)) (search-forward "build"))
            (cl-letf (((symbol-function 'message) (lambda (f &rest a) (setq said (apply #'format f a)))))
              (nm-stage-describe))
            (should (string-match-p "build.* 40" said))
            (goto-char (point-min))
            (should-error (nm-stage-describe) :type 'user-error))
        (kill-buffer buf)))))

(ert-deftest nm-stage-a-bind-may-go-into-a-published-object ()
  (nm-stage-test--with
    (nm-stage-publish "stage.job.p" "{\"phase\":\"link\"}")
    (should (equal (nm-stage--topic "stage.job.p.phase") "link"))
    (should-not (nm-stage--topic "stage.nothing.here"))
    (should (equal (nm-stage-test--refusal (lambda () (nm-stage-publish "other.x" "1"))) '("a stage. or state. topic" "topic")))))

(ert-deftest nm-stage-widget-presses-are-events-to-the-manager ()
  (nm-stage-test--with
    (nm-stage-show "m" "b" "B" nm-stage-test--root)
    (let ((buf (nm-view-open 'stage "b")))
      (unwind-protect
          (with-current-buffer buf
            (nm-stage-test--press "Go")
            (should (equal (car said) '("manager" "[stage b/go click t]")))
            (should (string-match-p "\\[ \\] Loud" (nm-test-visible (buffer-string))))
            (nm-stage-test--press "Loud")
            (should (equal (car said) '("manager" "[stage b/t set true]")))
            (should (string-match-p "\\[x\\] Loud" (nm-test-visible (buffer-string))))
            (nm-stage-test--press "Loud")
            (should (equal (car said) '("manager" "[stage b/t set false]"))))
        (kill-buffer buf)))
    (should (= 3 (length (alist-get 'events (nm-stage-get "b")))))))

(ert-deftest nm-stage-focus-puts-a-callout-on-a-node ()
  (nm-stage-test--with
    (nm-stage-show "m" "b" "B" nm-stage-test--root)
    (nm-stage-focus "b" "s" "look here")
    (should (string-match-p "patch.*◀ look here" (nm-stage-text (nm-stage-scene "b"))))
    (should (equal (nm-stage-test--refusal (lambda () (nm-stage-focus nil nil nil "x"))) '("target: file:PATH:FROM[-TO]" "target")))))

(ert-deftest nm-stage-focus-lights-lines-of-a-visited-file ()
  (nm-stage-test--with
    (let* ((file (expand-file-name "f.txt" nm-root)) (buf (progn (write-region "a\nb\nc\n" nil file) (find-file-noselect file))))
      (unwind-protect
          (progn (should (nm-stage-focus nil nil nil (format "file:%s:2-3" file)))
                 (should-not (nm-stage-focus nil nil nil "file:/nonexistent/x:1")))
        (kill-buffer buf)))))

(ert-deftest nm-stage-the-api-answers-json-and-refusals-are-data ()
  (nm-stage-test--with
    (let ((ok (nm-shim--decode (nm-stage-call "stage show" `((id . "b") (title . "B") (root . ,nm-stage-test--root))))))
      (should (equal ok '((ok . t) (version . 1)))))
    (let ((one (aref (json-parse-string (nm-stage-call "stage list" nil)) 0)))
      (should (equal (gethash "id" one) "b"))
      (should (equal (gethash "owner_role" one) "manager")))
    (let ((got (nm-shim--decode (nm-stage-call "stage get" '((id . "b"))))))
      (should (equal (alist-get 'patches got) 0))
      (should (string-match-p "Build" (alist-get 'text got))))
    (should (equal (nm-stage-refusal (cdr (condition-case e (nm-stage-call "stage patch" '((id . "b") (ops . "[]"))) (nm-stage-refused e))))
                   '((error . "ops: a non-empty list") (field . "ops"))))
    (should (equal (nm-shim--decode (nm-stage-call "stage reset" nil)) '((drawn) (failed))))
    (should (member "stage close" (mapcar #'car nm-stage-api)))
    (should (= 9 (length nm-stage-api)))
    (should (cl-every (lambda (e) (assoc (car e) nm-api--entries)) nm-stage-api))
    ;; through the registry: a refusal is `err invalid' with the field as data
    (should (equal (nm-api-call '("stage" "close" "id" "nope"))
                   "err invalid\n{\"error\":\"no such scene\",\"field\":\"id\"}"))
    (should (string-prefix-p "ok\n" (nm-api-call '("stage" "list"))))))

(ert-deftest nm-stage-reset-draws-the-open-views-again ()
  (nm-stage-test--with
    (nm-stage-show "m" "b" "B" nm-stage-test--root)
    (let ((buf (nm-view-open 'stage "b")))
      (unwind-protect
          (should (equal (nm-stage-reset) (list (list (buffer-name buf)) nil)))
        (kill-buffer buf)))))

(ert-deftest nm-stage-scenes-survive-a-restart ()
  (nm-stage-test--with
    (nm-stage-restore)
    (nm-stage-show "m" "b" "B" nm-stage-test--root)
    (nm-state-flush)
    (nm-state--save "ui/stage" (nm-ui-file "stage")) ; the idle job's work
    (should (file-exists-p (nm-ui-file "stage")))
    (clrhash nm-state--docs)
    (setq nm-state--subs nil)
    (nm-stage-restore)
    (should (nm-stage-scene "b"))))

(ert-deftest nm-stage-relays-scenes-and-topics-read-only ()
  (nm-stage-test--with
    (nm-stage-show "m" "a" "A" nm-stage-test--root)
    (nm-stage-show "m" "b" "B" nm-stage-test--root)
    (nm-stage-publish "stage.job.pct" "42")
    (nm-stage--mirror-write)
    (let* ((json (with-temp-buffer (insert-file-contents (nm-service-file "emacs/next/stage.json"))
                                   (buffer-string)))
           (doc (nm-shim--decode json)))
      (should (= 0 (alist-get 'rank (alist-get 'b (alist-get 'scenes doc)))))
      (should (= 42 (alist-get 'stage\.job\.pct (alist-get 'topics doc))))
      ;; the remote: same scenes in the same order, the topic where a bind finds it
      (clrhash nm-state--docs)
      (nm-state-load "stage" doc)
      (nm-stage--from-relay)
      (should (equal (mapcar (lambda (s) (alist-get 'id s)) (nm-stage-scenes)) '("b" "a")))
      (should (equal (alist-get 'title (nm-stage-scene "a")) "A"))
      (should-not (alist-get 'rank (nm-stage-scene "a")))
      (should (= 42 (nm-stage--topic "stage.job.pct"))))))

(provide 'nm-stage-test)
;;; nm-stage-test.el ends here
