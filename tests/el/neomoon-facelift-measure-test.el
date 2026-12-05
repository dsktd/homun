;;; neomoon-facelift-measure-test.el --- ERT: the facelift's look, measured -*- lexical-binding: t -*-
;; Heights and contrasts as numbers (`neomoon-measure'), with the facelift on.

(require 'ert)
(require 'neomoon-measure)
(require 'claude-transcript)
(require 'claude-transcript-view)
(require 'neomoon-tools)
(require 'neomoon-facelift)
(require 'neomoon-layout)
;; The flanks lab, whose fold draws the "N tools" rows
(dolist (file (directory-files (expand-file-name "container/experiments/flanks"
                                                 (locate-dominating-file (or load-file-name default-directory)
                                                                         "container"))
                               t "-flanks\\.el\\'"))
  (load file nil t))

(defmacro neomoon-facelift-measure--on (&rest body)
  "BODY; the facelift is the baseline, always on."
  `(progn ,@body))

(defmacro neomoon-facelift-measure--transcript (&rest body)
  "BODY in the fixture transcript, drawn with every tool call shown."
  `(let ((claude-transcript-channel-log "/nonexistent")
         (fixture (expand-file-name "tests/el/claude-transcript-fixture.jsonl"
                                    (locate-dominating-file default-directory "container")))
         (old neomoon-transcript-tools))
     (unwind-protect
         (with-temp-buffer
           (setq neomoon-transcript-tools 'all)
           (claude-transcript-mode)
           (setq claude-transcript--file fixture)
           (claude-transcript--render claude-transcript-tail-turns t)
           ,@body)
       (setq neomoon-transcript-tools old))))

(ert-deftest neomoon-facelift-folded-tool-runs-share-one-height ()
  "Every folded \"N tools\" row has the tool rows' height, whatever its run starts on
(a padded node's gap line, a boxed command)."
  (neomoon-facelift-measure--on
   (neomoon-facelift-measure--transcript
    (let ((neomoon-layout-flanks-mode t))
      (unwind-protect (customize-set-variable 'neomoon-layout-flanks-fold-tools t)
        (setq-default neomoon-layout-flanks-fold-tools nil)))
    (let ((folds (seq-filter (lambda (o) (let ((shown (overlay-get o 'display)))
                                           (and (stringp shown) (string-match-p "tools? ▸" shown))))
                             (overlays-in (point-min) (point-max))))
          (tool (neomoon-measure--string-max (propertize "x" 'face 'claude-transcript-tool) nil)))
      (should folds)
      (dolist (o folds)
        (should (= (neomoon-measure-overlay o) tool)))))))

(ert-deftest neomoon-facelift-tool-row-one-status ()
  "A tool row that has its status already gets no second one."
  (neomoon-facelift-measure--on
   (neomoon-facelift-measure--transcript
    (let ((rows 0))
      (goto-char (point-min))
      (while (not (eobp))
        (let ((line (buffer-substring-no-properties (point) (line-end-position))))
          (when (string-match-p "[✓✗⏹]" line)
            (cl-incf rows)
            (should (= 1 (cl-count-if (lambda (c) (memq c '(?✓ ?✗ ?⏹))) line)))))
        (forward-line 1))
      (should (>= rows 2))))))

(ert-deftest neomoon-facelift-name-emoji-keeps-the-row-height ()
  "The emoji of a speaker's name, and a device avatar beside \"You\", measure under a
plain line, so a name row with one is as tall as one without."
  (neomoon-facelift-measure--on
   (dolist (name '(claude-transcript-claude-name claude-transcript-you-name))
     (should (< (neomoon-measure--string-max
                 (propertize "🤖" 'face (list 'claude-transcript-name-emoji name)) nil)
                1.0)))))

(ert-deftest neomoon-facelift-text-colours-pass-wcag ()
  "Every colour text is drawn in reads at 4.5:1 or more on the ground and on a card."
  (should (< (abs (- (neomoon-measure-contrast "#ffffff" "#000000") 21.0)) 0.01))
  (let-alist neomoon-facelift-palette
    (dolist (fg (list .text .dim .code .link .you .manager .done .run .wait .err))
      (dolist (bg (list .bg .surf))
        (should (>= (neomoon-measure-contrast fg bg) 4.5))))))

(provide 'neomoon-facelift-measure-test)
;;; neomoon-facelift-measure-test.el ends here
