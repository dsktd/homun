;;; nm-pair-test.el --- the desktop's side of pairing a device -*- lexical-binding: t -*-

(require 'ert)
(require 'nm)
(require 'nm-pair)
(require 'nm-test-util)

(defvar nm-pair-test--ran nil "The commands the app ran, newest first.")

(defmacro nm-pair-test--with (&rest body)
  "Run BODY with a temporary root that has a proxy, and no command run."
  (declare (indent 0))
  `(let* ((nm-root (directory-file-name (make-temp-file "nmpair" t)))
          (nm-state--docs (make-hash-table :test #'equal)) (nm-state--dirty nil)
          (nm-state--subs nil) (nm-transport 'remote) (nm-pair-test--ran nil))
     (make-directory (nm-service-file "proxy") t)
     (write-region "127.0.0.1\nbox.example\n" nil (nm-service-file "proxy/hosts") nil 'silent)
     (write-region "-----BEGIN CERTIFICATE-----\nAAEC\n-----END CERTIFICATE-----\n" nil
                   (nm-service-file "proxy/root.crt") nil 'silent)
     (cl-letf (((symbol-function 'nm-proc-run)
                (lambda (argv callback &optional _t)
                  (push argv nm-pair-test--ran)
                  (funcall callback 0 "<svg xmlns=\"http://www.w3.org/2000/svg\"/>")))
               ((symbol-function 'nm-region-pin) #'ignore))
       (unwind-protect (progn ,@body) (delete-directory nm-root t)))))

(ert-deftest nm-pair-writes-a-pairing-the-gateway-reads ()
  (nm-pair-test--with
    (nm-pair)
    (let* ((doc (nm-get "ui/pair")) (dir (nm-service-file "neomoon-gateway/pair/"))
           (files (directory-files dir nil "\\.json\\'"))
           (id (file-name-base (car files)))
           (pairing (nm-test-json (concat dir (car files))))
           (form (read (alist-get 'line doc)))
           (conf (cadr (cadr (seq-find (lambda (f) (eq (car-safe f) 'nm-boot-install)) form)))))
      (should (= 1 (length files)))
      (should (string-match-p "\\`[a-z0-9]\\{16\\}\\'" id))
      (should (equal (alist-get 'name pairing) "neomoon-phone"))
      (should (> (alist-get 'expires pairing) (float-time)))
      (should (eq (alist-get 'approve pairing) :false))
      (should (equal (file-modes (concat dir (car files))) #o600))
      (should (equal (alist-get 'url doc) (concat "https://box.example:8443/neomoon-gateway/p/" id)))
      ;; the line carries the code whose secret the pairing holds the hash of, and the pin
      (should (equal (plist-get conf :url) "https://box.example:8443/neomoon-gateway/"))
      (should (equal (plist-get conf :device) "neomoon-phone"))
      (should (equal (plist-get conf :pin)
                     "ae4b3280e56e2faf83f414a6e3dabe9d5fbe18976544c05fed121accb85b53fc"))
      (let ((code (split-string (plist-get conf :code) "\\.")))
        (should (equal (car code) id))
        (should (equal (secure-hash 'sha256 (cadr code)) (alist-get 'sha256 pairing))))
      ;; and the boot itself, so the device needs nothing else
      (should (member (nm-source-text (expand-file-name "remote/nm-boot.el" nm-dir))
                      (flatten-tree form)))
      (should (equal (nm-source-text (concat dir id ".line")) (alist-get 'line doc)))
      (should (member (alist-get 'link doc) (car nm-pair-test--ran))))))

(ert-deftest nm-pair-qr-is-a-neomoon-link-with-gateway-code-and-pin ()
  (nm-pair-test--with
    (nm-pair)
    (let* ((doc (nm-get "ui/pair"))
           (conf (cadr (cadr (seq-find (lambda (f) (eq (car-safe f) 'nm-boot-install))
                                       (read (alist-get 'line doc))))))
           (link (alist-get 'link doc))
           (query (url-parse-query-string
                   (substring link (length "neomoon://pair?")))))
      (should (string-prefix-p "neomoon://pair?" link))
      (should (equal (car (alist-get "gw" query nil nil #'equal)) (plist-get conf :url)))
      (should (equal (car (alist-get "code" query nil nil #'equal)) (plist-get conf :code)))
      (should (equal (car (alist-get "pin" query nil nil #'equal)) (plist-get conf :pin)))
      ;; the old form still works: the page and the line are there too
      (should (string-match-p "/neomoon-gateway/p/" (alist-get 'url doc)))
      (should (equal (car nm-pair-test--ran)
                     (append nm-pair-qrencode
                             (list "-t" "SVG" "-s" "4" "-l" "L" "-o" "-" link)))))))

(ert-deftest nm-pair-page-has-the-address-and-buttons-and-no-prompt ()
  (nm-pair-test--with
    (with-current-buffer (nm-view-open 'pair)
      (unwind-protect
          (progn
            (should (string-match-p "No pairing yet" (buffer-string)))
            (cl-letf (((symbol-function 'read-string) (lambda (&rest _) (error "A prompt")))
                      ((symbol-function 'read-from-minibuffer) (lambda (&rest _) (error "A prompt"))))
              (goto-char (point-min))
              (search-forward "New code")
              (funcall (nm-widget-at (1- (point)))))
            (nm-view-render)
            (should (string-match-p "Pair neomoon-phone" (buffer-string)))
            (should (string-match-p "https://box.example:8443/neomoon-gateway/p/" (buffer-string)))
            (should (string-match-p "New code.*Copy line" (buffer-string)))
            (goto-char (point-min))
            (search-forward "Copy line")
            (funcall (nm-widget-at (1- (point))))
            (should (equal (current-kill 0) (nm-get "ui/pair" 'line))))
        (kill-buffer)))))

(ert-deftest nm-pair-refuses-a-bad-name-and-a-missing-proxy ()
  (nm-pair-test--with
    (let ((nm-pair-device "neomoon-desktop")) (should-error (nm-pair) :type 'user-error))
    (let ((nm-pair-device "Bad Name")) (should-error (nm-pair) :type 'user-error))
    (delete-file (nm-service-file "proxy/root.crt"))
    (should-error (nm-pair) :type 'user-error)
    (should-not (file-exists-p (nm-service-file "neomoon-gateway/pair/")))))

;;; nm-pair-test.el ends here
