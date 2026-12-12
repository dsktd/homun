;;; neomoon-backdrop-lab.el --- Every card backdrop on a sample card -*- lexical-binding: t; -*-

;; This is free and unencumbered software released into the public domain.

;;; Commentary:

;; `M-x neomoon-backdrop-lab' opens a page that shows each backdrop of `widgetry-backdrop' on a
;; sample card, with the state it is chosen for.  It needs `neomacs-backdrop' (Neomacs with the
;; `:backdrop' face attribute); elsewhere it only says so.

;;; Code:

(require 'cl-lib)
(require 'widgetry-scene)
(require 'widgetry-backdrop)

(defconst neomoon-backdrop-lab--states
  '((aurora nil accent "default") (plasma nil accent "diagrams") (grid doing warn "doing")
    (calm done ok "done") (glow attention warn "attention") (stars idle dim "idle")
    (scan error error "error"))
  "Each backdrop with its state, a `widgetry-scene-colours' name and a caption.")

(defun neomoon-backdrop-lab--card (name state colour caption width)
  "The lines of a sample card of backdrop NAME, WIDTH columns wide."
  (let* ((group (list 'neomoon-backdrop-lab name))
         (head (widgetry-scene-card-face colour t state group))
         (body (widgetry-scene-card-body colour state group))
         (fit (lambda (s) (truncate-string-to-width s width nil ?\s))))
    (list (propertize (funcall fit (format " %s" name)) 'face (list 'bold head))
          (propertize (funcall fit (format " for %s" caption)) 'face body)
          (propertize (funcall fit " Some text to read on the card.") 'face body)
          (propertize (funcall fit "") 'face body))))

;;;###autoload
(defun neomoon-backdrop-lab ()
  "Show every backdrop on a sample card."
  (interactive)
  (if (not (widgetry-backdrop-available-p))
      (message "No backdrops here: this Emacs has no `neomacs-backdrop'")
    (with-current-buffer (get-buffer-create "*neomoon: backdrops*")
      (let ((inhibit-read-only t) (width 34))
        (erase-buffer)
        (special-mode)
        (insert "Backdrops of cards (q closes)\n\n")
        (pcase-dolist (`(,name ,state ,colour ,caption) neomoon-backdrop-lab--states)
          (dolist (line (neomoon-backdrop-lab--card name state colour caption width))
            (insert "  " line "\n"))
          (insert "\n"))
        (goto-char (point-min)))
      (pop-to-buffer (current-buffer)))))

(provide 'neomoon-backdrop-lab)
;;; neomoon-backdrop-lab.el ends here
