;;; nm-boot-test-util.el --- a scripted gateway and small bundles for the boot's tests -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)
(require 'nm-boot)

(defvar nm-remote-link-url nil)
(defvar nm-remote-link-key nil)
(defvar nm-remote-link-ca-file nil)
(defvar nm-boot-test--asked nil "The paths asked of the gateway, newest first.")
(defvar nm-boot-test--said nil "The telemetry entries sent, newest first.")
(defvar nm-boot-test--serves nil "The bundle the gateway serves: (NAME . BODY)...")
(defvar nm-boot-test--upgrade nil "Non-nil: the version check says a remote_upgrade waits.")
(defvar nm-boot-test--value nil "What the loaded files of a test bundle set.")

(defconst nm-boot-test--root
  (expand-file-name "../../" (file-name-directory (or load-file-name buffer-file-name)))
  "The repository.")

(defun nm-boot-test--manifest (files)
  "The manifest of FILES, (NAME . BODY) in load order."
  (let ((lines (mapconcat (lambda (f) (format "%s %s %d\n" (secure-hash 'sha256 (cdr f)) (car f)
                                              (string-bytes (cdr f))))
                          files "")))
    (concat "neomoon-bundle 1 " (substring (secure-hash 'sha256 lines) 0 12) "\n" lines)))

(defun nm-boot-test--frames (files)
  "FILES, (NAME . BODY)..., framed as the gateway frames them."
  (mapconcat (lambda (f) (format "%s %s %d\n%s\n" (secure-hash 'sha256 (cdr f)) (car f)
                                 (string-bytes (cdr f)) (cdr f)))
             files ""))

(defun nm-boot-test--version (files)
  "The version of the bundle FILES."
  (car (nm-boot-manifest (nm-boot-test--manifest files))))

(defun nm-boot-test--gateway (path &optional _headers _insecure data)
  "Answer PATH as a gateway that serves `nm-boot-test--serves'."
  (push path nm-boot-test--asked)
  (cond ((equal path "client/bundle/manifest") (nm-boot-test--manifest nm-boot-test--serves))
        ((string-prefix-p "client/bundle/version" path)
         (concat (nm-boot-test--version nm-boot-test--serves) "\n"
                 (and nm-boot-test--upgrade "upgrade\n")))
        ((equal path "client/bundle") (nm-boot-test--frames nm-boot-test--serves))
        ((string-prefix-p "client/bundle?files=" path)
         (nm-boot-test--frames
          (seq-filter (lambda (f) (member (car f) (split-string (substring path 20) ",")))
                      nm-boot-test--serves)))
        ((equal path "pair")
         (should (equal data "{\"code\":\"abcdefgh12345678.s3cret\"}"))
         "{\"device\":{\"name\":\"neomoon-phone\"},\"key\":\"k9\"}")
        (t (error "The gateway answered 404: %s" path))))

(defun nm-boot-test--bundle (tag &optional broken)
  "A bundle of three files that set `nm-boot-test--value' to TAG.
With BROKEN its last file signals while it loads."
  (let ((head ";; -*- lexical-binding: t -*-\n"))
    `(("nm-boot.el" . ,head)
      ("nm-t-a.el" . ,(format "%s(setq nm-boot-test--value '(%s a))\n(defun nm-t-a () '%s)\n"
                              head tag tag))
      ("nm-t-b.el" . ,(concat head
                              (if broken "(setq nm-boot-test--value 'half)\n(error \"boom\")\n"
                                "(setq nm-boot-test--value (append nm-boot-test--value '(b)))\n"))))))

(defmacro nm-boot-test--with (&rest body)
  "Run BODY on a device with an empty directory, a scripted gateway and no client."
  (declare (indent 0))
  `(let* ((dir (file-name-as-directory (make-temp-file "nmboot" t)))
          (nm-boot-dir (expand-file-name "nm-remote/" dir))
          (user-init-file (expand-file-name "init.el" dir))
          (nm-boot-conf (list :url "http://127.0.0.1:1/" :device "laptop"))
          (nm-boot-get-function #'nm-boot-test--gateway)
          (nm-boot-report-function (lambda (type text) (push (cons type text) nm-boot-test--said)))
          (load-path load-path)
          nm-boot-version nm-boot-started nm-boot-test--asked nm-boot-test--said
          nm-boot-test--value (nm-boot-test--serves (nm-boot-test--bundle 'one)))
     (cl-letf (((symbol-function 'nm-remote) (lambda () (push "started" nm-boot-test--asked))))
       (unwind-protect (progn ,@body)
         (advice-remove 'homun-start #'nm-boot--old-off)
         (fmakunbound 'homun-start)
         (delete-directory dir t)))))

(provide 'nm-boot-test-util)
;;; nm-boot-test-util.el ends here
