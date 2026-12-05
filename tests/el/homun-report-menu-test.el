;;; homun-report-menu-test.el --- ERT for the report menu lab -*- lexical-binding: t -*-

(require 'ert)
(load (expand-file-name "container/experiments/report-menu/homun-report-menu.el"
                        (locate-dominating-file (or load-file-name default-directory) "container"))
      nil t)

(defface homun-report-test-face '((t :foreground "#ffffff" :background "#000000")) "Test face.")

(defmacro homun-report-test--in (&rest body)
  "Run BODY in a cockpit-named buffer with a coloured word, reports in a temp dir."
  `(let* ((dir (make-temp-file "homun-reports" t))
          (homun-report-menu-dir dir)
          (homun-report-menu-live-file (expand-file-name "live.json" dir)))
     (unwind-protect
         (with-temp-buffer
           (rename-buffer "*homun: test*")
           (insert "first line\nsome " (propertize "bad" 'face 'homun-report-test-face 'foo "bar") " text\n")
           (set-window-buffer (selected-window) (current-buffer))
           ,@body)
       (delete-directory dir t))))

(ert-deftest homun-report-menu-contrast-ratio ()
  (should (= 21.0 (homun-report-menu-contrast "#ffffff" "#000000")))
  (should (= 1.0 (homun-report-menu-contrast "#777777" "#777777")))
  (should-not (homun-report-menu-contrast "unspecified-fg" "#000000")))

(ert-deftest homun-report-menu-capture-faces-and-line ()
  (homun-report-test--in
   (write-region "{\"rev\":\"abc123\"}" nil homun-report-menu-live-file nil 'silent)
   (goto-char (point-min))
   (let* ((pos (+ (point-min) (length "first line\nsome ") 1))
          (c (progn (goto-char pos) (homun-report-menu-capture))))
     (should (equal "*homun: test*" (alist-get 'buffer c)))
     (should (equal "some bad text" (alist-get 'line c)))
     (should (equal ["homun-report-test-face"] (alist-get 'faces c)))
     (should (equal "#ffffff" (alist-get 'foreground c)))
     (should (= 21.0 (alist-get 'contrast c)))
     (should (assq 'foo (alist-get 'properties c)))
     (should (equal "abc123" (alist-get 'rev c)))
     (should (member (alist-get 'flavour c) '("gnu" "neomacs")))
     (should (stringp (alist-get 'time c)))
     (should (json-serialize c)))))

(ert-deftest homun-report-menu-capture-uses-the-click ()
  (homun-report-test--in
   (goto-char (point-min))
   (let* ((pos (+ (point-min) (length "first line\nsome ") 1))
          (event `(mouse-3 (,(selected-window) ,pos (0 . 0) 0))))
     (should (equal "some bad text" (alist-get 'line (homun-report-menu-capture event))))
     (should (= 1 (point))))))

(ert-deftest homun-report-menu-error-tail-is-last-five ()
  (homun-report-test--in
   (cl-letf (((symbol-function 'claude-errwatch-list)
              (lambda (&optional limit)
                (vconcat (cl-loop for i from 1 to (or limit 50)
                                  collect `((source . "emacs") (message . ,(format "e%d" i))
                                            (count . 1) (last . "t")))))))
     (let ((errs (alist-get 'errors (homun-report-menu-capture))))
       (should (= 5 (length errs)))
       (should (equal "e1" (alist-get 'message (aref errs 0))))))))

(ert-deftest homun-report-menu-payload-shape ()
  (let* ((json (homun-report-menu-payload "bad colours" t '((buffer . "b"))))
         (o (json-parse-string json :object-type 'alist :false-object nil)))
    (should (equal "bad colours" (alist-get 'text o)))
    (should (eq t (alist-get 'hotfix o)))
    (should (equal "b" (alist-get 'buffer (alist-get 'context o)))))
  (should (eq :false (alist-get 'hotfix
                                (json-parse-string (homun-report-menu-payload "x" nil nil)
                                                   :object-type 'alist :false-object :false)))))

(ert-deftest homun-report-menu-submit-writes-file-and-alarm ()
  (homun-report-test--in
   (let (sent)
     (cl-letf (((symbol-function 'claude-bus-send) (lambda (to alarm msg) (push (list to alarm msg) sent))))
       (let ((file (homun-report-menu-submit "oops" nil '((buffer . "b")))))
         (should (file-exists-p file))
         (should (equal '("manager" "cal-report") (seq-take (car sent) 2)))
         (should (equal (nth 2 (car sent))
                        (with-temp-buffer (insert-file-contents file) (buffer-string)))))))))

(ert-deftest homun-report-menu-entries-follow-the-mode ()
  (homun-report-test--in
   (let ((context-menu-mode nil))
     (homun-report-menu-mode 1)
     (unwind-protect
         (progn
           (should (memq #'homun-report-menu-add context-menu-functions))
           (let ((menu (homun-report-menu-add (make-sparse-keymap "m") nil)))
             (should (lookup-key menu [homun-report-issue]))
             (should (lookup-key menu [homun-report-hotfix]))
             (should (lookup-key menu [homun-report-copy])))
           (with-temp-buffer
             (rename-buffer "scratch-elsewhere")
             (should-not (lookup-key (homun-report-menu-add (make-sparse-keymap "m") nil)
                                     [homun-report-issue]))))
       (homun-report-menu-mode -1))
     (should-not (memq #'homun-report-menu-add context-menu-functions))
     (should-not context-menu-mode))))
