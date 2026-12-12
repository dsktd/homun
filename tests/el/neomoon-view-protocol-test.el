;;; neomoon-view-protocol-test.el --- neomoon-view-define, -render, -append, -visible-range  -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)
(require 'neomoon-view)

(defvar neomoon-view-protocol-test--rows '("a" "b"))

(defun neomoon-view-protocol-test--nodes (rows viewport)
  (mapcar (lambda (r) (list r r (format "%s%s\n" r (if (plist-get viewport :phone) "!" ""))))
          rows))

(defun neomoon-view-protocol-test--define ()
  (neomoon-view-define 'proto-test
    :model (lambda () neomoon-view-protocol-test--rows)
    :layout (lambda (rows width) (cons width rows))
    :text (lambda (layout viewport) (neomoon-view-protocol-test--nodes (cdr layout) viewport))
    :scene (lambda (layout _viewport)
             (mapcar (lambda (r) (list r r (format "<%s>\n" r))) (cdr layout)))))

(ert-deftest neomoon-view-protocol-renders-the-text-for-a-viewport ()
  (neomoon-view-protocol-test--define)
  (with-temp-buffer
    (neomoon-view-render 'proto-test (current-buffer) '(:width 40))
    (should (equal (buffer-substring-no-properties (point-min) (point-max)) "a\nb\n"))
    ;; The phone asks the same view for its own flavour of the same text
    (neomoon-view-render 'proto-test (current-buffer) '(:width 40 :phone t))
    (should (equal (buffer-substring-no-properties (point-min) (point-max)) "a!\nb!\n"))
    (neomoon-view-render 'proto-test (current-buffer) '(:width 40 :gpu t))
    (should (equal (buffer-substring-no-properties (point-min) (point-max)) "<a>\n<b>\n"))))

(ert-deftest neomoon-view-protocol-redraws-only-what-changed ()
  (neomoon-view-protocol-test--define)
  (with-temp-buffer
    (neomoon-view-render 'proto-test (current-buffer) '(:width 40))
    (let ((mark (copy-marker 3)) (neomoon-view-protocol-test--rows '("a" "b" "c")))
      (neomoon-view-render 'proto-test (current-buffer))
      (should (equal (buffer-substring-no-properties (point-min) (point-max)) "a\nb\nc\n"))
      (should (= mark 3)))))

(ert-deftest neomoon-view-protocol-append-adds-after-what-is-drawn ()
  (neomoon-view-protocol-test--define)
  (with-temp-buffer
    (neomoon-view-render 'proto-test (current-buffer) '(:width 40))
    (neomoon-view-append 'proto-test (current-buffer) '("c"))
    (should (equal (buffer-substring-no-properties (point-min) (point-max)) "a\nb\nc\n"))
    (should-error (neomoon-view-append 'other (current-buffer) '("d")))))

(ert-deftest neomoon-view-protocol-visible-range-is-the-nodes-in-the-window ()
  (neomoon-view-protocol-test--define)
  (let ((neomoon-view-protocol-test--rows (mapcar #'number-to-string (number-sequence 1 50))))
    (save-window-excursion
      (with-temp-buffer
        (set-window-buffer (selected-window) (current-buffer))
        (neomoon-view-render 'proto-test (current-buffer) '(:width 40))
        (set-window-start (selected-window) (point-min))
        (let ((range (neomoon-view-visible-range (selected-window))))
          (should (= (car range) 0))
          (should (<= (cdr range) 49)))))))

(ert-deftest neomoon-view-protocol-define-needs-its-parts ()
  (should-error (neomoon-view-define 'half :model #'ignore)))
