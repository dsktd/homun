;;; nm-boot.el --- A remote client's boot: fetch, verify, load, roll back -*- lexical-binding: t -*-

;; What a device's init.el loads (design/neomoon-next/PLAN.md, "Update that
;; cannot half-load").  It needs Emacs only and nothing of the tree, so it
;; can start a device that holds no file of it yet.
;;
;; The gateway serves the client as one bundle per version: a manifest
;; ("neomoon-bundle 1 VERSION", then a "SHA256 NAME LENGTH" line per file in
;; load order, the order written at build time by `nm-reload-order') and the
;; files, framed.  A version lives in versions/VERSION/ under `nm-boot-dir',
;; whole: `nm-boot-stage' builds it from the files fetched and the files the
;; current version already has, and checks every one against the manifest
;; before the directory gets its name.  `nm-boot-switch' loads the whole set
;; in manifest order, never the changed files alone.  A load that fails
;; loads the good version (the last one that started cleanly) whole again,
;; so what runs is never a mix of two, and says so: in the file `failed',
;; which the settings page shows, and as telemetry to the gateway (P3, P4).
;;
;; `nm-boot' is the start: the current version, else a first fetch.  The
;; gateway is reached with the device key over HTTPS with the pinned CA (a
;; phone, a laptop on the VPN) or with no key over the iroh tunnel, where
;; the connection is the login (docs/iroh-tunnel.md).  `nm-boot-install'
;; writes the block into init.el, before the old client's, and while this
;; client runs the old one's start does nothing; `nm-boot-leave' undoes
;; both.  The update itself, once the client runs, is `nm-remote-update'.

;;; Code:

(require 'subr-x)
(require 'url)
(require 'url-http)
(require 'gnutls)
(require 'nsm)

(defvar nm-boot-conf nil
  "This device's link, a plist the init.el block sets.
:url is the gateway's base URL, :key the device key (none over the
tunnel), :pin the SHA-256 of the proxy's root certificate, :device
the device's name and :code a pairing code not traded in yet.")
(defvar nm-boot-dir (locate-user-emacs-file "nm-remote/")
  "Where the versions, the CA and the pointers current, good and failed live.")
(defvar nm-boot-version nil "The version whose files are loaded, or nil.")
(defvar nm-boot-started nil "Non-nil once a version was loaded and started.")
(defvar nm-boot-get-function #'nm-boot--http
  "Called with (PATH HEADERS INSECURE DATA); the body's bytes, or an error.")
(defvar nm-boot-report-function #'nm-boot--send
  "Called with (TYPE TEXT) to file one telemetry entry at the gateway.")

(defvar url-http-response-status)
(defvar nm-remote-link-url)
(defvar nm-remote-link-key)
(defvar nm-remote-link-ca-file)
(declare-function nm-remote "nm-remote")
(declare-function nm-stop "nm")
(declare-function homun-start "ext:homun-init")

(defconst nm-boot-block
  ";; -*- lexical-binding: t; -*-
;; nm-boot begin: Neomoon's remote client.  Delete this block to remove it.
\(setq nm-boot-conf '%S)
\(let* ((file (locate-user-emacs-file \"nm-remote/nm-boot.el\"))
       (ca (locate-user-emacs-file \"nm-remote/ca.pem\"))
       (url (plist-get nm-boot-conf :url)) (key (plist-get nm-boot-conf :key)))
  (condition-case err
      (progn
        (unless (or (file-exists-p file)
                    (not (or (string-prefix-p \"http:\" url) (file-exists-p ca))))
          (make-directory (file-name-directory file) t)
          (require 'url)
          (require 'gnutls)
          (let ((gnutls-trustfiles (list ca)) (gnutls-verify-error t)
                (url-request-extra-headers (and key (string-prefix-p \"https:\" url) (list (cons \"X-Homun-Key\" key)))))
            (url-copy-file (concat url \"client/boot.el\") file)))
        (load (if (file-exists-p file) file \"nm-boot\") nil t)
        (nm-boot))
    (error (message \"nm-boot: %%s\" (error-message-string err)))))
;; nm-boot end
"
  "The init.el block; its %S is `nm-boot-conf'.
The gateway writes the same text for a tunnel device (bundle.go), and
tests/contract/nm-boot-block.txt holds the two equal.")

;;; Files

(defun nm-boot--file (&rest parts)
  "The file PARTS, joined, under `nm-boot-dir'."
  (expand-file-name (string-join parts "/") nm-boot-dir))

(defun nm-boot--read (file)
  "The bytes of FILE, or nil when it cannot be read."
  (when (file-readable-p file)
    (with-temp-buffer
      (set-buffer-multibyte nil)
      (insert-file-contents-literally file)
      (buffer-string))))

(defun nm-boot--write (file bytes)
  "Make BYTES the content of FILE."
  (make-directory (file-name-directory file) t)
  (let ((coding-system-for-write 'binary)) (write-region bytes nil file nil 'silent)))

(defun nm-boot-pointer (name)
  "The version the pointer NAME (current, good) names, when it is held."
  (let ((v (car (split-string (or (nm-boot--read (nm-boot--file name)) "") "\n"))))
    (and (string-match-p "\\`[0-9a-f]\\{12\\}\\'" v)
         (file-readable-p (nm-boot--file "versions" v "manifest")) v)))

(defun nm-boot-failed ()
  "The last failure as (VERSION . TEXT), or nil; VERSION may be empty."
  (when-let* ((text (nm-boot--read (nm-boot--file "failed")))
              (lines (split-string (decode-coding-string text 'utf-8) "\n")))
    (cons (car lines) (string-join (cdr lines) "\n"))))

;;; The manifest and the frames

(defconst nm-boot--line
  "\\([0-9a-f]\\{64\\}\\) \\([A-Za-z0-9_-][A-Za-z0-9._-]*\\.el\\) \\([0-9]+\\)\n"
  "A file's line in a manifest and before its body in the bundle.")

(defun nm-boot-manifest (text)
  "TEXT, a bundle's manifest, as (VERSION (SHA NAME LENGTH)...).
An error when it is none or does not match the version it names."
  (unless (string-match "\\`neomoon-bundle 1 \\([0-9a-f]\\{12\\}\\)\n" text)
    (error "The gateway sent no bundle manifest"))
  (let* ((version (match-string 1 text)) (start (match-end 0)) (pos start) entries)
    (while (eq pos (string-match nm-boot--line text pos))
      (push (list (match-string 1 text) (match-string 2 text)
                  (string-to-number (match-string 3 text)))
            entries)
      (setq pos (match-end 0)))
    (unless (and entries (= pos (length text))
                 (string-prefix-p version (secure-hash 'sha256 (substring text start))))
      (error "The manifest does not match its version %s" version))
    (cons version (nreverse entries))))

(defun nm-boot-frames (bytes)
  "The files framed in BYTES as (NAME SHA . BODY), each checked against its hash."
  (let ((pos 0) out)
    (while (eq pos (string-match nm-boot--line bytes pos))
      (let* ((sum (match-string 1 bytes)) (name (match-string 2 bytes))
             (start (match-end 0))
             (end (+ start (string-to-number (match-string 3 bytes))))
             (body (and (<= end (length bytes)) (substring bytes start end))))
        (unless (equal sum (and body (secure-hash 'sha256 body)))
          (error "%s does not match its hash" name))
        (push (cons name (cons sum body)) out)
        (setq pos (1+ end))))
    out))

(defun nm-boot--held (sum name)
  "The bytes of the current version's file NAME when their hash is SUM."
  (when-let* ((current (nm-boot-pointer "current"))
              (body (nm-boot--read (nm-boot--file "versions" current name))))
    (and (equal sum (secure-hash 'sha256 body)) body)))

(defun nm-boot-missing (manifest)
  "The names of MANIFEST's files the current version does not hold."
  (delq nil (mapcar (lambda (e) (unless (nm-boot--held (car e) (nth 1 e)) (nth 1 e)))
                    (cdr manifest))))

(defun nm-boot-stage (text bytes)
  "Write the version of the manifest TEXT and return its name.
BYTES are the framed files fetched for it, or nil; every other file
comes from the current version.  Each file is checked against the
manifest, and the directory gets its name only when all are there."
  (let* ((manifest (nm-boot-manifest text)) (version (car manifest))
         (dir (nm-boot--file "versions" version)) (tmp (concat dir ".tmp"))
         (frames (and bytes (nm-boot-frames bytes))))
    (delete-directory tmp t)
    (pcase-dolist (`(,sum ,name ,_) (cdr manifest))
      (let ((frame (cdr (assoc name frames))))
        (nm-boot--write (expand-file-name name tmp)
                        (or (and (equal sum (car frame)) (cdr frame))
                            (nm-boot--held sum name)
                            (error "%s of version %s was not fetched" name version)))))
    (nm-boot--write (expand-file-name "manifest" tmp) text)
    (unless (equal version (nm-boot-pointer "current"))
      (delete-directory dir t)
      (rename-file tmp dir))
    (delete-directory tmp t)
    version))

;;; Loading a version

(defun nm-boot-load (version)
  "Load every file of VERSION, in its manifest's order."
  (let* ((dir (nm-boot--file "versions" version))
         (manifest (nm-boot-manifest (or (nm-boot--read (expand-file-name "manifest" dir))
                                         (error "Version %s is not held" version))))
         (all (nm-boot--file "versions")))
    (setq load-path (cons dir (seq-remove (lambda (d) (string-prefix-p all (expand-file-name d)))
                                          load-path)))
    (pcase-dolist (`(,_ ,name ,_) (cdr manifest))
      (unless (string-match-p "\\`\\(evil\\|goto-chg\\)" name) ; libraries: load-path only
        (load (expand-file-name name dir) nil t t)))
    (setq nm-boot-version version)))

(defun nm-boot--launch ()
  "Start the client that is loaded on this device's link."
  (let ((url (plist-get nm-boot-conf :url)))
    (setq nm-remote-link-url url
          nm-remote-link-key (or (plist-get nm-boot-conf :key) "tunnel")
          nm-remote-link-ca-file (and (string-prefix-p "https:" url) (nm-boot--file "ca.pem")))
    (nm-remote)))

(defvar nm-boot--trace nil "The backtrace of the last error `nm-boot--try' caught.")

(defun nm-boot--try (version start)
  "Load VERSION whole and, with START, start it.  Nil or the error's text.
The error and its backtrace are left in `nm-boot--trace'."
  (setq nm-boot--trace nil)
  (condition-case err
      (handler-bind ((error (lambda (e)
                              (unless nm-boot--trace
                                (setq nm-boot--trace
                                      (concat (format "%S\n" e)
                                              (with-output-to-string (backtrace))))))))
        (nm-boot-load version)
        (when start (nm-boot--launch))
        (nm-boot--write (nm-boot--file "current") version)
        nil)
    (error (error-message-string err))))

(defun nm-boot--fail (version text)
  "Say that VERSION failed with TEXT: the file `failed', a message, telemetry."
  (nm-boot--write (nm-boot--file "failed")
                  (encode-coding-string (concat version "\n" text) 'utf-8))
  (message "nm-boot: %s" text)
  (ignore-errors
    (funcall nm-boot-report-function "error"
             (concat "nm-boot: " text (and nm-boot--trace (concat "\n" nm-boot--trace))))))

(defun nm-boot-switch (version &optional start)
  "Run VERSION: load it whole and, with START, start the client.
When that fails the good version is loaded whole again (and started
with START) and the failure is said.  The version that runs after
it, or nil when none does."
  (let ((why (nm-boot--try version start)) (good (nm-boot-pointer "good")))
    (cond ((null why) version)
          ((and good (not (equal good version)) (null (nm-boot--try good start)))
           (nm-boot--fail version (format "version %s failed (%s); version %s runs again"
                                          version why good))
           good)
          (t (nm-boot--fail version (format "version %s failed (%s); no good version to go back to"
                                            version why))
             nil))))

;;; Loading a version into the running client

(defvar nm-boot-live-hook nil
  "Run after a live update loaded: what a view needs to draw from the new code.")
(declare-function nm-reload--redraw "nm-reload")
(declare-function nm-reload-snapshot "nm-reload")

(defun nm-boot--library-p (name)
  "Non-nil when the bundle file NAME is a library, only put on the load-path."
  (string-match-p "\\`\\(evil\\|goto-chg\\)" name))

(defun nm-boot-live (text bytes)
  "Stage the version of manifest TEXT (BYTES: its fetched files), load it live.
Only the files that differ from the running version are loaded, in the
new manifest's order, with no restart; then the views redraw and
`nm-boot-live-hook' runs.  The result is reported as telemetry.  A load
that fails is reported, the files it changed are loaded again from the
running version and the new version is never made current: the next
start takes the good one.  The new version's name, or nil."
  (let* ((old nm-boot-version) (new (nm-boot-stage text bytes))
         (was (and old (cdr (nm-boot-manifest
                             (or (nm-boot--read (nm-boot--file "versions" old "manifest")) "")))))
         (changed (seq-filter (lambda (e) (and (not (nm-boot--library-p (nth 1 e)))
                                               (not (member (list (car e) (nth 1 e))
                                                            (mapcar #'butlast was)))))
                              (cdr (nm-boot-manifest text))))
         (names (mapcar (lambda (e) (nth 1 e)) changed))
         (why (progn (setq nm-boot--trace nil)
                     (nm-boot--live-load new names))))
    (cond ((null why)
           (nm-boot--write (nm-boot--file "current") new)
           (setq nm-boot-version new)
           (nm-boot-promote)
           (ignore-errors (nm-reload--redraw) (nm-reload-snapshot))
           (run-hook-with-args 'nm-boot-live-hook new)
           (nm-boot--live-say (format "live update %s→%s: %d files, no errors" old new (length names)))
           new)
          (t (when old (nm-boot--live-load old names))
             (nm-boot--live-say (format "live update %s→%s: %d files, error: %s; stays on %s"
                                        old new (length names) why old)
                                "error")
             nil))))

(defun nm-boot--live-load (version names)
  "Load NAMES of VERSION in order, with its directory first on the load-path.
Nil, or the text of the error that stopped it."
  (let ((dir (nm-boot--file "versions" version)))
    (when (file-directory-p dir)
      (setq load-path (cons dir (remove dir load-path)))
      (condition-case err
          (handler-bind ((error (lambda (e)
                                  (unless nm-boot--trace
                                    (setq nm-boot--trace
                                          (concat (format "%S\n" e)
                                                  (with-output-to-string (backtrace))))))))
            (dolist (name names) (load (expand-file-name name dir) nil t t))
            nil)
        (error (error-message-string err))))))

(defun nm-boot--live-say (text &optional type)
  "Message TEXT and file it as telemetry of TYPE (upgrade)."
  (message "nm-boot: %s" text)
  (ignore-errors
    (funcall nm-boot-report-function (or type "upgrade")
             (concat text (and nm-boot--trace (concat "\n" nm-boot--trace))))))

(defun nm-boot-promote ()
  "The current version started cleanly: make it the good one.
Its nm-boot.el becomes the file init.el loads, the other versions
are deleted, and a failure of an earlier version is forgotten."
  (let ((version (nm-boot-pointer "current")) (all (nm-boot--file "versions")))
    (unless (equal version (nm-boot-pointer "good"))
      (nm-boot--write (nm-boot--file "good") version)
      (delete-file (nm-boot--file "failed")))
    (copy-file (nm-boot--file "versions" version "nm-boot.el") (nm-boot--file "nm-boot.el") t)
    (dolist (d (directory-files all nil "\\`[0-9a-f]"))
      (unless (equal d version) (delete-directory (expand-file-name d all) t)))))

;;; The gateway, before the client is loaded

(defun nm-boot--request (path headers insecure data fn)
  "Call FN with the URL of PATH at the gateway, set up for one request.
HEADERS, INSECURE and DATA are as for `nm-boot--http'."
  (let* ((key (plist-get nm-boot-conf :key))
         (gnutls-trustfiles (and (not insecure) (list (nm-boot--file "ca.pem"))))
         (gnutls-verify-error (not insecure))
         (network-security-level (if insecure 'low 'high))
         (nsm-noninteractive (not insecure)) (nsm-settings-file (make-temp-file "nm-nsm"))
         (nsm-permanent-host-settings nil) (nsm-temporary-host-settings nil)
         (url-http-attempt-keepalives nil)
         (url-request-method (if data "POST" "GET")) (url-request-data data)
         (url-request-extra-headers
          (append headers (and key `(("X-Homun-Key" . ,key)))
                  (and data '(("Content-Type" . "application/json"))))))
    (funcall fn (concat (plist-get nm-boot-conf :url) path))))

(defvar nm-boot-quick 5
  "Seconds the manifest may take when a start only asks whether there is news.")
(defvar nm-boot--limit nil "When non-nil, the seconds any answer may take.")

(defun nm-boot-wait (path)
  "Seconds the answer to PATH may take: ten minutes for the bundle's files."
  (cond (nm-boot--limit)
        ((string-match-p "\\`client/bundle\\(\\?\\|\\'\\)" path) 600)
        (t 60)))

(defun nm-boot--http (path &optional headers insecure data)
  "The body of PATH at the gateway, as bytes; POST when DATA.
Only the pinned CA is trusted; INSECURE trusts any, for the pin's check.
The whole answer has a minute, the files ten: an iroh relay is slow."
  (let ((buf (condition-case err
                 (nm-boot--request path headers insecure data
                                   (lambda (url)
                                     (url-retrieve-synchronously
                                      url t t (nm-boot-wait path))))
               (error (error "Cannot reach the gateway: %s" (error-message-string err))))))
    (unless buf (error "Cannot reach the gateway (down, offline or not the pinned certificate)"))
    (with-current-buffer buf
      (unwind-protect
          (progn
            (goto-char (point-min))
            (re-search-forward "\r?\n\r?\n" nil t)
            (unless (eql url-http-response-status 200)
              (error "The gateway answered %s: %s" url-http-response-status
                     (string-trim (buffer-substring (point) (min (point-max) (+ (point) 200))))))
            (buffer-substring (point) (point-max)))
        (when-let* ((p (get-buffer-process buf)))
          (set-process-query-on-exit-flag p nil)
          (delete-process p))
        (kill-buffer buf)))))

(defun nm-boot--send (type text)
  "File a telemetry entry of TYPE with TEXT at the gateway, without waiting."
  (nm-boot--request
   "act" nil nil
   (encode-coding-string
    (json-serialize
     `((id . ,(format "nmb-%x-%d" (floor (float-time)) (random 100000)))
       (ts . ,(floor (float-time))) (kind . "telemetry")
       (args . ((type . ,type) (text . ,text)))))
    'utf-8)
   (lambda (url)
     (url-retrieve url (lambda (&rest _) (kill-buffer (current-buffer))) nil t t))))

(defun nm-boot--pin (pem)
  "The SHA-256 of the certificate PEM, as the pairing gives it."
  (ignore-errors
    (secure-hash 'sha256 (base64-decode-string
                          (replace-regexp-in-string "-----[^-]+-----\\|\n\\|\r" "" pem)))))

(defun nm-boot--prepare ()
  "Hold the pinned CA (HTTPS only) and trade a pairing code for the key."
  (let ((ca (nm-boot--file "ca.pem")) (pin (plist-get nm-boot-conf :pin))
        (code (plist-get nm-boot-conf :code)))
    (when (and (string-prefix-p "https:" (plist-get nm-boot-conf :url))
               (not (equal pin (nm-boot--pin (or (nm-boot--read ca) "")))))
      (let ((pem (funcall nm-boot-get-function "ca.crt"
                          (and code `(("X-Homun-Pair" . ,(car (split-string code "\\.")))))
                          t)))
        (unless (equal pin (nm-boot--pin pem))
          (error "The gateway's certificate is not the pinned one: pair again"))
        (nm-boot--write ca pem)))
    (when code
      (let ((reply (json-parse-string
                    (decode-coding-string
                     (funcall nm-boot-get-function "pair" nil nil
                              (json-serialize `((code . ,code))))
                     'utf-8)
                    :object-type 'alist)))
        (nm-boot-install (list :url (plist-get nm-boot-conf :url) :key (alist-get 'key reply)
                               :pin pin :device (plist-get nm-boot-conf :device)))))))

(defun nm-boot-fetch (&optional quick)
  "Fetch the gateway's version, blocking, and stage it; its name.
With QUICK the manifest has only `nm-boot-quick' seconds."
  (let* ((text (let ((nm-boot--limit (and quick nm-boot-quick)))
                 (funcall nm-boot-get-function "client/bundle/manifest")))
         (missing (nm-boot-missing (nm-boot-manifest text))))
    (nm-boot-stage text (and missing
                             (funcall nm-boot-get-function
                                      (if (nm-boot-pointer "current")
                                          (concat "client/bundle?files=" (string-join missing ","))
                                        "client/bundle"))))))

;;; init.el

(defun nm-boot--old-off (&rest _)
  "What the old client's start does while this client runs: nothing."
  nil)

(defun nm-boot--init (&optional block)
  "Take this client's block out of init.el and, with BLOCK, put that in.
It goes before the old client's block, so it runs first."
  (let ((init (or user-init-file (locate-user-emacs-file "init.el"))))
    (with-temp-buffer
      (when (file-exists-p init) (insert-file-contents init))
      (when (re-search-forward "^;; nm-boot begin" nil t)
        (delete-region (match-beginning 0)
                       (if (re-search-forward "^;; nm-boot end\n?" nil t) (point) (point-max))))
      (when block
        (goto-char (point-min))
        (if (re-search-forward "^;; homun begin" nil t) (goto-char (match-beginning 0))
          (goto-char (point-max))
          (unless (bolp) (insert "\n")))
        ;; the block opens with the cookie, which counts only as the file's first line
        (insert (if (bobp) block (substring block (1+ (string-search "\n" block))))))
      (let ((coding-system-for-write 'utf-8-unix)) (write-region nil nil init nil 'silent)))))

(defun nm-boot-install (conf)
  "Make CONF this device's link and write the block with it into init.el."
  (setq nm-boot-conf conf)
  (nm-boot--init (format nm-boot-block conf)))

(defun nm-boot-adopt (url key device ca-file)
  "Install with the link the old client has: URL, KEY, DEVICE and CA-FILE.
The certificate the old client trusts becomes the pinned one."
  (let ((pem (or (nm-boot--read ca-file) (error "No certificate in %s" ca-file))))
    (nm-boot--write (nm-boot--file "ca.pem") pem)
    (nm-boot-install (list :url url :key key :pin (nm-boot--pin pem) :device device))))

;; The old client keeps its link as `homun-conf' in init.el and the
;; certificate it trusts in `neomoon-dir'.  A device that holds a key the
;; gateway already trusts needs no pairing: the new client takes that link.
(defvar homun-conf)
(defvar neomoon-dir)

(defun nm-boot-adopt-paired ()
  "Take the old client's link when it holds a device key; non-nil if taken.
Only a link with an address and a key counts: one that waits for a
pairing code is left to the pairing.  The gateway still checks the key
at every request, so no device gains access it did not have."
  (let* ((old (and (boundp 'homun-conf) homun-conf))
         (url (plist-get old :url)) (key (plist-get old :key))
         (device (or (plist-get old :device) (system-name)))
         (ca (and (boundp 'neomoon-dir) neomoon-dir
                  (expand-file-name "ca.pem" neomoon-dir))))
    (when (and (stringp url) (stringp key) (not (string-empty-p key))
               (not (plist-get old :code)))
      (cond ((not (string-prefix-p "https:" url))
             (nm-boot-install (list :url url :key key :device device))
             t)
            ((and ca (file-readable-p ca))
             (nm-boot-adopt url key device ca)
             t)))))

(defun nm-boot-old-client-p ()
  "Non-nil when the old client's block was read from init.el in this Emacs."
  (fboundp 'homun-start))

(defun nm-boot-uninstall ()
  "Take the block out of init.el and let the old client's start work again."
  (nm-boot--init)
  (advice-remove 'homun-start #'nm-boot--old-off))

(defun nm-boot-leave ()
  "Go back to the old client, now and at every start.
The block leaves init.el, this client stops (the frame goes back to
the old one where it runs) and the old one starts where it does not."
  (interactive)
  (nm-boot-uninstall)
  (when (and nm-boot-started (fboundp 'nm-stop)) (nm-stop))
  (setq nm-boot-started nil)
  (when (and (nm-boot-old-client-p) (not (featurep 'claude-remote))) (homun-start)))

;;; The start

(defun nm-boot ()
  "Start the remote client; the version that runs, or nil.
The current version is loaded whole, the good one when that fails;
a device with no version fetches one first.  While it runs, the old
client's start in init.el does nothing; when nothing starts, the
old client starts as before and the failure is said."
  (interactive)
  (condition-case err
      (let* ((held (nm-boot-pointer "current"))
             (version (progn
                        (unless (and held (not (plist-get nm-boot-conf :code)))
                          (nm-boot--prepare))
                        ;; the served version wins when the gateway answers; offline keeps the held one
                        (or (and held (ignore-errors (nm-boot-fetch t))) held (nm-boot-fetch))))
             (runs (nm-boot-switch version t)))
        (unless runs
          ;; nothing runs: the gateway may serve a version that does
          (let ((served (ignore-errors (nm-boot-fetch))))
            (when (and served (not (equal served version)))
              (setq version served runs (nm-boot-switch served t)))))
        (when runs
          (setq nm-boot-started t)
          (when (equal runs version) (nm-boot-promote))
          (advice-add 'homun-start :override #'nm-boot--old-off))
        runs)
    (error (nm-boot--fail "" (format "no start: %s" (error-message-string err)))
           nil)))

(provide 'nm-boot)
;;; nm-boot.el ends here
