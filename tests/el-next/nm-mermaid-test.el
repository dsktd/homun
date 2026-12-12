;;; nm-mermaid-test.el --- a mermaid fence becomes an image, else stays code -*- lexical-binding: t -*-

(require 'ert)
(require 'nm-mermaid)

(defun nm-mermaid-test--wait (pred)
  "Wait up to 5 s until PRED holds."
  (let ((end (+ (float-time) 5)))
    (while (and (not (funcall pred)) (< (float-time) end))
      (accept-process-output nil 0.05) (sit-for 0.05))))

(defmacro nm-mermaid-test--with (cmd &rest body)
  "Run BODY with the renderer argv CMD, an empty root and no state."
  (declare (indent 1))
  `(let* ((nm-root (make-temp-file "nmmer" t)) (nm-transport 'local)
          (nm-mermaid-command ,cmd) (nm-mermaid--running 0)
          (nm-mermaid--state (make-hash-table :test #'equal))
          (nm-widget-context '("r" . "m1")) (nm-md-fence-function nil)
          (nm-mermaid-test--draws 0))
     (add-function :around nm-md-fence-function #'nm-mermaid--fence)
     (cl-letf (((symbol-function 'nm-mermaid--redraw) (lambda () (cl-incf nm-mermaid-test--draws))))
       (unwind-protect (progn ,@body) (delete-directory nm-root t)))))

(defvar nm-mermaid-test--draws 0 "Redraws asked for.")

(defconst nm-mermaid-test--text "```mermaid\ngraph TD\nA-->B\n```")

(ert-deftest nm-mermaid-draws-code-first-then-the-image ()
  (nm-mermaid-test--with '("sh" "-c" "cp \"$4\" \"$6\"" "x")
    (should (string-match-p "graph TD" (nm-md-render nm-mermaid-test--text)))
    (nm-mermaid-test--wait (lambda () (> nm-mermaid-test--draws 0)))
    (let* ((s (nm-md-render nm-mermaid-test--text)) (at (string-match " \nmermaid" s)))
      (should at)
      (should (eq (car (get-text-property at 'display s)) 'image))
      (should (eq (plist-get (cdr (get-text-property at 'display s)) :type) 'svg)))))

(ert-deftest nm-mermaid-a-failure-stays-code-with_the_reason-and-is-not-retried ()
  (nm-mermaid-test--with '("sh" "-c" "echo bad syntax >&2; exit 3" "x")
    (nm-md-render nm-mermaid-test--text)
    (nm-mermaid-test--wait (lambda () (> nm-mermaid-test--draws 0)))
    (let ((s (nm-md-render nm-mermaid-test--text)))
      (should (string-match-p "graph TD" s))
      (should (string-match-p "diagram not drawn: bad syntax" s)))
    (should (= nm-mermaid--running 0))))

(ert-deftest nm-mermaid-the-block-state-changes-when-the-job-ends ()
  (nm-mermaid-test--with '("sh" "-c" "cp \"$4\" \"$6\"" "x")
    (let ((block `((text . ,nm-mermaid-test--text))) before)
      (nm-md-render nm-mermaid-test--text)
      (setq before (nm-mermaid--state-of "r" block))
      (nm-mermaid-test--wait (lambda () (> nm-mermaid-test--draws 0)))
      (should-not (equal before (nm-mermaid--state-of "r" block))))))

(ert-deftest nm-mermaid-other-fences-and-huge-sources-are-left-alone ()
  (nm-mermaid-test--with '("false")
    (should-not (nm-mermaid--draw (make-string (1+ nm-mermaid-max) ?a)))
    (should (string-match-p "echo" (nm-md-render "```sh\necho\n```")))))

(provide 'nm-mermaid-test)
;;; nm-mermaid-test.el ends here
