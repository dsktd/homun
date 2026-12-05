;;; neomoon-md-view-test.el --- ERT for the Markdown reading view -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -l tests/el/neomoon-md-view-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'claude-transcript)
(require 'claude-transcript-open)
(require 'neomoon-md-view)
(require 'neomoon-app-md-view)

(defconst neomoon-md-view-test--text
  "# Title\n\nSome **bold** and a [link](https://example.org).\n\n| a | bb |\n|---|---|\n| 1 | 2 |\n\n```elisp\n(+ 1 2)\n```\n\nlast\n")

(defmacro neomoon-md-view-test--in-root (&rest body)
  "Run BODY with FILE, a Markdown file under `neomoon-root'."
  (declare (indent 0))
  `(let* ((neomoon-root (file-truename (make-temp-file "mdview" t)))
          (file (expand-file-name "plan.md" neomoon-root)))
     (write-region neomoon-md-view-test--text nil file)
     (unwind-protect (save-window-excursion ,@body)
       (when-let* ((b (get-file-buffer file)))
         (kill-buffer b))
       (delete-directory neomoon-root t))))

(ert-deftest neomoon-md-view-pill-opens-the-view ()
  (neomoon-md-view-test--in-root
    (let ((view (neomoon-md-view-buffer (claude-transcript-open-path file t))))
      (with-current-buffer view
        (should (derived-mode-p 'neomoon-md-view-mode))
        (should buffer-read-only)
        (should (string-prefix-p "*view: plan.md" (buffer-name)))
        ;; heading face on the # line
        (goto-char (point-min))
        (should (memq 'markdown-header-face
                      (ensure-list (get-text-property (point) 'face))))
        ;; the web link is clickable
        (re-search-forward "link")
        (should (get-text-property (1- (point)) 'claude-transcript-url))
        ;; the table is drawn aligned over its source
        (re-search-forward "^| a")
        (should (get-text-property (match-beginning 0) 'display))))))

(ert-deftest neomoon-md-view-edit-toggle ()
  (neomoon-md-view-test--in-root
    (let* ((view (neomoon-md-view-buffer (claude-transcript-open-path file nil)))
           (window (get-buffer-window view)))
      (with-current-buffer view (neomoon-md-view-edit))
      (should (equal file (buffer-file-name (window-buffer window))))
      (with-current-buffer (window-buffer window) (neomoon-md-view-show))
      (should (eq view (window-buffer window))))))

(ert-deftest neomoon-md-view-revert-keeps-point ()
  (neomoon-md-view-test--in-root
    (let ((view (neomoon-md-view-buffer (claude-transcript-open-path file t))))
      (with-current-buffer view
        (goto-char (point-min))
        (re-search-forward "^last")
        (let ((line (line-number-at-pos)))
          (with-current-buffer (get-file-buffer file)
            (revert-buffer t t t))
          (should (= line (line-number-at-pos)))
          (should (equal "last" (buffer-substring (line-beginning-position)
                                                  (line-end-position)))))))))

(ert-deftest neomoon-md-view-table-fits-the-window ()
  (let* ((neomoon-root (file-truename (make-temp-file "mdview" t)))
         (file (expand-file-name "wide.md" neomoon-root)))
    (write-region (concat "| name | note |\n|---|---|\n| a | "
                          (make-string 150 ?x) " |\n")
                  nil file)
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (let ((view (neomoon-md-view-buffer (find-file-noselect file))))
            (switch-to-buffer view)
            (with-current-buffer view
              (neomoon-md-view--resized)
              (let ((width (window-body-width)))
                (goto-char (point-min))
                (re-search-forward "^| name")
                (dolist (line (split-string (get-text-property (match-beginning 0) 'display) "\n"))
                  (should (<= (string-width line) width)))))))
      (when-let* ((b (get-file-buffer file))) (kill-buffer b))
      (delete-directory neomoon-root t))))

(ert-deftest neomoon-md-view-other-files-untouched ()
  (let ((buffer (generate-new-buffer "x")))
    (unwind-protect (should (eq buffer (neomoon-md-view-buffer buffer)))
      (kill-buffer buffer))))
