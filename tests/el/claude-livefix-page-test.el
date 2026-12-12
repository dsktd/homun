;;; claude-livefix-page-test.el --- ERT for the livefix timeline page -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -L container/emacs/apps -l tests/el/claude-livefix-page-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'claude-livefix-page)
(defmacro claude-livefix-page-test--dir (spec &rest body)
  "Run BODY with (VAR) bound to a fresh temp directory, removed after."
  (declare (indent 1))
  `(let ((,(car spec) (make-temp-file "lfpage" t)))
     (unwind-protect (progn ,@body) (delete-directory ,(car spec) t))))

(defun claude-livefix-page-test--write (dir rel text)
  (let ((f (expand-file-name rel dir)))
    (make-directory (file-name-directory f) t)
    (with-temp-file f (insert text))))

(ert-deftest claude-livefix-page-rows-and-render ()
  (claude-livefix-page-test--dir (dir)
    (let ((claude-livefix-directory (file-name-as-directory dir)))
      (claude-livefix-page-test--write
       dir "state.json"
       "{\"calls\":[],\"patches\":[{\"id\":\"aaaaaa\",\"ts\":200,\"file\":\"x.el\",\"model\":\"haiku\",\"patch\":\"/p/aaaaaa.el\"}],\"done\":{\"aaaaaa\":\"workaround\",\"bbbbbb\":\"triaged\"}}")
      (claude-livefix-page-test--write dir "status.json" "{\"state\":\"burst-limited\",\"until\":0,\"skipped\":2}")
      (claude-livefix-page-test--write dir "requests/bbbbbb.md" "# r\n- error: void-function foo\n")
      (let ((rows (claude-livefix-page-rows)))
        (should (equal (mapcar (lambda (r) (plist-get r :id)) rows) '("aaaaaa" "bbbbbb")))
        (should (equal (plist-get (car rows) :outcome) "workaround"))
        (should (equal (plist-get (cadr rows) :error) "void-function foo")))
      (with-temp-buffer
        (claude-livefix-page-mode)
        (claude-livefix-page-render)
        (should (string-match-p "burst-limited" (buffer-string)))
        (should (string-match-p "aaaaaa +haiku +workaround" (buffer-string)))
        (goto-char (point-min)) (search-forward "bbbbbb")
        (should (equal (plist-get (claude-livefix-page--row) :id) "bbbbbb"))))))

(ert-deftest claude-livefix-page-file-issue-tags-editor-bug ()
  (let (args)
    (cl-letf (((symbol-function 'claude-tracker-add) (lambda (&rest a) (setq args a) 7)))
      (with-temp-buffer
        (insert "x")
        (put-text-property 1 2 'claude-livefix-row '(:id "aaaaaa" :error "boom" :outcome "triaged" :model "" :patch ""))
        (goto-char 1)
        (claude-livefix-page-file-issue)))
    (should (equal (nth 1 args) (claude-livefix-page-repo)))
    (should (equal (nth 5 args) ["editor_bug"]))))

(provide 'claude-livefix-page-test)
