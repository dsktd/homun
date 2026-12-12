;;; neomoon-yours-test.el --- ERT for the Yours view -*- lexical-binding: t -*-

(require 'ert)
(require 'neomoon-yours)
(require 'neomoon-picker)
(require 'org)

(defmacro neomoon-yours-test--with (&rest body)
  "Run BODY with a temp queues file, the app's hooks on, in a wide layout."
  (declare (indent 0))
  `(let* ((dir (make-temp-file "queues" t))
          (neomoon-yours-file (expand-file-name "queues.org" dir))
          (neomoon-apps--table (cons '(yours :hooks ((picker-views . neomoon-yours-picker-entry)))
                                     neomoon-apps--table))
          (neomoon-layout-lock t) (neomoon-layout-narrow-width 1)
          (neomoon-layout-orientation 'wide) (neomoon-layout-compose-lines 4)
          (config (current-window-configuration)))
     (with-temp-file neomoon-yours-file
       (insert "* homun\n** MERGE one\n   body one\n*** deep\n* other\n** TEST two\n"))
     (unwind-protect
         (progn (set-frame-size (selected-frame) 160 50) ,@body)
       (when-let* ((b (find-buffer-visiting neomoon-yours-file))) (kill-buffer b))
       (let ((ignore-window-parameters t) (neomoon-layout-lock nil))
         (neomoon-layout-lock-apply)
         (set-window-configuration config))
       (delete-directory dir t))))

(ert-deftest neomoon-yours-buffer-is-org-read-only-reverting-and-folded ()
  (neomoon-yours-test--with
    (with-current-buffer (neomoon-yours-buffer)
      (should (derived-mode-p 'org-mode))
      (should view-mode)
      (should buffer-read-only)
      (should auto-revert-mode)
      (goto-char (point-min))
      (search-forward "** MERGE one")
      (should-not (invisible-p (match-beginning 0)))
      (search-forward "body one")
      (should (invisible-p (match-beginning 0))))))

(ert-deftest neomoon-yours-q-is-harmless ()
  (neomoon-yours-test--with
    (with-current-buffer (neomoon-yours-buffer)
      (should (eq 'ignore (lookup-key neomoon-yours-mode-map "q")))
      (should neomoon-yours-mode))))

(ert-deftest neomoon-yours-is-a-picker-view ()
  (neomoon-yours-test--with
    (let ((entry (assoc "Yours" (neomoon-picker--entries))))
      (should entry)
      (should (neomoon-yours--p (funcall (nth 2 entry)))))))

(ert-deftest neomoon-yours-no-file-no-area ()
  (neomoon-yours-test--with
    (delete-file neomoon-yours-file)
    (neomoon-layout--build)
    (should-not (neomoon-layout-areas))))

(defmacro neomoon-yours-test--sent (&rest body)
  "Run BODY collecting the widget messages into `sent'."
  (declare (indent 0))
  `(let (sent)
     (cl-letf (((symbol-function 'claude-transcript--widget-send)
                (lambda (text &rest _) (push text sent))))
       ,@body)))

(defun neomoon-yours-test--visit (title)
  (goto-char (point-min))
  (search-forward title)
  (beginning-of-line))

(defun neomoon-yours-test--asking-p ()
  (cl-some (lambda (o) (overlay-get o 'neomoon-yours)) (overlays-in (point-min) (point-max))))

(ert-deftest neomoon-yours-tab-toggles-an-entry-with-a-body ()
  (neomoon-yours-test--with
    (neomoon-yours-test--sent
      (with-current-buffer (neomoon-yours-buffer)
        (neomoon-yours-test--visit "** MERGE one")
        (neomoon-yours-toggle)
        (should-not (invisible-p (save-excursion (search-forward "body one") (match-beginning 0))))
        (neomoon-yours-toggle)
        (should (invisible-p (save-excursion (search-forward "body one") (match-beginning 0))))
        (should-not sent)
        (should (eq 'neomoon-yours-toggle (lookup-key neomoon-yours-mode-map (kbd "TAB"))))))))

(ert-deftest neomoon-yours-tab-on-an-empty-entry-sends-nothing ()
  (neomoon-yours-test--with
    (neomoon-yours-test--sent
      (with-current-buffer (neomoon-yours-buffer)
        (neomoon-yours-test--visit "** TEST two")
        (neomoon-yours-toggle)
        (should-not sent)
        (should-not (neomoon-yours-test--asking-p))))))

(ert-deftest neomoon-yours-open-entries-reopen-after-a-revert ()
  (neomoon-yours-test--with
    (neomoon-yours-test--sent
      (with-current-buffer (neomoon-yours-buffer)
        (neomoon-yours-test--visit "** MERGE one")
        (neomoon-yours-toggle)
        (neomoon-yours--tidy)
        (should-not (invisible-p (save-excursion (search-forward "body one") (match-beginning 0))))))))

(ert-deftest neomoon-yours-s-and-the-link-ask-the-manager-to-start-a-test ()
  (with-temp-buffer
    (insert "#+todo: MERGE TEST | DONE\n* homun\n** TEST two\n   [[queuetest:][▶ Start test]]\n** MERGE one\n")
    (org-mode)
    (let (sent)
      (cl-letf (((symbol-function 'claude-transcript--widget-send)
                 (lambda (text done &rest _) (push text sent) (funcall done))))
        (should (eq 'neomoon-yours-test-at-point (lookup-key neomoon-yours-mode-map "s")))
        (goto-char (point-min))
        (search-forward "Start test")
        (org-open-at-point)
        (should (equal sent '("[queues/test homun/two]")))
        (search-forward "MERGE one")
        (should-error (neomoon-yours-test-at-point) :type 'user-error)
        (search-backward "TEST two")
        (neomoon-yours-test-at-point)
        (should (equal sent '("[queues/test homun/two]" "[queues/test homun/two]")))))))

(ert-deftest neomoon-yours-mode-comes-on-however-the-file-is-visited ()
  (neomoon-yours-test--with
    (with-current-buffer (find-file-noselect neomoon-yours-file)
      (should neomoon-yours-mode)
      (kill-all-local-variables)
      (should-not neomoon-yours-mode)
      (org-mode)
      (should neomoon-yours-mode)
      (should (eq 'neomoon-yours-done (lookup-key neomoon-yours-mode-map "d"))))
    (with-temp-buffer
      (org-mode)
      (should-not neomoon-yours-mode))))

(provide 'neomoon-yours-test)
;;; neomoon-yours-test.el ends here
