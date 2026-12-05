;;; nm-region-test.el --- shapes as data, pins, the one update function -*- lexical-binding: t -*-

(require 'ert)
(require 'nm-region)

(nm-defview nm-region-test-view
  :reads '(("r"))
  :nodes (lambda (arg) (list (cons 'k (format "%s:%s" arg (nm-get "r" 'v)))))
  :draw (lambda (d _) (concat d "\n"))
  :args (lambda () '("one" "two")))

(defmacro nm-region-test--with (&rest body)
  "Run BODY with a fresh replica and the frame to itself."
  `(let ((nm-state--docs (make-hash-table :test #'equal)) (nm-state--dirty nil)
         (nm-state--subs nil) (nm-view--live nil) (nm-region--defaults nil))
     (nm-state-load "r" '((v . "x")))
     (save-window-excursion
       (unwind-protect (progn (nm-region-apply 'wide) ,@body)
         (delete-other-windows)
         (mapc #'kill-buffer (seq-filter (lambda (b) (string-prefix-p "*nm:" (buffer-name b)))
                                         (buffer-list)))))))

(ert-deftest nm-region-wide-lays-out-its-four-regions ()
  (nm-region-test--with
   (should (equal (nm-region--leaves (alist-get 'wide nm-region--shapes))
                  '(work main foot stage)))
   (dolist (r '(work main foot stage)) (should (window-live-p (nm-region-window r))))
   (should (= 4 (length (window-list nil 'no-minibuf))))
   (let ((main (nm-region-window 'main)) (work (nm-region-window 'work)))
     (should (= (window-total-width work) 28))
     (should (>= (window-total-width main) (window-total-width work)))
     (should (= (window-total-width (nm-region-window 'stage)) 24))
     (should (< (nth 1 (window-edges main)) (nth 1 (window-edges (nm-region-window 'foot))))))))

(ert-deftest nm-region-shows-the-default-and-then-the-pin ()
  (nm-region-test--with
   (nm-region-default 'main (lambda () (get-buffer-create "*nm:default*")))
   (nm-region-update)
   (should (equal (buffer-name (window-buffer (nm-region-window 'main))) "*nm:default*"))
   (nm-region-pin 'main 'nm-region-test-view "two")
   (should (equal (buffer-name (window-buffer (nm-region-window 'main)))
                  "*nm:nm-region-test-view two*"))
   (should (equal (nm-get "ui/regions" 'main) "nm-region-test-view two"))
   (should (equal (with-current-buffer (window-buffer (nm-region-window 'main))
                    (substring-no-properties (buffer-string)))
                  "two:x\n"))
   (nm-region-pin 'main nil)
   (should (equal (buffer-name (window-buffer (nm-region-window 'main))) "*nm:default*"))))

(ert-deftest nm-region-update-is-the-only-way-windows-change ()
  (nm-region-test--with
   (let ((main (nm-region-window 'main)))
     (delete-window (nm-region-window 'stage))
     (nm-region-update)
     (should (window-live-p (nm-region-window 'stage)))
     (should (= 4 (length (window-list nil 'no-minibuf))))
     (should-not (eq main (nm-region-window 'main))))))

(ert-deftest nm-region-picker-pins-the-chosen-view-to-the-selected-region ()
  (nm-region-test--with
   (select-window (nm-region-window 'stage))
   (cl-letf (((symbol-function 'completing-read)
              (lambda (_p choices &rest _)
                (should (member "nm-region-test-view one" choices))
                "nm-region-test-view one")))
     (nm-region-pick))
   (should (equal (nm-get "ui/regions" 'stage) "nm-region-test-view one"))
   (select-window (nm-region-window 'work))
   (nm-region-pin 'work nil)
   (should-not (nm-get "ui/regions" 'work))))

(ert-deftest nm-region-the-frame-size-picks-the-shape ()
  (should (eq (nm-region-shape-for 60 50) 'narrow))
  (should (eq (nm-region-shape-for 100 60) 'tall))
  (should (eq (nm-region-shape-for 120 70) 'tall))
  (should (eq (nm-region-shape-for 200 60) 'wide)))

(ert-deftest nm-region-tall-stacks-its-regions-and-narrow-drops-the-stage ()
  (nm-region-test--with
   (nm-region-apply 'tall)
   (should (equal (nm-region--leaves (alist-get 'tall nm-region--shapes)) '(work main foot stage)))
   (let ((ys (mapcar (lambda (r) (nth 1 (window-edges (nm-region-window r)))) '(work main foot stage))))
     (should (equal ys (sort (copy-sequence ys) #'<)))
     (should (= (length ys) (length (delete-dups (copy-sequence ys))))))
   (nm-region-apply 'narrow)
   (should (= 2 (length (window-list nil 'no-minibuf))))
   (should-not (nm-region-window 'stage))
   (nm-region-update)
   (should (= 2 (length (window-list nil 'no-minibuf))))))

(ert-deftest nm-region-narrow-shows-its-regions-as-tabs-of-one-window ()
  (nm-region-test--with
   (dolist (r '(main work inbox))
     (nm-region-default r (lambda () (get-buffer-create (format "*nm:%s*" r)))))
   (nm-region-apply 'narrow)
   (should (equal (nm-get "ui/shape" 'name) 'narrow))
   (let ((win (nm-region-window 'main)))
     (should (equal (buffer-name (window-buffer win)) "*nm:main*"))
     (should-not (nm-region-window 'work))
     ;; the tab line is the window's, so the buffer has none in another shape
     (should (window-parameter win 'tab-line-format))
     (should-not (window-parameter (nm-region-window 'foot) 'tab-line-format))
     (with-selected-window win
       (should (string-match-p "Talk.*Work.*Inbox.*Settings" (nm-region--tabs '(main work inbox settings)))))
     (should (nm-region-show 'work))
     (should (eq win (nm-region-window 'work)))
     (should (equal (buffer-name (window-buffer win)) "*nm:work*"))
     (nm-region-next)
     (should (equal (buffer-name (window-buffer win)) "*nm:inbox*"))
     (nm-region-next)
     (nm-region-next)
     (should (eq win (nm-region-window 'main)))
     ;; a region the shape does not have is not shown; the caller opens a window
     (should-not (nm-region-show 'stage)))
   (nm-region-apply 'wide)
   (should-not (window-parameter (nm-region-window 'main) 'tab-line-format))
   (should-not (nm-region-show 'inbox))))

(ert-deftest nm-region-the-strip-is-beside-the-tabs-or-in-the-mode-line ()
  (nm-region-test--with
   (let ((nm-region-strip-functions (list (lambda () " 2 for you ") #'ignore))
         (global-mode-string nil))
     (should (equal (nm-region-strip) " 2 for you "))
     (should (equal (nm-region-strip t) ""))
     (nm-region-apply 'narrow)
     (should (equal (nm-region-strip) ""))
     (with-selected-window (nm-region-window 'main)
       (should (string-match-p "Settings .* 2 for you" (nm-region--tabs '(main settings)))))
     (let ((hit nil))
       (funcall (lookup-key (get-text-property 1 'keymap (nm-region-tap " x " (lambda () (setq hit t))))
                            [tab-line mouse-1]))
       (should hit)))))

(provide 'nm-region-test)
;;; nm-region-test.el ends here
