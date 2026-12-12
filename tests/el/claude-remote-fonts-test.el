;;; claude-remote-fonts-test.el --- ERT for the phone's font install -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -l tests/el/claude-remote-fonts-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'claude-remote)

(defun claude-remote-fonts-test--frame (name body)
  (format "%s %s %d\n%s\n" (secure-hash 'sha256 body) name (length body) body))

(ert-deftest claude-remote-fonts-frames-install-only-changes ()
  (let* ((dir (make-temp-file "fonts" t))
         (body (concat (claude-remote-fonts-test--frame "A.ttf" "aa\nbb")
                       (claude-remote-fonts-test--frame "B.ttf" "cc")))
         (frames (claude-remote--font-frames body)))
    (unwind-protect
        (progn
          (should (equal (mapcar #'cadr frames) '("A.ttf" "B.ttf")))
          (should (equal (cddr (car frames)) "aa\nbb"))
          (should (equal (claude-remote--font-install frames dir) '("A.ttf" "B.ttf")))
          (should-not (claude-remote--font-install frames dir))
          (write-region "old" nil (expand-file-name "B.ttf" dir) nil 'silent)
          (should (equal (claude-remote--font-install frames dir) '("B.ttf"))))
      (delete-directory dir t))))

(ert-deftest claude-remote-glyphs-all-listed ()
  "Every non-ASCII glyph of the phone UI is mapped or known to be covered."
  (let ((dir (expand-file-name "container/emacs/" (locate-dominating-file default-directory "container")))
        ;; ⟦⟧ only bracket the node markers of `neomoon-golden-dump', never drawn
        (known (concat "⟦⟧" claude-remote-glyph-ok(mapconcat (lambda (m) (string (car m))) claude-remote-glyph-map "")
                         (mapconcat (lambda (m) (string (car m))) claude-remote-marker-map "")))
        unknown)
    (dolist (f (append (directory-files dir t "\\`claude-\\(remote.*\\|phone\\|compose\\|transcript.*\\)\\.el\\'")
                       (directory-files (concat dir "widgetry") t "\\.el\\'")
                       (list (concat dir "neomoon-menu.el"))))
      (with-temp-buffer
        (insert-file-contents f)
        (goto-char (point-min))
        (while (re-search-forward "[^\0-\177]" nil t)
          (unless (seq-contains-p known (char-before))
            (cl-pushnew (string (char-before)) unknown :test #'equal)))))
    (should-not unknown)))

(ert-deftest claude-remote-glyphs-resolve-under-every-face ()
  "Each glyph the phone draws is in the bundled symbol font or mapped to the mono font in
the fontset, which every face (Noto Sans small text included) falls back to."
  (let* ((root (locate-dominating-file default-directory "container"))
         (py (with-temp-buffer
               (insert-file-contents (expand-file-name "container/emacs/fonts/make-symbol-font.py" root))
               (buffer-string)))
         (bundled (progn (string-match "CHARS = (\"\\([^\"]*\\)\"" py)
                         (match-string 1 py)))
         mapped missing)
    (cl-letf (((symbol-function 'font-family-list) (lambda () (list claude-remote-font-family)))
              ((symbol-function 'set-fontset-font)
               (lambda (_fs target spec &rest _)
                 (when (equal (font-get spec :family) (intern claude-remote-font-family))
                   (push (if (consp target) (car target) target) mapped))))
              ((symbol-function 'set-face-attribute) #'ignore))
      (claude-remote--font-apply))
    (dolist (c (string-to-list claude-remote-glyph-ok))
      (unless (or (< c 128) (memq c mapped) (seq-contains-p bundled c))
        (push (string c) missing)))
    (should-not missing)
    (should (memq ?› mapped))))

(ert-deftest claude-remote-glyphs-install-sets-display-table ()
  (let ((standard-display-table nil))
    (claude-remote-glyphs-install)
    (should (equal (aref standard-display-table ?✎) [?»]))))

(ert-deftest claude-remote-glyphs-check-and-cross-are-real ()
  "The bundled Neomoon Symbols font draws U+2713 and U+2717: no substitute."
  (let ((standard-display-table nil))
    (claude-remote-glyphs-install)
    (should (equal (aref standard-display-table ?🫡) [?✓]))
    (dolist (c '(?✓ ?✗))
      (should-not (aref standard-display-table c))
      (should (seq-contains-p claude-remote-glyph-ok c)))
    (should (equal (car claude-remote-font-symbols) "Neomoon Symbols"))))

(ert-deftest claude-remote-symbol-font-is-bundled ()
  (let ((f (expand-file-name "container/emacs/fonts/NeomoonSymbols.ttf"
                             (locate-dominating-file default-directory "container"))))
    (should (file-exists-p f))
    ;; TrueType outlines ("\0\1\0\0"), not CFF ("OTTO"): Android Emacs draws only glyf
    (should (equal "\0\1\0\0" (with-temp-buffer
                                (set-buffer-multibyte nil)
                                (insert-file-contents-literally f nil 0 4)
                                (buffer-string))))
    (should (< (file-attribute-size (file-attributes f)) 100000))))

(ert-deftest claude-remote-emoji-font-before-color-emoji ()
  "Noto Emoji is bundled as glyf and prepended for the emoji script."
  (let ((f (expand-file-name "container/emacs/fonts/NotoEmoji.ttf"
                             (locate-dominating-file default-directory "container")))
        calls)
    (should (equal "\0\1\0\0" (with-temp-buffer
                                (set-buffer-multibyte nil)
                                (insert-file-contents-literally f nil 0 4)
                                (buffer-string))))
    (cl-letf (((symbol-function 'font-family-list)
               (lambda () (list claude-remote-emoji-font)))
              ((symbol-function 'set-fontset-font)
               (lambda (_fs target spec _l add)
                 (when (equal (font-get spec :family) (intern claude-remote-emoji-font))
                   (push (list target add) calls))))
              ((symbol-function 'set-face-attribute) #'ignore))
      (claude-remote--font-apply))
    (should (member '(emoji prepend) calls))))

(ert-deftest claude-remote-markers-displayable ()
  "Each marker emoji has a display-table look-alike the phone's fonts draw."
  (let ((standard-display-table nil))
    (cl-letf (((symbol-function 'char-displayable-p) #'ignore))
      (claude-remote-glyphs-install))
    (pcase-dolist (`(,from ,to ,_) claude-remote-marker-map)
      (should (vectorp (aref standard-display-table from)))
      (should (seq-contains-p claude-remote-glyph-ok to)))))

(ert-deftest claude-remote-markers-keep-emoji-when-displayable ()
  (let ((standard-display-table nil))
    (cl-letf (((symbol-function 'char-displayable-p) (lambda (c) (eq c ?🐢))))
      (claude-remote-glyphs-install))
    (should-not (aref standard-display-table ?🐢))
    (should (aref standard-display-table ?🔺))))
