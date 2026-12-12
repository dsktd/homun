;;; claude-transcript-diagram-test.el --- ERT for ```mermaid diagrams -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'neomoon-apps)
(neomoon-apps-load)
(require 'cl-lib)
(require 'claude-transcript)
(require 'claude-transcript-diagram)

(defconst claude-transcript-diagram-test--text "Look:\n```mermaid\ngraph TD\n A-->B\n```\nAfter\n")

(defmacro claude-transcript-diagram-test--with (command images &rest body)
  "Run BODY with the fake renderer COMMAND, a temp cache, and IMAGES capability."
  (declare (indent 2))
  `(let* ((dir (make-temp-file "diagrams" t))
          (claude-transcript-diagram-directory (file-name-as-directory dir))
          (claude-transcript-diagram-command ,command)
          (claude-transcript-diagram-text-command nil)
          (claude-transcript-diagram--jobs (make-hash-table :test 'equal))
          (claude-transcript-diagram--failed (make-hash-table :test 'equal)))
     (unwind-protect
         (cl-letf (((symbol-function 'claude-transcript-diagram--images-p) (lambda () ,images))
                   ((symbol-function 'claude-transcript-diagram--image)
                    (lambda (hash) (list 'image :file hash))))
           (with-temp-buffer
             (setq buffer-invisibility-spec '(claude-transcript-markup))
             ,@body))
       (delete-directory dir t))))

(defun claude-transcript-diagram-test--insert ()
  (let ((inhibit-read-only t))
    (erase-buffer)
    (insert (claude-transcript--fmt-markdown claude-transcript-diagram-test--text))))

(defun claude-transcript-diagram-test--wait ()
  (let ((n 0))
    (while (and (< (setq n (1+ n)) 100)
                (> (hash-table-count claude-transcript-diagram--jobs) 0))
      (accept-process-output nil 0.1))))

(defun claude-transcript-diagram-test--visible ()
  (let ((pos (point-min)) (out ""))
    (while (< pos (point-max))
      (let ((next (min (next-single-char-property-change pos 'invisible)
                       (next-single-property-change pos 'display nil (point-max)))))
        (unless (invisible-p pos)
          (setq out (concat out (substring-no-properties
                                 (if (consp (get-text-property pos 'display)) "[IMG]"
                                   (buffer-substring pos next))))))
        (setq pos next)))
    out))

(ert-deftest claude-transcript-diagram-placeholder-then-image ()
  (claude-transcript-diagram-test--with
      '("sh" "-c" "printf '<svg/>' > \"$0\"" "%o") t
    (claude-transcript-diagram-test--insert)
    (should (string-search "rendering diagram" (buffer-string)))
    (should (string-search "A-->B" (claude-transcript-diagram-test--visible)))
    (claude-transcript-diagram-test--wait)
    (let ((visible (claude-transcript-diagram-test--visible)))
      (should (string-search "[IMG]" visible))
      (should-not (string-search "A-->B" visible))
      (should-not (string-search "rendering" visible))
      (should (string-search "After" visible)))))

(ert-deftest claude-transcript-diagram-toggle-source ()
  (claude-transcript-diagram-test--with
      '("sh" "-c" "printf '<svg/>' > \"$0\"" "%o") t
    (claude-transcript-diagram-test--insert)
    (claude-transcript-diagram-test--wait)
    (goto-char (text-property-any (point-min) (point-max) 'claude-transcript-diagram-state 'image))
    (claude-transcript-diagram-toggle)
    (should (string-search "A-->B" (claude-transcript-diagram-test--visible)))
    (claude-transcript-diagram-toggle)
    (should-not (string-search "A-->B" (claude-transcript-diagram-test--visible)))))

(ert-deftest claude-transcript-diagram-cached-renders-at_once ()
  (claude-transcript-diagram-test--with
      '("sh" "-c" "printf '<svg/>' > \"$0\"" "%o") t
    (claude-transcript-diagram-test--insert)
    (claude-transcript-diagram-test--wait)
    (let ((claude-transcript-diagram-command '("false")))
      (claude-transcript-diagram-test--insert)
      (should (string-search "[IMG]" (claude-transcript-diagram-test--visible)))
      (should (zerop (hash-table-count claude-transcript-diagram--jobs))))))

(ert-deftest claude-transcript-diagram-failure-keeps-plain-block ()
  (claude-transcript-diagram-test--with
      '("sh" "-c" "echo boom >&2; exit 1") t
    (claude-transcript-diagram-test--insert)
    (claude-transcript-diagram-test--wait)
    (let ((visible (claude-transcript-diagram-test--visible)))
      (should (string-search "diagram failed: boom" visible))
      (should (string-search "A-->B" visible))
      (should-not (string-search "rendering" visible)))))

(ert-deftest claude-transcript-diagram-cards-in-neomacs ()
  (claude-transcript-diagram-test--with nil t
    (let ((widgetry-scene-backend 'gpu)
          (claude-transcript-diagram-renderer 'elisp)
          (claude-transcript-diagram--cards (make-hash-table :test 'equal)))
      (clrhash widgetry-scene--chips)
      (cl-letf (((symbol-function 'neomacs-surface-create) (lambda (&rest _) 1)))
        (claude-transcript-diagram-test--insert)
        (should (string-search "rendering diagram" (buffer-string)))
        ;; run the idle timer's draw now
        (maphash (lambda (hash job) (neomoon-sched-cancel (cons 'diagram hash)) (funcall job))
                 (copy-hash-table claude-transcript-diagram--jobs))
        (let ((visible (claude-transcript-diagram-test--visible))
              (at (text-property-any (point-min) (point-max) 'claude-transcript-diagram-state 'cards)))
          (should at)
          ;; the labels are real text in rounded box faces; the source folds
          (should (string-match-p "A" visible))
          (should-not (string-search "A-->B" visible))
          (should-not (cl-loop for p from (point-min) below (point-max)
                               thereis (imagep (get-text-property p 'display))))
          (goto-char (point-min))
          (search-forward "B" nil t)
          (should (cl-some (lambda (f) (and (consp f) (plist-get f :box)))
                           (ensure-list (get-text-property (1- (point)) 'face))))
          (should-not (directory-files claude-transcript-diagram-directory nil "\\`[^.]"))))
      (clrhash widgetry-scene--chips))))

(ert-deftest claude-transcript-diagram-default-renderer-is-browser-free ()
  (let ((claude-transcript-diagram-command nil)
        (claude-transcript-diagram-renderer 'mmdr))
    (should (equal (car (claude-transcript-diagram--argv)) "mmdr"))
    (should-not (member "nix" (claude-transcript-diagram--argv)))))

(ert-deftest claude-transcript-diagram-mermaid-cli-fallback ()
  (let ((claude-transcript-diagram-command nil)
        (claude-transcript-diagram-renderer 'mermaid-cli))
    (should (member "nixpkgs#mermaid-cli" (claude-transcript-diagram--argv)))))

(ert-deftest claude-transcript-diagram-command-overrides-renderer ()
  (let ((claude-transcript-diagram-command '("x"))
        (claude-transcript-diagram-renderer 'mermaid-cli))
    (should (equal (claude-transcript-diagram--argv) '("x")))))

(ert-deftest claude-transcript-diagram-text-without-images ()
  (claude-transcript-diagram-test--with '("false") nil
    (let ((claude-transcript-diagram-text-command
           '("sh" "-c" "printf 'BOX w=%%s' \"$0\" > \"$1\"" "%w" "%o")))
      (claude-transcript-diagram-test--insert)
      (should (string-search "rendering diagram" (buffer-string)))
      (claude-transcript-diagram-test--wait)
      (let ((visible (claude-transcript-diagram-test--visible)))
        (should (string-search "BOX w=" visible))
        (should-not (string-search "A-->B" visible))
        (should-not (string-search "rendering" visible)))
      (goto-char (text-property-any (point-min) (point-max) 'claude-transcript-diagram-state 'text))
      (claude-transcript-diagram-toggle)
      (should (string-search "A-->B" (claude-transcript-diagram-test--visible))))))

(ert-deftest claude-transcript-diagram-text-failure-keeps-plain-block ()
  (claude-transcript-diagram-test--with '("false") nil
    (let ((claude-transcript-diagram-text-command '("sh" "-c" "echo nope >&2; exit 1")))
      (claude-transcript-diagram-test--insert)
      (claude-transcript-diagram-test--wait)
      (let ((visible (claude-transcript-diagram-test--visible)))
        (should (string-search "diagram failed: nope" visible))
        (should (string-search "A-->B" visible))))))

(ert-deftest claude-transcript-diagram-no-images-note-and-no-process ()
  (claude-transcript-diagram-test--with '("false") nil
    (claude-transcript-diagram-test--insert)
    (let ((visible (claude-transcript-diagram-test--visible)))
      (should (string-search "no image support" visible))
      (should (string-search "A-->B" visible)))
    (should (zerop (hash-table-count claude-transcript-diagram--jobs)))))

(provide 'claude-transcript-diagram-test)
;;; claude-transcript-diagram-test.el ends here
