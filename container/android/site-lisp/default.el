;;; default.el --- Neomoon's start on a phone -*- lexical-binding: t -*-

;; Loaded after the user's init file.  A paired device has the nm-boot
;; block in init.el, which sets `nm-boot-conf'; when that block could not
;; load its own copy of nm-boot, the copy shipped in the APK starts the
;; client.  A device the old client already paired keeps its key and starts
;; with no QR code.  A device that is not paired yet shows how to pair it.

;;; Code:

(defvar nm-boot-conf)
(declare-function nm-boot "nm-boot")
(declare-function nm-boot-install "nm-boot")

(defun neomoon-pair (url code pin)
  "Pair this device with the gateway at URL using pairing CODE and PIN.
PIN is the SHA-256 of the proxy's root certificate, as nm-pair shows it."
  (interactive
   (list (read-string "Gateway URL: " "https://")
         (read-string "Pairing code: ")
         (read-string "Certificate pin: ")))
  (require 'nm-boot)
  (nm-boot-install (list :url (file-name-as-directory url) :code code
                         :pin pin :device (system-name)))
  (nm-boot))

(defconst neomoon-pair-uri-regexp "neomoon:/+pair\\?\\([^ \t\n]*\\)"
  "Matches a pairing link; group 1 is its query.
The link can arrive as a file name, behind a directory emacsclient adds.")

(defun neomoon-pair-uri (uri)
  "Pair this device with the link URI, neomoon://pair?gw=..&code=..&pin=..
The desktop's nm-pair shows it as a QR code."
  (unless (string-match neomoon-pair-uri-regexp uri)
    (user-error "Not a Neomoon pairing link: %s" uri))
  (require 'url-util)
  (let* ((query (url-parse-query-string (match-string 1 uri)))
         (get (lambda (k) (car (alist-get k query nil nil #'equal))))
         (gw (funcall get "gw")) (code (funcall get "code"))
         (pin (funcall get "pin")))
    (unless (and gw code pin (string-prefix-p "https://" gw))
      (user-error "The pairing link lacks gw, code or pin"))
    (neomoon-pair gw code pin)))

(defun neomoon--pair-arg ()
  "Pair from a link given on the command line; see `command-line-functions'."
  (let ((arg (symbol-value 'argi)))
    (when (string-match-p neomoon-pair-uri-regexp arg)
      (neomoon-pair-uri arg)
      t)))

(defun neomoon--pair-visit (fn files &rest args)
  "Pair from the links among FILES; call FN with the rest and ARGS.
An :around advice of `server-visit-files' for links emacsclient passes."
  (let (rest)
    (dolist (f files)
      (if (string-match-p neomoon-pair-uri-regexp (car f))
          (neomoon-pair-uri (car f))
        (push f rest)))
    (apply fn (nreverse rest) args)))

(defun neomoon--open-arg ()
  "Take a notification's neomoon://open link off the command line.
nm-phone-intent reads it from `command-line-args' once Neomoon starts."
  (string-match-p "\\`neomoon:/+open\\?" (symbol-value 'argi)))

(add-hook 'command-line-functions #'neomoon--pair-arg)
(add-hook 'command-line-functions #'neomoon--open-arg)
(advice-add 'server-visit-files :around #'neomoon--pair-visit)

(defun neomoon-pair-buffer ()
  "The buffer an unpaired device starts in."
  (with-current-buffer (get-buffer-create "*Pair this device*")
    (let ((inhibit-read-only t))
      (erase-buffer)
      (insert (propertize "Pair this device\n\n" 'face 'bold)
              "On the desktop, run nm-pair and scan its QR code with the\ncamera: the link opens Neomoon and pairs.  Or type its URL,\ncode and pin here.\n\n")
      (insert-text-button "Pair" 'action (lambda (_) (call-interactively #'neomoon-pair)))
      (insert "\n"))
    (special-mode)
    (current-buffer)))

(cond ((featurep 'nm-boot))             ; the init.el block started it
      ((bound-and-true-p nm-boot-conf)
       (require 'nm-boot)
       (nm-boot))
      ((progn (require 'nm-boot nil t)
              (and (fboundp 'nm-boot-adopt-paired) (nm-boot-adopt-paired)))
       ;; paired already with the old client's key: no QR code
       (nm-boot))
      (t (setq initial-buffer-choice #'neomoon-pair-buffer)))

;;; default.el ends here
