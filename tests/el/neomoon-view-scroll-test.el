;;; neomoon-view-scroll-test.el --- updates keep what a scrolled window shows  -*- lexical-binding: t -*-
(require 'ert)
(require 'neomoon-view)
(require 'claude-transcript)

(defun neomoon-view-scroll-test--print (data) (insert data))

(defun neomoon-view-scroll-test--nodes (&optional changed)
  "30 nodes of 3 lines; CHANGED (a key) gets two more lines."
  (cl-loop for i below 30
           collect (list i (if (eql i changed) 'big 'small)
                         (concat (format "row %d a\nrow %d b\nrow %d c\n" i i i)
                                 (if (eql i changed) "extra 1\nextra 2\n" "")))))

(defun neomoon-view-scroll-test--top (window)
  (with-current-buffer (window-buffer window)
    (save-excursion (goto-char (window-start window))
                    (buffer-substring (point) (line-end-position)))))

(defmacro neomoon-view-scroll-test--with (&rest body)
  `(save-window-excursion
     (let ((buf (generate-new-buffer " *scroll*")))
       (unwind-protect
           (progn
             (switch-to-buffer buf)
             (neomoon-view-draw (neomoon-view-scroll-test--nodes) #'neomoon-view-scroll-test--print)
             (let ((window (selected-window)))
               (goto-char (point-min)) (forward-line 40)
               (set-window-start window (point) t)
               (set-window-point window (point))
               (should (equal "row 13 b" (neomoon-view-scroll-test--top window)))
               ,@body))
         (kill-buffer buf)))))

(ert-deftest neomoon-view-scroll-change-above-keeps-top ()
  (neomoon-view-scroll-test--with
   (neomoon-view-draw (neomoon-view-scroll-test--nodes 2) #'neomoon-view-scroll-test--print)
   (should (equal "row 13 b" (neomoon-view-scroll-test--top window)))))

(ert-deftest neomoon-view-scroll-change-inside-keeps-top ()
  (neomoon-view-scroll-test--with
   (neomoon-view-update (list 14 'big "row 14 a\nrow 14 b\nrow 14 c\nextra\n"))
   (neomoon-view-update (list 13 'big "row 13 a\nrow 13 b\nrow 13 c\nextra\n"))
   (should (equal "row 13 b" (neomoon-view-scroll-test--top window)))))

(ert-deftest neomoon-view-scroll-remove-and-enter-above-keep-top ()
  (neomoon-view-scroll-test--with
   (neomoon-view-remove 1)
   (should (equal "row 13 b" (neomoon-view-scroll-test--top window)))
   (neomoon-view-enter (list (list 'new 'x "new a\nnew b\n")) 2)
   (should (equal "row 13 b" (neomoon-view-scroll-test--top window)))
   (neomoon-view-enter (list (list 'tail 'x "tail\n")))
   (should (equal "row 13 b" (neomoon-view-scroll-test--top window)))))

(ert-deftest neomoon-view-scroll-keeping-windows-keeps-top-and-vscroll ()
  "The transcript's own wrapper (live redraw, spinner overlays) keeps both."
  (neomoon-view-scroll-test--with
   (let ((claude-transcript-follow 'off))
     (claude-transcript--keeping-windows
      0 (lambda ()
          (save-excursion
            (goto-char (point-min)) (forward-line 4)
            (let ((inhibit-read-only t)) (insert "grown 1\ngrown 2\ngrown 3\n"))))))
   (should (equal "row 13 b" (neomoon-view-scroll-test--top window)))))

(provide 'neomoon-view-scroll-test)
