;;; neomoon-review-file-test.el --- ERT for opening a host file link on a remote client -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -l tests/el/neomoon-review-file-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'claude-transcript)
(require 'neomoon-apps)
(neomoon-apps-load)
(require 'neomoon-review)
(require 'claude-remote)

(defun neomoon-review-file-test--serve (handler)
  (make-network-process
   :name "fake-gateway" :server t :host "127.0.0.1" :service t :family 'ipv4 :noquery t
   :filter (lambda (proc text)
             (pcase-let ((`(,status . ,body) (funcall handler text)))
               (process-send-string proc (format "HTTP/1.0 %s\r\n\r\n%s" status body))
               (run-at-time 0.05 nil #'delete-process proc)))))

(defmacro neomoon-review-file-test--with (handler &rest body)
  (declare (indent 1))
  `(let* ((server (neomoon-review-file-test--serve ,handler))
          (claude-remote-url (format "http://127.0.0.1:%d/" (process-contact server :service)))
          (claude-remote-key "k") (done 'none))
     (unwind-protect (progn ,@body) (delete-process server))))

(defun neomoon-review-file-test--wait (get)
  (let ((end (+ (float-time) 5)))
    (while (and (eq (funcall get) 'none) (< (float-time) end)) (accept-process-output nil 0.05))))

(ert-deftest neomoon-review-open-link-remote-fetches-readonly ()
  (let ((seen nil))
    (neomoon-review-file-test--with (lambda (req) (setq seen req) '("200 OK" . "# Title\n"))
      (claude-remote-view-file "/h/claude/design/DESIGN.md" (lambda (b) (setq done b)))
      (neomoon-review-file-test--wait (lambda () done))
      (should (string-match-p "GET /file\\?path=%2Fh%2Fclaude%2Fdesign%2FDESIGN\\.md" seen))
      (should (string-match-p "-key: k" seen))
      (with-current-buffer done
        (should (string-match-p "DESIGN\\.md" (buffer-name)))
        (should buffer-read-only)
        (should (equal "# Title\n" (buffer-string))))
      (kill-buffer done))))

(ert-deftest neomoon-review-open-link-remote-refusal-messages ()
  (let ((msg nil))
    (neomoon-review-file-test--with (lambda (_) '("403 Forbidden" . "file: private path\n"))
      (cl-letf (((symbol-function 'message) (lambda (f &rest a) (setq msg (apply #'format f a)))))
        (claude-remote-view-file "/h/claude/.bare/x" (lambda (b) (setq done b)))
        (neomoon-review-file-test--wait (lambda () done)))
      (should-not done)
      (should (string-match-p "private path" msg)))))

(ert-deftest neomoon-review-open-link-sends-tilde-as-written ()
  (let ((seen nil))
    (neomoon-review-file-test--with (lambda (req) (setq seen req) '("200 OK" . "x\n"))
      (claude-remote-view-file "~/claude/design/qmk-visual/" (lambda (b) (setq done b)))
      (neomoon-review-file-test--wait (lambda () done))
      (should (string-match-p "GET /file\\?path=~%2Fclaude%2Fdesign%2Fqmk-visual%2F " seen))
      (kill-buffer done))))

(ert-deftest neomoon-review-open-link-listing-entries-are-links ()
  (let ((reqs nil))
    (neomoon-review-file-test--with
        (lambda (req) (push req reqs) '("200 OK" . "Directory listing\na.md\nsub/\n"))
      (claude-remote-view-file "~/claude/d" (lambda (b) (setq done b)))
      (neomoon-review-file-test--wait (lambda () done))
      (with-current-buffer done
        (goto-char (point-min))
        (search-forward "sub/")
        (should (get-text-property (1- (point)) 'keymap))
        (setq done 'none)
        (funcall (lookup-key (get-text-property (1- (point)) 'keymap) (kbd "RET"))))
      (neomoon-review-file-test--wait (lambda () done))
      (should (string-match-p "path=~%2Fclaude%2Fd%2Fsub%2F " (car reqs))))))

(ert-deftest neomoon-review-open-link-uses-remote-when-paired ()
  (let ((claude-remote-url "http://x/") got)
    (cl-letf (((symbol-function 'claude-remote-view-file) (lambda (p &rest _) (setq got p))))
      (neomoon-review-open-link "/h/claude/a.md")
      (should (equal got "/h/claude/a.md")))))

(defconst neomoon-review-file-test--png
  (base64-decode-string
   "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/q842iQAAAABJRU5ErkJggg==")
  "A tiny PNG as raw bytes, with high bytes and NULs.")

(defun neomoon-review-file-test--image (path body)
  "View PATH served as BODY; return the display spec at the buffer start."
  (let (spec)
    (neomoon-review-file-test--with (lambda (_) (cons "200 OK" body))
      (cl-letf (((symbol-function 'display-images-p) (lambda (&rest _) t))
                ((symbol-function 'image-type-available-p) (lambda (_) t)))
        (claude-remote-view-file path (lambda (b) (setq done b)))
        (neomoon-review-file-test--wait (lambda () done)))
      (with-current-buffer done
        (should buffer-read-only)
        (setq spec (get-text-property (point-min) 'display)))
      (kill-buffer done))
    spec))

(ert-deftest neomoon-review-view-file-png-keeps-bytes ()
  (let ((spec (neomoon-review-file-test--image "/h/a.png" neomoon-review-file-test--png)))
    (should (eq 'png (plist-get (cdr spec) :type)))
    (should (equal neomoon-review-file-test--png (plist-get (cdr spec) :data)))
    (should (plist-get (cdr spec) :max-width))))

(ert-deftest neomoon-review-view-file-svg-is-image ()
  (let ((spec (neomoon-review-file-test--image
               "/h/a.svg" "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"2\" height=\"2\"/>")))
    (should (eq 'svg (plist-get (cdr spec) :type)))))

(ert-deftest neomoon-review-view-file-text-has-no-image ()
  (should-not (neomoon-review-file-test--image "/h/a.md" "# hi\n")))
