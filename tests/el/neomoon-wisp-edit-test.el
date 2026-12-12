;;; neomoon-wisp-edit-test.el --- ERT for live-edit wisps, marks and anchors -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)
(require 'neomoon-wisp)
(require 'neomoon-wisp-edit)
(require 'claude-follow)

(ert-deftest neomoon-wisp-edit-region-middle ()
  (should (equal (neomoon-wisp-edit-region "aaXbb" "aaYYbb") '(3 . 5))))

(ert-deftest neomoon-wisp-edit-region-append-and-delete ()
  (should (equal (neomoon-wisp-edit-region "abc" "abcd") '(4 . 5)))
  (should (equal (neomoon-wisp-edit-region "abcd" "abc") '(4 . 4)))
  (should (equal (neomoon-wisp-edit-region "aXa" "aa") '(2 . 2))))

(ert-deftest neomoon-wisp-edit-region-same ()
  (should-not (neomoon-wisp-edit-region "same" "same")))

(ert-deftest neomoon-wisp-edit-latest-edit-of-file ()
  (let ((rows '((:file "/a" :ts 5 :agent "x") (:file "/a" :ts 9 :agent "y")
                (:file "/b" :ts 99 :agent "z"))))
    (should (equal (plist-get (claude-follow--latest "/a" rows) :agent) "y"))
    (should-not (claude-follow--latest "/c" rows))))

(ert-deftest neomoon-wisp-edit-writer-id ()
  (should (equal (neomoon-wisp-edit-writer-id nil nil) neomoon-wisp--manager-id))
  (should (equal (neomoon-wisp-edit-writer-id '(:agent "main" :session "s") t) neomoon-wisp--manager-id))
  (should (equal (neomoon-wisp-edit-writer-id '(:agent "main" :session "s") nil) "s"))
  (should (equal (neomoon-wisp-edit-writer-id '(:agent "ab12" :session "s") t) "ab12")))

(ert-deftest neomoon-wisp-edit-flash-cleared-by-next-command ()
  (with-temp-buffer
    (insert "one\ntwo\nthree\n")
    (neomoon-wisp-edit--flash '(5 . 8))
    (should (= (length neomoon-wisp-edit--flash) 1))
    (should (memq #'neomoon-wisp-edit--unflash pre-command-hook))
    (should (= (point) (point-max)))
    (neomoon-wisp-edit--unflash)
    (should-not neomoon-wisp-edit--flash)
    (should-not (memq #'neomoon-wisp-edit--unflash pre-command-hook))))

(ert-deftest neomoon-wisp-edit-one-mark-per-wisp-and-buffer ()
  (let ((neomoon-wisp-edit--marks nil))
    (with-temp-buffer
      (insert "hello world")
      (neomoon-wisp-edit--mark "a" (current-buffer) 3 (float-time))
      (neomoon-wisp-edit--mark "a" (current-buffer) 6 (float-time))
      (neomoon-wisp-edit--mark "b" (current-buffer) 6 (float-time))
      (should (= (length neomoon-wisp-edit--marks) 2))
      (should (= (length (overlays-in (point-min) (point-max))) 2))
      (let ((s (overlay-get (cdr (assoc (cons "a" (current-buffer)) neomoon-wisp-edit--marks))
                            'before-string)))
        (should (equal (substring-no-properties s) "•"))
        (should (string-match-p "a left off here .* click to jump"
                                (funcall (get-text-property 0 'help-echo s) nil nil nil))))
      ;; arriving takes the mark away and says where it was
      (should (= (neomoon-wisp-edit--arrive "a" (current-buffer) 9) 6))
      (should (= (length neomoon-wisp-edit--marks) 1)))))

(ert-deftest neomoon-wisp-edit-leaving-leaves-mark ()
  (let ((neomoon-wisp-edit--marks nil) (neomoon-wisp-edit--spots nil))
    (with-temp-buffer
      (insert "hello world")
      (neomoon-wisp-edit--arrive "a" (current-buffer) 4)
      (neomoon-wisp-edit--leave "a")
      (should (assoc (cons "a" (current-buffer)) neomoon-wisp-edit--marks)))))

(ert-deftest neomoon-wisp-edit-out-of-view-agents-do-not-stack ()
  (let ((neomoon-wisp--agents (list (list "b") (list "a")))
        (neomoon-wisp--frame (selected-frame))
        (neomoon-wisp-edit--spots nil))
    (cl-letf (((symbol-function 'get-buffer-window) (lambda (&rest _) (selected-window)))
              ((symbol-function 'window-inside-pixel-edges) (lambda (&rest _) '(0 0 400 300)))
              ((symbol-function 'frame-live-p) (lambda (&rest _) t)))
      (let ((a (neomoon-wisp-edit-anchor "a")) (b (neomoon-wisp-edit-anchor "b")))
        (should a) (should b)
        (should-not (equal a b))))))

(ert-deftest neomoon-wisp-edit-no-board-falls-back-to-corner ()
  (let ((neomoon-wisp--agents nil) (neomoon-wisp-edit--spots nil))
    (cl-letf (((symbol-function 'get-buffer-window) (lambda (&rest _) nil))
              ((symbol-function 'neomoon-wisp--fallback) (lambda () '(9 . 9))))
      (should (equal (neomoon-wisp-edit-anchor "a") '(9 . 9))))))

;;; neomoon-wisp-edit-test.el ends here
