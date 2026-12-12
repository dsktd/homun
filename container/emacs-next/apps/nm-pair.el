;;; nm-pair.el --- Pair a device with the gateway: a code, its page, the QR -*- lexical-binding: t -*-

;; The desktop's side of pairing a remote client of this tree (the device's
;; side is remote/nm-boot.el).  `nm-pair' asks nothing: it writes a pairing
;; for the device `nm-pair-device' into the gateway's pair/ directory (the
;; name, no extra rights, the SHA-256 of a secret, an expiry `nm-pair-ttl'
;; ahead), leaves beside it the line for the device, starts the gateway and
;; shows the view `pair' in the stage region: the QR code of the link
;; neomoon://pair?gw=..&code=..&pin=.. that the Neomoon app opens and pairs
;; with, the gateway's pairing page's address, and the buttons New code and
;; Copy line.
;;
;; The page (GET /p/<id>, served only while the code is live and unused) has
;; one button that copies the line; pasted into the device's *scratch* and
;; evaluated from the menu, the line writes nm-boot.el, puts the block with
;; the code into init.el and starts: the boot trades the code for the device
;; key once, fetches the bundle with the CA pinned and runs it.  Nothing on
;; either side is typed into a minibuffer.  A code works once and for ten
;; minutes; pairing a name again replaces its key.

;;; Code:

(require 'subr-x)
(require 'url-util)
(require 'nm-paths)
(require 'nm-state)
(require 'nm-view)
(require 'nm-theme)
(require 'nm-widget)
(require 'nm-proc)
(require 'nm-source)
(require 'nm-region)
(require 'nm-apps)

(defcustom nm-pair-device "neomoon-phone"
  "The name of the device the next pairing is for: [a-z0-9-], at most 32."
  :type 'string :group 'nm)
(defcustom nm-pair-port 8443 "The proxy's TLS port as a device reaches it."
  :type 'integer :group 'nm)
(defcustom nm-pair-ttl 600 "Seconds a pairing code stays valid."
  :type 'integer :group 'nm)

(defvar nm-pair-qrencode '("nix" "shell" "nixpkgs#qrencode" "-c" "qrencode")
  "The qrencode command; it is asked for an SVG on its output.")

(defun nm-pair--random (bytes)
  "BYTES random bytes from the kernel, in hex."
  (let ((out (nm-proc-sync (list "od" "-An" "-N" (number-to-string bytes) "-tx1"
                                 "/dev/urandom"))))
    (unless (eql (car out) 0) (user-error "No random bytes: od failed"))
    (replace-regexp-in-string "[ \n]" "" (cdr out))))

(defun nm-pair--proxy (name)
  "The text of the proxy's file NAME, or a `user-error' that says what to do."
  (let ((file (nm-service-file (concat "proxy/" name))))
    (unless (file-readable-p file) (user-error "No %s yet: start the proxy first" file))
    (nm-source-text file)))

(defun nm-pair--host ()
  "The first name of the proxy's certificate a device can reach."
  (or (seq-find (lambda (h) (and (string-match-p "\\`[A-Za-z0-9._-]+\\'" h)
                                 (not (member h '("127.0.0.1" "localhost")))))
                (split-string (nm-pair--proxy "hosts") "\n" t))
      (user-error "No host for the device: put its name or address in %s"
                  (nm-service-file "proxy/hosts"))))

(defun nm-pair--pin ()
  "The SHA-256 of the proxy's root certificate (DER)."
  (secure-hash 'sha256 (base64-decode-string
                        (replace-regexp-in-string "-----[^-]+-----\\|\n\\|\r" ""
                                                  (nm-pair--proxy "root.crt")))))

(defun nm-pair-line (conf)
  "The text that, evaluated on a device, installs the boot with CONF and starts."
  (concat
   ";;; -*- lexical-binding: t -*-\n"
   (let ((print-escape-newlines t))
     (prin1-to-string
      `(let ((file (locate-user-emacs-file "nm-remote/nm-boot.el"))
             (coding-system-for-write 'utf-8-unix))
         (make-directory (file-name-directory file) t)
         (write-region ,(nm-source-text (expand-file-name "remote/nm-boot.el" nm-dir))
                       nil file nil 'silent)
         (load file nil t)
         (nm-boot-install ',conf)
         (nm-boot))))
   "\n"))

(defun nm-pair-link (base code pin)
  "The neomoon:// link that pairs the app with the gateway at BASE.
CODE is the pairing code and PIN the SHA-256 of the proxy's root."
  (concat "neomoon://pair?"
          (url-build-query-string `(("gw" ,base) ("code" ,code) ("pin" ,pin)))))

(defun nm-pair--write (file text)
  "Make TEXT the content of FILE, readable by its owner only, in one step."
  (let ((tmp (concat file ".tmp")) (coding-system-for-write 'utf-8-unix))
    (make-directory (file-name-directory file) t)
    (set-file-modes (file-name-directory file) #o700)
    (write-region text nil tmp nil 'silent)
    (set-file-modes tmp #o600)
    (rename-file tmp file t)))

(defun nm-pair-make (name)
  "Write a pairing for the device NAME; the document ui/pair of it."
  (unless (and (string-match-p "\\`[a-z0-9][a-z0-9-]\\{0,31\\}\\'" name)
               (not (member name '("host" "neomoon-desktop"))))
    (user-error "A device name is [a-z0-9-], at most 32, and not the desktop's"))
  (let* ((id (nm-pair--random 8)) (secret (nm-pair--random 16))
         (host (format "%s:%d" (nm-pair--host) nm-pair-port))
         (base (format "https://%s/neomoon-gateway/" host))
         (dir (nm-service-file "neomoon-gateway/pair/"))
         (now (floor (float-time)))
         (line (nm-pair-line (list :url base :code (concat id "." secret)
                                   :pin (nm-pair--pin) :device name))))
    (nm-pair--write (concat dir id ".json")
                    (json-serialize `((name . ,name) (sha256 . ,(secure-hash 'sha256 secret))
                                      (created . ,now) (expires . ,(+ now nm-pair-ttl))
                                      (secrets . :false) (approve . :false)
                                      (readonly . :false) (alarms . :false))))
    (nm-pair--write (concat dir id ".line") line)
    `((device . ,name) (url . ,(concat base "p/" id)) (line . ,line)
      (link . ,(nm-pair-link base (concat id "." secret) (nm-pair--pin)))
      (expires . ,(+ now nm-pair-ttl)))))

(defun nm-pair--qr (link)
  "Draw LINK as a QR code into ui/pair when qrencode answers."
  (nm-proc-run (append nm-pair-qrencode (list "-t" "SVG" "-s" "4" "-l" "L" "-o" "-" link))
               (lambda (code out)
                 (when (equal link (nm-get "ui/pair" 'link))
                   (nm-ui-set "pair" (cons (cons 'qr (if (eql code 0) out 'none))
                                           (assq-delete-all 'qr (copy-alist (nm-get "ui/pair")))))))
               120))

(defun nm-pair--nodes (_)
  "The page: the head, the code, the address and the buttons."
  (let ((doc (nm-get "ui/pair")))
    (if (null doc) (list (cons "none" '(none)))
      (list (cons "head" (list 'head (alist-get 'device doc) (alist-get 'expires doc)))
            (cons "qr" (list 'qr (alist-get 'qr doc)))
            (cons "url" (list 'url (alist-get 'url doc)))))))

(defun nm-pair--draw (data _)
  "The text of the node DATA of the pair view."
  (pcase data
    ('(none) (concat "No pairing yet.  " (nm-widget-button "New code" 'primary #'nm-pair) "\n"))
    (`(head ,device ,expires)
     (concat (propertize (format "Pair %s" device) 'face 'nm-title) "\n"
             (propertize (format-time-string
                          "One use, until %H:%M.  Scan the code with the Neomoon app, or open the address on the device.\n\n"
                          expires)
                         'face 'nm-time)))
    (`(qr ,qr)
     (let ((image (and (stringp qr) (display-graphic-p) (image-type-available-p 'svg)
                       (ignore-errors (create-image qr 'svg t)))))
       (cond (image (concat (propertize " " 'display image) "\n"))
             ((null qr) (propertize "drawing the code\n" 'face 'nm-time))
             (t (propertize "(no QR code here: open the address on the device)\n"
                            'face 'nm-time)))))
    (`(url ,url)
     (concat url "\n\n"
             (nm-widget-button "New code" 'primary #'nm-pair) "  "
             (nm-widget-button "Copy line" 'secondary
                               (lambda () (kill-new (nm-get "ui/pair" 'line))
                                 (message "Copied")))
             "\n"))))

(nm-defview pair
  :reads '(("ui/pair"))
  :nodes #'nm-pair--nodes
  :draw #'nm-pair--draw)

(defun nm-pair ()
  "Make a pairing code for `nm-pair-device' and show its page's QR code."
  (interactive)
  (nm-ui-set "pair" (nm-pair-make nm-pair-device))
  (nm-pair--qr (nm-get "ui/pair" 'link))
  (when (nm-can 'cli)
    (ignore-errors (delete-file (nm-service-file "neomoon-gateway/disabled")))
    (when (executable-find "claude-services")
      (nm-proc-run '("claude-services" "start" "neomoon-gateway") #'ignore)))
  (nm-region-pin 'stage 'pair))

(nm-app nm-pair :commands ((nm-pair "P" "tools" stage)))

(provide 'nm-pair)
;;; nm-pair.el ends here
