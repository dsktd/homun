;;; homun-flanks-test.el --- ERT for the flanked layout lab -*- lexical-binding: t -*-

(require 'ert)
(require 'neomoon-layout)
(load (expand-file-name "container/experiments/flanks/homun-flanks.el"
                        (locate-dominating-file (or load-file-name default-directory) "container"))
      nil t)

(defmacro homun-flanks-test--wide (&rest body)
  "Run BODY in a built wide layout, nothing filled, the window setup restored after."
  `(let ((neomoon-layout-lock t) (neomoon-layout--force-shape 'wide)
         (neomoon-layout-compose-lines 2) (neomoon-layout-flanks-mode nil)
         (config (current-window-configuration)))
     (unwind-protect
         (cl-letf (((symbol-function 'neomoon-layout--fill) #'ignore)
                   ((symbol-function 'neomoon-layout--save) #'ignore))
           (delete-other-windows)
           (neomoon-layout-apply t)
           ,@body)
       (when neomoon-layout-flanks-mode (neomoon-layout-flanks-mode -1))
       (let ((ignore-window-parameters t)) (delete-other-windows))
       (set-window-configuration config))))

(ert-deftest homun-flanks-board-left-stage-right ()
  (homun-flanks-test--wide
   (neomoon-layout-flanks-mode 1)
   (let ((board (neomoon-layout-window 'board)) (stage (neomoon-layout-window 'stage)))
     (should (eq 'left (window-parameter board 'window-side)))
     (should (eq 'right (window-parameter stage 'window-side)))
     (should (= 0 (window-parameter board 'window-slot)))
     (should (= 1 (window-parameter stage 'window-slot)))
     (should (< (window-left-column board)
                (window-left-column (neomoon-layout-window 'transcript))
                (window-left-column stage)))
     (should (= (window-left-column (neomoon-layout-window 'transcript))
                (window-left-column (neomoon-layout-window 'compose)))))))

(ert-deftest homun-flanks-survive-delete-other-windows ()
  (homun-flanks-test--wide
   (neomoon-layout-flanks-mode 1)
   (let ((board (neomoon-layout-window 'board)) (stage (neomoon-layout-window 'stage)))
     (select-window (neomoon-layout-window 'transcript))
     (delete-other-windows)
     (should (window-live-p board))
     (should (window-live-p stage))
     (should (eq board (neomoon-layout-window 'board))))))

(ert-deftest homun-flanks-off-restores-the-previous-layout ()
  (homun-flanks-test--wide
   (let ((before (neomoon-layout-map)))
     (neomoon-layout-flanks-mode 1)
     (should (homun-flanks-active-p))
     (neomoon-layout-flanks-mode -1)
     (should-not (homun-flanks-active-p))
     (should (equal before (neomoon-layout-map)))
     (should (eq 'left (window-parameter (neomoon-layout-window 'board) 'window-side)))
     (should (eq #'neomoon-layout--right-column neomoon-layout-side-function)))))

(ert-deftest homun-flanks-off-by-default ()
  (homun-flanks-test--wide
   (should-not neomoon-layout-flanks-mode)
   (should-not (homun-flanks-active-p))
   (should (eq #'neomoon-layout--right-column neomoon-layout-side-function))
   (should (eq 'left (window-parameter (neomoon-layout-window 'board) 'window-side)))))

(ert-deftest homun-flanks-use-routing-not-advice ()
  (homun-flanks-test--wide
   (neomoon-layout-flanks-mode 1)
   (dolist (fn '(neomoon-layout--build-wide neomoon-layout--use-saved neomoon-layout--persist
                 neomoon-layout--ensure-dock neomoon-layout--rescale))
     (should-not (advice--p (symbol-function fn))))
   ;; the rules route by the preset: the board buffer goes to the left flank
   (let ((window (display-buffer (get-buffer-create "*claude-board*"))))
     (should (eq (neomoon-layout-window 'board) window))
     (should (eq 'left (window-parameter window 'window-side))))))

;;; The fold

(defun homun-flanks-test--node (key text)
  (insert (propertize text 'neomoon-view-key key)))

(ert-deftest homun-flanks-fold-one-line-per-run ()
  (with-temp-buffer
    (homun-flanks-test--node '(text "a") "hello\n")
    (homun-flanks-test--node '(tool "1") "Read x\n")
    (homun-flanks-test--node '(thinking "t") "hm\n")
    (homun-flanks-test--node '(tool "2") "Bash y\n")
    (homun-flanks-test--node '(text "b") "done\n")
    (homun-flanks-test--node '(tool "3") "Edit z\n")
    (let ((neomoon-layout-flanks-mode t) (neomoon-layout-flanks-fold-tools t))
      (homun-flanks-fold--draw (current-buffer))
      ;; thinking does not split the run; the trailing tool has no message after it
      (let ((os (overlays-in (point-min) (point-max))))
        (should (= 1 (length os)))
        (should (string-match-p "⚙ 2 tools ▸" (overlay-get (car os) 'display))))
      ;; the switch off: nothing folded
      (let ((neomoon-layout-flanks-fold-tools nil))
        (homun-flanks-fold--draw (current-buffer))
        (should-not (overlays-in (point-min) (point-max)))))))

(ert-deftest homun-flanks-fold-trailing-run-stays-open ()
  (with-temp-buffer
    (homun-flanks-test--node '(prompt "p") "go\n")
    (homun-flanks-test--node '(tool "1") "Read x\n")
    (homun-flanks-test--node '(tool "2") "Bash y\n")
    (let ((neomoon-layout-flanks-mode t) (neomoon-layout-flanks-fold-tools t))
      (homun-flanks-fold--draw (current-buffer))
      (should-not (overlays-in (point-min) (point-max))))))

(ert-deftest homun-flanks-fold-tab-unfolds-the-run ()
  "A folded run hides its rows, so TAB or a click on it must unfold it."
  (with-temp-buffer
    (homun-flanks-test--node '(tool "1") "Read x\n")
    (homun-flanks-test--node '(tool "2") "Bash y\n")
    (homun-flanks-test--node '(text "b") "done\n")
    (let ((neomoon-layout-flanks-mode t) (neomoon-layout-flanks-fold-tools t))
      (homun-flanks-fold--draw (current-buffer))
      (should (= 1 (length (overlays-in (point-min) (point-max)))))
      (should (eq #'homun-flanks-fold-open (lookup-key homun-flanks-fold-map (kbd "TAB"))))
      (should (eq #'homun-flanks-fold-open (lookup-key homun-flanks-fold-map [mouse-1])))
      (goto-char (point-min))
      (homun-flanks-fold-open)
      (should-not (overlays-in (point-min) (point-max)))
      ;; a redraw keeps the run open
      (homun-flanks-fold--draw (current-buffer))
      (should-not (overlays-in (point-min) (point-max))))))

(ert-deftest homun-flanks-fold-off-by-default ()
  (should-not (default-value 'neomoon-layout-flanks-fold-tools)))

(provide 'homun-flanks-test)
;;; homun-flanks-test.el ends here
