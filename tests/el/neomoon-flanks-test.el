;;; neomoon-flanks-test.el --- ERT for the flanked layout lab -*- lexical-binding: t -*-

(require 'ert)
(require 'neomoon-layout)
(load (expand-file-name "container/experiments/flanks/neomoon-flanks.el"
                        (locate-dominating-file (or load-file-name default-directory) "container"))
      nil t)

(defmacro neomoon-flanks-test--wide (&rest body)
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

(ert-deftest neomoon-flanks-board-left-stage-right ()
  (neomoon-flanks-test--wide
   (neomoon-layout-flanks-mode 1)
   (let ((board (neomoon-layout-window 'board)) (stage (neomoon-layout-window 'stage)))
     (should (equal `((left . ,board) (right . ,stage)) (neomoon-flanks--windows)))
     (should (< (window-left-column board)
                (window-left-column (neomoon-layout-window 'transcript))
                (window-left-column stage)))
     (should (= (window-left-column (neomoon-layout-window 'transcript))
                (window-left-column (neomoon-layout-window 'compose)))))))

(ert-deftest neomoon-flanks-survive-delete-other-windows ()
  (neomoon-flanks-test--wide
   (neomoon-layout-flanks-mode 1)
   (let ((board (neomoon-layout-window 'board)) (stage (neomoon-layout-window 'stage)))
     (select-window (neomoon-layout-window 'transcript))
     (delete-other-windows)
     (should (window-live-p board))
     (should (window-live-p stage))
     (should (eq board (neomoon-layout-window 'board))))))

(ert-deftest neomoon-flanks-off-restores-the-previous-layout ()
  (neomoon-flanks-test--wide
   (let ((before (neomoon-layout-map)))
     (neomoon-layout-flanks-mode 1)
     (should (neomoon-flanks-active-p))
     (neomoon-layout-flanks-mode -1)
     (should-not (neomoon-flanks-active-p))
     (should (equal before (neomoon-layout-map)))
     (should (eq #'neomoon-layout--flanks neomoon-layout-flank-function)))))

(ert-deftest neomoon-flanks-off-by-default ()
  (neomoon-flanks-test--wide
   (should-not neomoon-layout-flanks-mode)
   (should-not (neomoon-flanks-active-p))
   (should (eq #'neomoon-layout--flanks neomoon-layout-flank-function))))

(ert-deftest neomoon-flanks-use-routing-not-advice ()
  (neomoon-flanks-test--wide
   (neomoon-layout-flanks-mode 1)
   (dolist (fn '(neomoon-layout--build-wide neomoon-layout--use-saved neomoon-layout--persist
                 neomoon-layout--ensure-dock neomoon-layout--rescale))
     (should-not (advice--p (symbol-function fn))))
   ;; the rules route by the preset: the board buffer goes to the left flank
   (let ((window (display-buffer (get-buffer-create "*claude-board*"))))
     (should (eq (neomoon-layout-window 'board) window))
     (should (= 0 (window-left-column window))))))

;;; The fold

(defun neomoon-flanks-test--node (key text)
  (insert (propertize text 'neomoon-view-key key)))

(ert-deftest neomoon-flanks-fold-one-line-per-run ()
  (with-temp-buffer
    (neomoon-flanks-test--node '(text "a") "hello\n")
    (neomoon-flanks-test--node '(tool "1") "Read x\n")
    (neomoon-flanks-test--node '(thinking "t") "hm\n")
    (neomoon-flanks-test--node '(tool "2") "Bash y\n")
    (neomoon-flanks-test--node '(text "b") "done\n")
    (neomoon-flanks-test--node '(tool "3") "Edit z\n")
    (let ((neomoon-layout-flanks-mode t) (neomoon-layout-flanks-fold-tools t))
      (neomoon-flanks-fold--draw (current-buffer))
      ;; thinking does not split the run; the trailing tool has no message after it
      (let ((os (overlays-in (point-min) (point-max))))
        (should (= 1 (length os)))
        (should (string-match-p "⚙ 2 tools ▸" (overlay-get (car os) 'display))))
      ;; the switch off: nothing folded
      (let ((neomoon-layout-flanks-fold-tools nil))
        (neomoon-flanks-fold--draw (current-buffer))
        (should-not (overlays-in (point-min) (point-max)))))))

(ert-deftest neomoon-flanks-fold-trailing-run-stays-open ()
  (with-temp-buffer
    (neomoon-flanks-test--node '(prompt "p") "go\n")
    (neomoon-flanks-test--node '(tool "1") "Read x\n")
    (neomoon-flanks-test--node '(tool "2") "Bash y\n")
    (let ((neomoon-layout-flanks-mode t) (neomoon-layout-flanks-fold-tools t))
      (neomoon-flanks-fold--draw (current-buffer))
      (should-not (overlays-in (point-min) (point-max))))))

(ert-deftest neomoon-flanks-fold-tab-unfolds-the-run ()
  "A folded run hides its rows, so TAB or a click on it must unfold it."
  (with-temp-buffer
    (neomoon-flanks-test--node '(tool "1") "Read x\n")
    (neomoon-flanks-test--node '(tool "2") "Bash y\n")
    (neomoon-flanks-test--node '(text "b") "done\n")
    (let ((neomoon-layout-flanks-mode t) (neomoon-layout-flanks-fold-tools t))
      (neomoon-flanks-fold--draw (current-buffer))
      (should (= 1 (length (overlays-in (point-min) (point-max)))))
      (should (eq #'neomoon-flanks-fold-open (lookup-key neomoon-flanks-fold-map (kbd "TAB"))))
      (should (eq #'neomoon-flanks-fold-open (lookup-key neomoon-flanks-fold-map [mouse-1])))
      (goto-char (point-min))
      (neomoon-flanks-fold-open)
      (should-not (overlays-in (point-min) (point-max)))
      ;; a redraw keeps the run open
      (neomoon-flanks-fold--draw (current-buffer))
      (should-not (overlays-in (point-min) (point-max))))))

(ert-deftest neomoon-flanks-fold-off-by-default ()
  (should-not (default-value 'neomoon-layout-flanks-fold-tools)))

(provide 'neomoon-flanks-test)
;;; neomoon-flanks-test.el ends here
