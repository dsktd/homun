;;; neomoon-buildlog-test.el --- ERT for neomoon-buildlog-mode -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -L container/emacs/widgetry -l tests/el/neomoon-buildlog-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'cl-lib)
(require 'neomoon-buildlog)
(require 'neomoon-builds)

(defun neomoon-buildlog-test--fixture (state)
  "A log and its record in a temp tree; return the log file."
  (let* ((root (make-temp-file "buildlog" t))
         (pdir (expand-file-name "progress" root))
         (log (expand-file-name "proj/20260101T000000Z.log" root)))
    (make-directory pdir t)
    (make-directory (file-name-directory log) t)
    (write-region
     (concat "   Compiling a v1\n   Compiling b v1\n   Compiling c v1\n"
             "\e[1m\e[31merror[E0425]\e[0m: cannot find value `x`\n"
             "  --> src/main.rs:3:5\n")
     nil log nil 'quiet)
    (write-region (json-serialize (list :id "p-1" :tool "cargo" :cmd "cargo build" :cwd "/tmp/proj"
                                        :state state :log log :started (- (float-time) 5)
                                        :updated (float-time)))
                  nil (expand-file-name "p-1.json" pdir) nil 'quiet)
    log))

(defmacro neomoon-buildlog-test--with (state &rest body)
  (declare (indent 1))
  `(let* ((log (neomoon-buildlog-test--fixture ,state))
          (neomoon-builds-dir (expand-file-name "progress" (file-name-directory (directory-file-name (file-name-directory log))))))
     (with-current-buffer (find-file-noselect log)
       (unwind-protect
           (progn (neomoon-buildlog-mode) (font-lock-ensure) ,@body)
         (set-buffer-modified-p nil) (kill-buffer)))))

(ert-deftest neomoon-buildlog-error-is-a-compilation-message ()
  (neomoon-buildlog-test--with "failed"
    (should (derived-mode-p 'compilation-mode))
    (should-not (string-match-p "\e\\[" (buffer-string)))
    (goto-char (point-min))
    (should (re-search-forward "src/main.rs" nil t))
    (should (get-text-property (match-beginning 0) 'compilation-message))
    (should (equal "/tmp/proj/" (file-name-as-directory compilation-directory)))))

(ert-deftest neomoon-buildlog-noise-folds-to-one-line ()
  (neomoon-buildlog-test--with "failed"
    (let ((ov (cl-find-if (lambda (o) (overlay-get o 'homun-label)) (overlays-in (point-min) (point-max)))))
      (should ov)
      (should (string-match-p "Compiling 3 crates" (overlay-get ov 'display)))
      (goto-char (overlay-start ov))
      (neomoon-buildlog-toggle-fold)
      (should-not (overlay-get ov 'display)))))

(ert-deftest neomoon-buildlog-header-shows-state ()
  (neomoon-buildlog-test--with "running"
    (let ((h (overlay-get (cl-find-if (lambda (o) (overlay-get o 'homun-header))
                                      (overlays-in (point-min) (point-max)))
                          'before-string)))
      (should (string-match-p "proj · cargo build · .* running" h))
      (should (string-match-p "▸ error\\[E0425\\]" h))))
  (neomoon-buildlog-test--with "failed"
    (should (string-match-p "✗ failed"
                            (overlay-get (cl-find-if (lambda (o) (overlay-get o 'homun-header))
                                                     (overlays-in (point-min) (point-max)))
                                         'before-string)))))

(provide 'neomoon-buildlog-test)
;;; neomoon-buildlog-test.el ends here
