;;; claude-open-test.el --- ERT for homun:open links and file: links on the stage -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -l tests/el/claude-open-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'cl-lib)
(require 'claude-transcript)
(require 'claude-transcript-open)

(defmacro claude-open-test--in-root (&rest body)
  "Run BODY with `neomoon-root' a scratch directory holding FILE."
  (declare (indent 0))
  `(let* ((neomoon-root (file-truename (make-temp-file "open-root" t)))
          (file (expand-file-name "draft.txt" neomoon-root)))
     (write-region "one\ntwo\n" nil file)
     (unwind-protect (progn ,@body)
       (when-let* ((b (get-file-buffer file))) (kill-buffer b))
       (delete-directory neomoon-root t))))

(ert-deftest claude-open-parse ()
  (let ((spec (claude-transcript--link-parse
               "homun:open?path=%2Fa%2Fb%20c.md&watch=1" "Draft")))
    (should (eq 'open (plist-get spec :type)))
    (should (equal "/a/b c.md" (plist-get spec :path)))
    (should (plist-get spec :watch)))
  (should-not (plist-get (claude-transcript--link-parse "homun:open?path=%2Fa" "x") :watch))
  (should-not (plist-get (claude-transcript--link-parse "homun:open" "x") :path))
  (should-not (claude-transcript--link-widget "[x](homun:open)" "x" "homun:open" 1)))

(ert-deftest claude-open-refuses-outside-root ()
  (claude-open-test--in-root
    (should-error (claude-transcript-open-path "/etc/passwd" t) :type 'user-error)
    (should-error (claude-transcript-open-path
                   (concat neomoon-root "/../etc/passwd") nil) :type 'user-error)
    (should-not (get-file-buffer "/etc/passwd"))))

(ert-deftest claude-open-watch-reverts-without-tail ()
  (claude-open-test--in-root
    (save-window-excursion
      (let ((buffer (claude-transcript-open-path file t)))
        (with-current-buffer buffer
          (should auto-revert-mode)
          (should-not auto-revert-tail-mode))
        (should (claude-transcript-open-watching-p file))
        (should (get-buffer-window buffer))))
    (save-window-excursion
      (kill-buffer (get-file-buffer file))
      (with-current-buffer (claude-transcript-open-path file nil)
        (should-not auto-revert-mode))
      (should-not (claude-transcript-open-watching-p file)))))

(ert-deftest claude-open-watch-keeps-point ()
  (claude-open-test--in-root
    (save-window-excursion
      (with-current-buffer (claude-transcript-open-path file t)
        (goto-char (point-min)) (forward-line 1)
        (let ((line (line-number-at-pos)))
          (write-region "one\ntwo\nthree\n" nil file)
          (revert-buffer t t t)
          (should (= line (line-number-at-pos))))))))

(ert-deftest claude-open-file-link-uses-the-stage ()
  (claude-open-test--in-root
    (save-window-excursion
      (delete-other-windows)
      (let* ((stage (split-window))
             (here (selected-window)))
        (cl-letf (((symbol-function 'neomoon-layout-window)
                   (lambda (region &rest _) (and (eq region 'stage) stage))))
          (claude-transcript--open-file-link (format "file:%s::2" file)))
        (should (equal (buffer-file-name (window-buffer stage)) file))
        (should (= 2 (line-number-at-pos (window-point stage))))
        (should-not (equal (buffer-file-name (window-buffer here)) file))))))

(ert-deftest claude-open-inert-on-the-phone ()
  (claude-open-test--in-root
    (let ((claude-transcript-phone t))
      (should-error (claude-transcript-open-path file t) :type 'user-error)
      (should-not (get-file-buffer file)))))
