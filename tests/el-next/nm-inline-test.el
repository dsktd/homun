;;; nm-inline-test.el --- widget links and blocks in a reply, answered through the stub owner -*- lexical-binding: t -*-

(require 'ert)
(require 'nm-transcript)
(require 'nm-test-stub)
(require 'nm-test-util)

(defun nm-inline-test--doc (text)
  "A session document with one reply block m1 holding TEXT."
  (json-serialize `((session . ((v . 1))) (turns . [((id . "t1") (n . 1) (state . "done") (started . 1.0))])
                    (blocks . [((id . "m1") (turn . "t1") (type . "text") (text . ,text) (state . "closed"))])
                    (permissions . []))))

(defmacro nm-inline-test--with (text &rest body)
  "Run BODY in the transcript of role r, whose one reply says TEXT, on the stub owner."
  (declare (indent 1))
  `(let ((nm-root (make-temp-file "nminline" t)) (nm-view--live nil) (nm-inline--seen (make-hash-table :test #'equal))
         (nm-op--inflight (make-hash-table :test #'equal)) (nm-op--watched (make-hash-table :test #'equal)))
     (unwind-protect
         (cl-letf (((symbol-function 'get-buffer-window) (lambda (&rest _) t))
                   ((symbol-function 'get-buffer-window-list) (lambda (&rest _) nil)))
           (nm-stub-with
             (setq nm-stub-answer #'nm-stub-owner)
             (nm-op-restore)
             (nm-stub-join sock (nm-inline-test--doc ,text))
             (let ((buf (nm-transcript-open "r")))
               (unwind-protect (with-current-buffer buf ,@body) (kill-buffer buf)))))
       (delete-directory nm-root t))))

(defun nm-inline-test--text () (nm-test-visible (buffer-string)))

(defun nm-inline-test--press (label &optional n)
  "Press the Nth (default first) widget whose text is LABEL."
  (goto-char (point-min))
  (dotimes (_ (or n 1)) (search-forward label))
  (backward-char 1)
  (nm-widget-press))

(defun nm-inline-test--settle ()
  "Wait until no op waits."
  (nm-stub-wait (lambda () (null (nm-op-list)))))

(ert-deftest nm-inline-a-click-answers-once-and-the-users-block-marks-it ()
  (nm-inline-test--with "Rebuild? [Yes](neomoon:click/yes) [No](neomoon:click/no)"
    (should (string-match-p "Rebuild\\? +Yes +No" (nm-inline-test--text)))
    (nm-inline-test--press "Yes")
    ;; pending, drawn as pending; pressing again sends nothing more
    (nm-inline-test--press "Yes")
    (nm-inline-test--settle)
    (should (= (length nm-stub-acts) 1))
    (should (equal (alist-get 'text (car nm-stub-acts)) "[clicked yes on m1] neomoon:click/yes?state=done"))
    (let ((text (nm-inline-test--text)))
      (should (string-match-p "✓ Yes +No" text))
      (should (string-match-p "You" text)))
    ;; the group is answered: No does nothing now
    (nm-inline-test--press "No")
    (should (= (length nm-stub-acts) 1))
    (should-not (nm-op-list))))

(ert-deftest nm-inline-a-toggle-keeps-its-value-in-state-and-send-is-a-set ()
  (nm-inline-test--with "[Mute](neomoon:toggle?id=mute&on=0)"
    (should (string-match-p "Mute +☐ off +Send" (nm-inline-test--text)))
    (nm-inline-test--press "off")
    (should (equal (nm-widget-value "m1" "mute") "on"))
    (should (string-match-p "☑ on" (nm-inline-test--text)))
    (should-not nm-stub-acts)               ; changing a value changes nothing outside the editor
    (nm-inline-test--press "Send")
    (nm-inline-test--settle)
    (should (string-match-p "\\`\\[set mute=on on m1\\]" (alist-get 'text (car nm-stub-acts))))
    (should (string-match-p "✓ sent" (nm-inline-test--text)))))

(ert-deftest nm-inline-slider-selector-and-checks ()
  (nm-inline-test--with (concat "[V](neomoon:slider?id=vol&value=4&min=0&max=10) "
                                "[S](neomoon:selector?id=sel&choice=a&choices=a,b) "
                                "[C](neomoon:checks?id=chk&choices=x,y&value=x)")
    (nm-inline-test--press "+")
    (should (= (nm-widget-value "m1" "vol") 5))
    (nm-inline-test--press "b")
    (should (equal (nm-widget-value "m1" "sel") "b"))
    (nm-inline-test--press "y")
    (should (equal (nm-widget-value "m1" "chk") "x,y"))
    (nm-inline-test--press "x")
    (should (equal (nm-widget-value "m1" "chk") "y"))))

(ert-deftest nm-inline-a-widgetry-block-and-a-component-in-a-reply ()
  (nm-inline-test--with "Pick:\n```widgetry\n(buttons (go \"Go\") (stop \"Stop\"))\n```\n```status\n(done \"Build\" \"3 s\")\n```\nafter"
    (let ((text (nm-inline-test--text)))
      (should (string-match-p "Pick:\n Go   Stop \n✓ Build  3 s\nafter" text)))
    (nm-inline-test--press "Stop")
    (nm-inline-test--settle)
    (should (equal (alist-get 'text (car nm-stub-acts)) "[clicked stop on m1] neomoon:click/stop?state=done"))))

(ert-deftest nm-inline-a-block-that-does-not-draw-shows-its-source-and-says-so-once ()
  (nm-inline-test--with "```status\n(oops\n```\n[B](neomoon:click/bad id)"
    (let (signals)
      (add-hook 'nm-inline-signal-hook (lambda (kind detail) (push (cons kind detail) signals)))
      (nm-view-render)
      (nm-view-render)
      (remove-hook 'nm-inline-signal-hook (car nm-inline-signal-hook))
      (let ((text (nm-inline-test--text)))
        (should (string-match-p "(oops" text))
        (should (string-match-p "⚠ status not drawn" text))
        (should (string-match-p "bad id" text)))
      (should (= (length signals) 0)))))        ; the first draw happened before the hook was added

(ert-deftest nm-inline-the-failure-is-signalled-once-however-often-it-is-drawn ()
  (let* (signals (nm-inline--seen (make-hash-table :test #'equal))
         (nm-inline-signal-hook (list (lambda (kind detail) (push (cons kind detail) signals)))))
    (dotimes (_ 3) (nm-inline-fence "status" "(oops"))
    (dotimes (_ 2) (nm-inline-link "x" "neomoon:link?id=l"))
    (should (= (length signals) 2))
    (should (eq (car (nth 0 signals)) 'link))))

(ert-deftest nm-inline-a-web-link-opens-only-a-web-url ()
  (let ((nm-widget-context '("r" . "m1")) opened)
    (cl-letf (((symbol-function 'browse-url) (lambda (u) (push u opened))))
      (with-temp-buffer
        (insert (nm-inline-link "Docs" "neomoon:link?url=https%3A%2F%2Fexample.org%2Fa"))
        (goto-char 2) (nm-widget-press)
        (should (equal opened '("https://example.org/a")))))
    (let ((nm-inline--seen (make-hash-table :test #'equal)))
      (should (eq (get-text-property 0 'face (nm-inline-link "Bad" "neomoon:link?url=javascript%3Aalert(1)")) 'nm-error)))
    (should-not (nm-inline-link "x" "https://example.org"))))

(ert-deftest nm-inline-only-a-reply-with-widgets-carries-state ()
  (let ((nm-state--docs (make-hash-table :test #'equal)) (nm-state--dirty nil) (nm-state--subs nil))
    (should-not (nm-inline-state "r" '((id . "m1") (text . "plain [a](https://x.y) text"))))
    (should (nm-inline-state "r" '((id . "m1") (text . "[Y](neomoon:click/y)"))))
    (should (nm-inline-state "r" '((id . "m1") (text . "```status\n(done \"x\")\n```"))))
    ;; the same string asked twice (the second answer is the remembered one), and a changed one
    (let ((text (concat "[Y](neomoon:" "click/y)")))
      (dotimes (_ 2) (should (nm-inline-state "r" `((id . "m1") (text . ,text)))))
      (should (nm-inline-state "r" `((id . "m1") (text . ,(copy-sequence text)))))
      (should-not (nm-inline-state "r" `((id . "m1") (text . ,(copy-sequence "plain"))))))))

(ert-deftest nm-inline-a-more-block-is-a-fold-that-tab-and-a-press-toggle ()
  (nm-inline-test--with "Summary\n```more\nthe **detail**\n- two\n```\nafter"
    (should (string-suffix-p "\nSummary\n › more   2 lines\nafter" (nm-inline-test--text)))
    (goto-char (point-min)) (search-forward "more")
    (nm-transcript-fold)
    (nm-state-flush)
    (should (string-suffix-p "\nSummary\n ⌄ more \n  the detail\n  • two\nafter" (nm-inline-test--text)))
    ;; the state is a document, keyed by message and text: it outlives a redraw
    (should (string-prefix-p "m1/" (symbol-name (caar (nm-get "ui/folds")))))
    (nm-view-render)
    (should (string-match-p "the detail" (nm-inline-test--text)))
    ;; TAB anywhere in the open body closes it; a press on the row opens it again
    (goto-char (point-min)) (search-forward "the det")
    (nm-transcript-fold)
    (nm-state-flush)
    (should-not (string-match-p "the detail" (nm-inline-test--text)))
    (nm-inline-test--press "more")
    (nm-state-flush)
    (should (string-match-p "the detail" (nm-inline-test--text)))))

(ert-deftest nm-inline-a-more-block-outside-a-message-is-its-text ()
  (should (equal (substring-no-properties (nm-inline-fence "more" "a\nb")) "  a\n  b")))

(ert-deftest nm-inline-an-image-under-the-root-is-drawn-in-a-reply-only ()
  (let* ((nm-root (make-temp-file "nmimage" t)) (nm-transport 'local)
         (file (expand-file-name "shots/a.png" nm-root)) (out (make-temp-file "nmout" nil ".png")))
    (unwind-protect
        (progn
          (make-directory (file-name-directory file) t)
          (write-region "x" nil file nil 'silent)
          (write-region "x" nil (expand-file-name "shots/a.txt" nm-root) nil 'silent)
          (let* ((nm-widget-context '("r" . "m1"))
                 (s (nm-md-render (format "look\n![the login](%s)" file)))
                 (at (string-match " \nthe login" s)) (spec (get-text-property at 'display s)))
            (should (equal (substring-no-properties s) "look\n \nthe login"))
            (should (eq (car spec) 'image))
            (should (equal (plist-get (cdr spec) :file) (file-truename file)))
            (should (eq (plist-get (cdr spec) :type) 'png))
            (should (>= (plist-get (cdr spec) :max-width) 50))
            (should (equal (get-text-property at 'nm-image s) (file-truename file)))
            ;; the open link names the same file
            (should (get-text-property 0 'display
                                       (nm-md-render (format "![](neomoon:open?path=%s)" (url-hexify-string file)))))
            ;; not a picture, missing, outside the root, a URL: the dim line
            (dolist (target (list (expand-file-name "shots/a.txt" nm-root) (expand-file-name "no.png" nm-root)
                                  out "https://example.org/a.png" "shots/a.png"))
              (should (equal (substring-no-properties (nm-md-render (format "![c](%s)" target)))
                             (format "c (image not reachable: %s)" target))))
            ;; a device has none of the host's files
            (let ((nm-transport 'remote))
              (should (string-match-p "image not reachable" (nm-md-render (format "![c](%s)" file))))))
          ;; text that is not a reply draws no picture
          (should (string-match-p "image not reachable" (nm-md-render (format "![c](%s)" file)))))
      (delete-directory nm-root t) (delete-file out))))

(provide 'nm-inline-test)
;;; nm-inline-test.el ends here
