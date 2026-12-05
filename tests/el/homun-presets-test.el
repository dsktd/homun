;;; homun-presets-test.el --- ERT for the presets lab -*- lexical-binding: t -*-

(require 'ert)
(require 'neomoon-layout)
(load (expand-file-name "container/experiments/ws-tabs/homun-presets.el"
                        (locate-dominating-file (or load-file-name default-directory) "container"))
      nil t)

(defmacro homun-presets-test--wide (&rest body)
  "Run BODY in a built wide layout, nothing filled, the windows restored after."
  `(let* ((neomoon-layout-lock t) (neomoon-layout--force-shape 'wide)
          (neomoon-layout-compose-lines 2) (neomoon-layout-flanks-mode nil)
          (homun-presets-mode nil) (homun-presets--saved nil) (homun-presets--states nil)
          (homun-presets--current nil) (tab-bar-mode nil) (tab-bar-format tab-bar-format)
          (homun-presets-file (make-temp-file "presets" nil ".eld"))
          (config (current-window-configuration)))
     (unwind-protect
         (cl-letf (((symbol-function 'neomoon-layout--fill) #'ignore)
                   ((symbol-function 'neomoon-layout--save) #'ignore)
                   ((symbol-function 'homun-presets--fill-work) #'ignore))
           (delete-other-windows)
           (neomoon-layout-apply t)
           ,@body)
       (when homun-presets-mode (homun-presets-mode -1))
       (when neomoon-layout-flanks-mode (neomoon-layout-flanks-mode -1))
       (delete-file homun-presets-file)
       (let ((ignore-window-parameters t)) (delete-other-windows))
       (set-window-configuration config))))

(ert-deftest homun-presets-build-with-dock ()
  (homun-presets-test--wide
   (homun-presets-mode 1)
   (should (equal '("Talk" "Work") (homun-presets-names)))
   (should (equal "Talk" homun-presets--current))
   (should (eq 'left (window-parameter (neomoon-layout-window 'board) 'window-side)))
   (should (neomoon-layout-window 'dock))
   (homun-preset-switch "Work")
   (should (equal "Work" homun-presets--current))
   (should (neomoon-layout-window 'dock))
   (should (neomoon-layout-window 'board))))

(ert-deftest homun-presets-switch-restores-window-state ()
  (homun-presets-test--wide
   (homun-presets-mode 1)
   (let ((talk (neomoon-layout-map)))
     (homun-preset-switch "Work")
     ;; change Work: widen the left flank
     (should (neomoon-layout-window 'dock))
     (window-resize (neomoon-layout-window 'board) 6 t)
     (let ((work (neomoon-layout-map)))
       (should-not (equal talk work))
       (homun-preset-switch "Talk")
       (should (equal talk (neomoon-layout-map)))
       (homun-preset-switch "Work")
       (should (equal work (neomoon-layout-map)))))))

(ert-deftest homun-presets-save-persists-and-round-trips ()
  (homun-presets-test--wide
   (homun-presets-mode 1)
   (homun-preset-save "Mine")
   (should (equal '("Talk" "Work" "Mine") (homun-presets-names)))
   (let ((state (cdr (assoc "Mine" homun-presets--saved))))
     (should (equal (list (cons "Mine" state)) (neomoon-data-read-eld homun-presets-file))))))

(ert-deftest homun-presets-saved-file-reloads ()
  (homun-presets-test--wide
   (homun-presets-mode 1)
   (homun-preset-save "Mine")
   (let ((layout (neomoon-layout-map)))
     (homun-presets-mode -1)
     (homun-presets-mode 1)
     (should (equal "Mine" (nth 2 (homun-presets-names))))
     (homun-preset-switch "Mine")
     (should (equal layout (neomoon-layout-map))))))

(ert-deftest homun-presets-mode-off-restores ()
  (homun-presets-test--wide
   (let ((before (neomoon-layout-map)))
     (homun-presets-mode 1)
     (should tab-bar-mode)
     (should (equal '(homun-presets--tab-bar) tab-bar-format))
     (homun-presets-mode -1)
     (should-not tab-bar-mode)
     (should-not (equal '(homun-presets--tab-bar) tab-bar-format))
     (should-not neomoon-layout-flanks-mode)
     (should (equal before (neomoon-layout-map))))))

(ert-deftest homun-presets-narrow-ignored ()
  (homun-presets-test--wide
   (homun-presets-mode 1)
   (let ((neomoon-layout-phone t))
     (should-not (homun-presets--tab-bar))
     (homun-preset-switch "Work")
     (should (equal "Talk" homun-presets--current)))))

(ert-deftest homun-presets-tab-bar-marks-active ()
  (homun-presets-test--wide
   (homun-presets-mode 1)
   (let ((items (homun-presets--tab-bar)))
     (should (= 2 (length items)))
     (should (string-match-p "▎1 Talk" (nth 2 (car items))))
     (should-not (string-match-p "▎" (nth 2 (cadr items)))))))

(ert-deftest homun-presets-off-by-default ()
  (should-not homun-presets-mode))
