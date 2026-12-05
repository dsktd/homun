;;; neomoon-paths-test.el --- ERT for the one place the workspace root is set -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -l tests/el/neomoon-paths-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'cl-lib)

(defun neomoon-paths-test--eval (root form)
  "Output of FORM in a fresh Emacs whose HOMUN_ROOT is ROOT (nil: unset)."
  (with-temp-buffer
    (let* ((process-environment
            (append (and root (list (concat "HOMUN_ROOT=" root)))
                    (cl-remove-if (lambda (e) (string-prefix-p "HOMUN_ROOT=" e)) process-environment)))
           (src (file-name-directory (or (locate-library "neomoon-host") (error "neomoon-host not on load-path"))))
           (code (call-process (expand-file-name invocation-name invocation-directory) nil t nil
                               "-Q" "--batch" "-L" src "-L" (expand-file-name "widgetry" src)
                               "--eval" (prin1-to-string form))))
      (should (eq code 0))
      (string-trim (buffer-string)))))

(defconst neomoon-paths-test--form
  '(progn
     (require 'neomoon-paths)
     (require 'neomoon-host)
     (require 'claude-bus)
     (require 'claude-links)
     (princ (prin1-to-string
             (list neomoon-root neomoon-services-dir claude-bus-dir claude-links-file
                   (neomoon-root-file "context/tracker.org")))))
  "Loads modules whose paths hang off the root and prints them.")

(ert-deftest neomoon-paths-test-default-root ()
  (should (equal (neomoon-paths-test--eval nil neomoon-paths-test--form)
                 (prin1-to-string
                  (let ((r (expand-file-name "~/claude")))
                    (list r (concat r "/.services/") (concat r "/.services/bus/")
                          (concat r "/.services/tasks/links.jsonl")
                          (concat r "/context/tracker.org")))))))

(ert-deftest neomoon-paths-test-changed-root-moves-derived-paths ()
  (should (equal (neomoon-paths-test--eval "/srv/ws" neomoon-paths-test--form)
                 (prin1-to-string
                  (list "/srv/ws" "/srv/ws/.services/" "/srv/ws/.services/bus/"
                        "/srv/ws/.services/tasks/links.jsonl" "/srv/ws/context/tracker.org")))))


(ert-deftest neomoon-paths-test-launcher-checkout-else-mount ()
  "The launcher resolves to the _tools/homun checkout when present, else to the mount."
  (require 'neomoon-paths)
  (let* ((root (make-temp-file "root" t))
         (neomoon-root root)
         (co (expand-file-name "_tools/homun/" root))
         (process-environment (cons "NEOMOON_LAUNCHER=/mnt/l" process-environment)))
    (unwind-protect
        (progn
          (should (equal (neomoon-launcher-dir) "/mnt/l/"))
          (should (equal (neomoon-launcher-file "bin/x") "/mnt/l/bin/x"))
          (make-directory (concat co "bin") t)
          (write-region "" nil (concat co "bin/x"))
          (should (equal (neomoon-launcher-dir) co))
          (should (equal (neomoon-launcher-file "bin/x") (concat co "bin/x")))
          (should (equal (neomoon-launcher-file "bin/y") "/mnt/l/bin/y")))
      (delete-directory root t))))

(provide 'neomoon-paths-test)
;;; neomoon-paths-test.el ends here
