;;; claude-transcript-image-test.el --- ERT for inline images -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'neomoon-apps)
(neomoon-apps-load)
(require 'claude-transcript)

(defconst claude-transcript-image-test--png
  "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==")

(defmacro claude-transcript-image-test--with-root (&rest body)
  "Run BODY with `neomoon-root' a temp dir holding shot_1.png, and `outside' beside it."
  `(let* ((top (make-temp-file "homun-img" t))
          (neomoon-root (expand-file-name "root" top))
          (outside (expand-file-name "out.png" top))
          (shot (expand-file-name "shot_1.png" neomoon-root)))
     (unwind-protect
         (progn
           (make-directory neomoon-root)
           (dolist (f (list shot outside))
             (with-temp-file f
               (set-buffer-multibyte nil)
               (insert (base64-decode-string claude-transcript-image-test--png))))
           ,@body)
       (delete-directory top t))))

(defun claude-transcript-image-test--spec (string)
  (let ((pos (text-property-not-all 0 (length string) 'claude-transcript-image nil string)))
    (and pos (get-text-property pos 'display string))))

(ert-deftest claude-transcript-image-draws-display-property ()
  (claude-transcript-image-test--with-root
   (let ((claude-transcript--own-message t) (claude-transcript-phone nil))
     (dolist (target (list shot (concat "homun:open?path=" (url-hexify-string shot))))
       (let* ((out (claude-transcript-image-format (format "Look:\n![the shot](%s)\nDone" target)))
              (spec (claude-transcript-image-test--spec out)))
         (should (eq 'image (car spec)))
         (should (eq 'png (plist-get (cdr spec) :type)))
         (should-not (plist-get (cdr spec) :file))
         (should (equal (base64-decode-string claude-transcript-image-test--png)
                        (plist-get (cdr spec) :data)))
         (should (plist-get (cdr spec) :max-width))
         (should (plist-get (cdr spec) :max-height))
         (should (string-search "the shot" out))
         (should (string-suffix-p "Done" out)))))))

(ert-deftest claude-transcript-image-falls-back-to-a-line ()
  (claude-transcript-image-test--with-root
   (let ((claude-transcript--own-message t) (claude-transcript-phone nil))
     (dolist (target (list (expand-file-name "nope.png" neomoon-root) outside
                           "https://example.org/a.png"
                           (expand-file-name "shot_1.txt" neomoon-root)))
       (let ((out (claude-transcript-image-format (format "![cap](%s)" target))))
         (should-not (claude-transcript-image-test--spec out))
         (should (string-search (format "cap (image not reachable: %s)" target) out)))))))

(ert-deftest claude-transcript-image-phone-gets-a-line ()
  (claude-transcript-image-test--with-root
   (let ((claude-transcript--own-message t) (claude-transcript-phone t))
     (let ((out (claude-transcript-image-format (format "![cap](%s)" shot))))
       (should-not (claude-transcript-image-test--spec out))
       (should (string-search (format "cap (image not reachable: %s)" shot) out))))))

(ert-deftest claude-transcript-image-over-cap-is-a-line ()
  (claude-transcript-image-test--with-root
   (let ((claude-transcript--own-message t) (claude-transcript-phone nil)
         (claude-transcript-image-max-bytes 10))
     (let ((out (claude-transcript-image-format (format "![cap](%s)" shot))))
       (should-not (claude-transcript-image-test--spec out))
       (should (string-search "image not reachable" out))))))

(ert-deftest claude-transcript-image-only-in-own-messages ()
  (claude-transcript-image-test--with-root
   (let ((claude-transcript--own-message nil) (claude-transcript-phone nil))
     (should-not (claude-transcript-image-test--spec
                  (claude-transcript-image-format (format "![cap](%s)" shot)))))))

(ert-deftest claude-transcript-image-through-markdown ()
  (claude-transcript-image-test--with-root
   (let ((claude-transcript--own-message t) (claude-transcript-phone nil))
     (should (claude-transcript-image-test--spec
              (claude-transcript--fmt-markdown (format "Hi\n\n![a_b](%s)\n" shot)))))))

;;; claude-transcript-image-test.el ends here
