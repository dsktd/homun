;;; neomoon-frame-restore-test.el --- ERT: when saved frames are reopened -*- lexical-binding: t -*-

(require 'ert)
(require 'neomoon-frame-restore)

(defconst frame-restore-test--specs '(((width . 800) (height . 600) (selected . t))))

(ert-deftest neomoon-frame-restore-test-restart-reopens ()
  (should (equal (neomoon-frame-restore--decide (cons 1000.0 frame-restore-test--specs) 1030.0 nil)
                 frame-restore-test--specs)))

(ert-deftest neomoon-frame-restore-test-quit-marker-suppresses ()
  (should-not (neomoon-frame-restore--decide (cons 1000.0 frame-restore-test--specs) 1030.0 t)))

(ert-deftest neomoon-frame-restore-test-old-or-missing-state ()
  (should-not (neomoon-frame-restore--decide (cons 1000.0 frame-restore-test--specs) 1061.0 nil))
  (should-not (neomoon-frame-restore--decide nil 1000.0 nil)))

(ert-deftest neomoon-frame-restore-test-save-writes-quit-marker-on-quit ()
  (let* ((neomoon-frame-restore-dir (make-temp-file "frames" t))
         (neomoon-frame-restore--quit t))
    (neomoon-frame-restore-save)
    (should (file-exists-p (expand-file-name "frames-quit" neomoon-frame-restore-dir)))
    (should-not (file-exists-p (expand-file-name "frames.eld" neomoon-frame-restore-dir)))))

(ert-deftest neomoon-frame-restore-test-restore-consumes-state ()
  (let ((neomoon-frame-restore-dir (make-temp-file "frames" t)))
    (with-temp-file (expand-file-name "frames.eld" neomoon-frame-restore-dir)
      (prin1 (cons (- (float-time) 100) frame-restore-test--specs) (current-buffer)))
    (neomoon-frame-restore)
    (should-not (file-exists-p (expand-file-name "frames.eld" neomoon-frame-restore-dir)))))

(ert-deftest neomoon-frame-restore-test-names-client-gui-frame ()
  (let (params)
    (cl-letf (((symbol-function 'display-graphic-p) (lambda (&optional _) t))
              ((symbol-function 'modify-frame-parameters) (lambda (_f p) (setq params p))))
      (neomoon-frame-restore--name-client-frame)
      (should (equal (alist-get 'name params) neomoon-frame-restore-title))
      (should (equal (alist-get 'title params) neomoon-frame-restore-title)))))

(ert-deftest neomoon-frame-restore-test-leaves-named-and-tty-frames ()
  (let (called)
    (cl-letf (((symbol-function 'modify-frame-parameters) (lambda (&rest _) (setq called t))))
      (cl-letf (((symbol-function 'display-graphic-p) (lambda (&optional _) nil)))
        (neomoon-frame-restore--name-client-frame))
      (cl-letf (((symbol-function 'display-graphic-p) (lambda (&optional _) t))
                ((symbol-function 'frame-parameter) (lambda (&rest _) "mine")))
        (neomoon-frame-restore--name-client-frame))
      (should-not called))))

;;; neomoon-frame-restore-test.el ends here
