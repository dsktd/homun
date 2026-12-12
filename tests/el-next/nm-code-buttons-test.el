;;; nm-code-buttons-test.el --- Copy under code, Eval under a reply's elisp -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)
(require 'nm-code-buttons)
(require 'nm-term)
(require 'nm-test-util)

(defmacro nm-code-buttons-test--with (&rest body)
  "Run BODY with the fence function as `nm-inline' sets it, then the wrapper.
`said' collects (ROLE TEXT) of the answers; `press' presses the button
LABEL of the drawn string TEXT; `seen' is TEXT as a reader sees it."
  (declare (indent 0))
  `(let ((nm-md-fence-function #'nm-inline-fence) (kill-ring nil) said)
     (nm-code-buttons--hook)
     (cl-letf (((symbol-function 'nm-widget-answer) (lambda (role text) (push (list role text) said))))
       (cl-flet ((press (text label)
                   (with-temp-buffer
                     (insert text)
                     (goto-char (point-min))
                     (search-forward label)
                     (backward-char 1)
                     (nm-widget-press)))
                 (seen (text) (nm-test-visible text)))
         ,@body))))

(ert-deftest nm-code-buttons-copy-is-under-every-code-block ()
  (nm-code-buttons-test--with
    (let ((drawn (nm-md-render "before\n```sh\nls -l\ncd x\n```\nafter")))
      (should (equal (seen drawn) "before\nls -l\ncd x\n Copy \nafter"))
      (press drawn "Copy")
      (should (equal (car kill-ring) "ls -l\ncd x")))
    ;; no language, and no Eval outside a reply or for another language
    (should (equal (seen (nm-md-render "```\nx\n```")) "x\n Copy"))
    (should (equal (seen (nm-md-render "```elisp\n(+ 1 2)\n```")) "(+ 1 2)\n Copy"))
    (let ((nm-widget-context '("manager" . "u1")))
      (should (equal (seen (nm-md-render "```python\nx\n```")) "x\n Copy")))
    ;; an empty block has nothing to copy
    (should (equal (seen (nm-md-render "a\n```\n```\nb")) "a\nb"))))

(ert-deftest nm-code-buttons-eval-runs-on-the-second-press-and-tells-the-session ()
  (nm-code-buttons-test--with
    (defvar nm-code-buttons-test--ran nil)
    (setq nm-code-buttons-test--ran nil)
    (let* ((code "(setq nm-code-buttons-test--ran (+ 40 2))")
           (hash (substring (secure-hash 'sha1 code) 0 8))
           (drawn (let ((nm-widget-context '("manager" . "u1")))
                    (nm-md-render (format "```elisp\n%s\n```" code)))))
      (should (equal (seen drawn) (concat code "\n Copy   Eval")))
      (with-temp-buffer
        (insert drawn)
        (goto-char (point-min))
        (search-forward "Eval")
        (backward-char 1)
        (nm-widget-press)
        (should-not nm-code-buttons-test--ran)
        (should-not said)
        (nm-widget-press))
      (should (eql nm-code-buttons-test--ran 42))
      (should (equal said `(("manager" ,(format "[eval %s => 42]" hash))))))
    ;; an error is told, not thrown
    (nm-code-buttons-eval "manager" "(car 1")
    (should (string-match-p "\\`\\[eval [0-9a-f]\\{8\\} error: " (cadr (car said))))))

(ert-deftest nm-code-buttons-leave-components-alone-and-join-other-buttons ()
  (nm-code-buttons-test--with
    ;; a widget block is drawn by nm-inline: not code, no Copy
    (should-not (string-match-p "Copy" (seen (nm-md-render "```widgetry\n(buttons (a \"A\"))\n```"))))
    ;; the host terminal's wrapper, put on before or after, keeps its button
    (nm-term--hook-fence)
    (should (string-match-p "neom doctor\n *Run on host +Copy"
                            (seen (nm-md-render "```nu\nneom doctor\n```"))))
    (nm-code-buttons--hook)
    (should (string-match-p "neom doctor\n *Run on host +Copy"
                            (seen (nm-md-render "```nu\nneom doctor\n```"))))
    (should (equal (seen (nm-md-render "```nu\ncd x\nls\n```")) "cd x\nls\n Copy"))
    ;; hooking twice draws one row
    (nm-code-buttons--hook)
    (should (= 1 (cl-count ?C (seen (nm-md-render "```\nx\n```")))))))

;;; nm-code-buttons-test.el ends here
