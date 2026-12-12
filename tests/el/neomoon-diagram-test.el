;;; neomoon-diagram-test.el --- Checks of the SVG diagram  -*- lexical-binding: t; -*-

(require 'ert)
(require 'neomoon-diagram)

(defconst neomoon-diagram-test--source
  "flowchart LR
  subgraph A
    a1 -->|x| a2
  end
  subgraph B
    b1 --> b2
  end
  a2 --> b1")

(ert-deftest neomoon-diagram-svg-batch-sane ()
  "Without a graphic frame the stroke stays thin and group boxes do not overlap."
  (let* ((svg (neomoon-diagram-svg (neomoon-diagram-parse neomoon-diagram-test--source)))
         (root (format "%S" svg)) (rects nil))
    (should (<= (alist-get 'stroke-width (cadr svg)) 2))
    (dolist (n (dom-by-tag svg 'rect))
      (when (dom-attr n 'stroke-dasharray)
        (push (list (dom-attr n 'x) (dom-attr n 'y)
                    (+ (dom-attr n 'x) (dom-attr n 'width))
                    (+ (dom-attr n 'y) (dom-attr n 'height)))
              rects)))
    (should root)
    (dolist (a rects)
      (dolist (b rects)
        (unless (eq a b) (should-not (neomoon-diagram--overlap-p a b)))))))

(ert-deftest neomoon-diagram-preview-cards ()
  "Where cards draw (Neomacs) the preview is real text, no SVG image."
  (with-temp-buffer
    (insert "```mermaid\n" neomoon-diagram-test--source "\n```\n")
    (goto-char (point-min))
    (forward-line 2)
    (cl-letf (((symbol-function 'widgetry-scene-cards-p) #'always)
              ((symbol-function 'neomoon-diagram-text)
               (lambda (_d &optional cards) (if cards "CARDS" "TEXT"))))
      (neomoon-diagram-preview)))
  (with-current-buffer "*neomoon-diagram*"
    (should (equal (buffer-string) "CARDS\n"))
    (kill-buffer)))

(provide 'neomoon-diagram-test)
;;; neomoon-diagram-test.el ends here
