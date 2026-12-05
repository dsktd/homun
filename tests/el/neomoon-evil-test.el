;;; neomoon-evil-test.el --- ERT for the evil drag guard -*- lexical-binding: t -*-

(require 'ert)
(require 'neomoon-evil)

(ert-deftest neomoon-evil-drag-skips-frame-press ()
  "A press whose posn is a frame never reaches the drag command."
  (let ((called nil)
        (event `(down-mouse-1 (,(selected-frame) nil (0 . 0) 0))))
    (neomoon-evil--drag-window-only (lambda (_e) (setq called t)) event)
    (should-not called)))

(ert-deftest neomoon-evil-drag-passes-window-press ()
  "A press in a window reaches the drag command."
  (let ((called nil)
        (event `(down-mouse-1 (,(selected-window) 1 (0 . 0) 0))))
    (neomoon-evil--drag-window-only (lambda (_e) (setq called t)) event)
    (should called)))

;;; neomoon-evil-test.el ends here
