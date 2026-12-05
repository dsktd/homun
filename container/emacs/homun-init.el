;; homun begin -*- lexical-binding: t -*-: the phone's start-up block.  Written into init.el by the pairing line, which also
;; replaces it when you pair again.  It needs only Emacs and never depends on the files it fetches: it starts
;; Neomoon at once from the Elisp cached in ~/.emacs.d/homun/, then asks the gateway (pinned CA) what changed
;; and fetches only that.  With no cache it fetches everything first.  A start that fails fetches again, then
;; goes back to good/, the last cache that started cleanly.  M-x homun-update refetches and reloads; M-x
;; homun-repair wipes the files first.  Delete this block to unpair.
(require 'cl-lib)
(require 'url)
(require 'url-http)
(require 'gnutls)
(require 'nsm)
(defvar homun-conf)
(defvar url-http-response-status)
(defvar claude-remote-url)
(defvar claude-remote-key)
(defvar claude-remote-device)
(defvar claude-remote-ca-file)
(declare-function claude-remote-start "claude-remote")
(declare-function claude-remote-stop "claude-remote")
(declare-function homun-remote-start "claude-remote")
(setq homun-conf nil)
(defvar neomoon-version nil "Short hash of the manifest last fetched.")
(defvaralias 'homun-dir 'neomoon-dir)
(defvar neomoon-dir (locate-user-emacs-file "homun/"))

(defun neomoon--text (body) (decode-coding-string body 'utf-8))

(defun neomoon--get (path &optional headers insecure data timeout)
  "PATH of the gateway, as the raw body.  Trusts the pinned CA only; INSECURE: any,
for the pin check.  TIMEOUT: seconds for the whole answer, 30 when nil."
  (let* ((key (plist-get homun-conf :key))
         (gnutls-trustfiles (and (not insecure) (list (expand-file-name "ca.pem" homun-dir))))
         (gnutls-verify-error (not insecure)) (network-security-level (if insecure 'low 'high))
         (nsm-noninteractive (not insecure)) (nsm-settings-file (make-temp-file "nsm"))
         (nsm-permanent-host-settings nil) (nsm-temporary-host-settings nil) (url-http-attempt-keepalives nil)
         (url-request-method (if data "POST" "GET")) (url-request-data data)
         (url-request-extra-headers (append headers (and key `(("X-Homun-Key" . ,key))) (and data '(("Content-Type" . "application/json")))))
         (buf (condition-case e (url-retrieve-synchronously (concat (plist-get homun-conf :url) path) t t (or timeout 30))
                (error (error "can't reach the gateway: %s" (error-message-string e))))))
    (unless buf (error "can't reach the gateway (down, offline, or a certificate that is not the pinned one)"))
    (with-current-buffer buf
      (unwind-protect
          (let ((code url-http-response-status))
            (goto-char (point-min))
            (re-search-forward "\r?\n\r?\n" nil t)
            (unless (eql code 200) (user-error "gateway answered %s: %s" code (string-trim (neomoon--text (buffer-substring (point) (point-max))))))
            (buffer-substring (point) (point-max)))
        (when-let* ((p (get-buffer-process buf))) (set-process-query-on-exit-flag p nil) (delete-process p))
        (kill-buffer buf)))))

(defun neomoon--get-async (path callback)
  "GET PATH of the gateway without blocking; call CALLBACK with (OK BODY): OK
non-nil and the raw body, or nil and the reason."
  (let* ((key (plist-get homun-conf :key))
         (gnutls-trustfiles (list (expand-file-name "ca.pem" homun-dir)))
         (gnutls-verify-error t) (network-security-level 'high)
         (nsm-noninteractive t) (nsm-settings-file (make-temp-file "nsm"))
         (nsm-permanent-host-settings nil) (nsm-temporary-host-settings nil) (url-http-attempt-keepalives nil)
         (url-request-method "GET")
         (url-request-extra-headers (and key `(("X-Homun-Key" . ,key)))))
    (condition-case e
        (url-retrieve
         (concat (plist-get homun-conf :url) path)
         (lambda (status)
           (let ((buf (current-buffer)) (reply
                  (condition-case e
                      (cond ((plist-get status :error) (list nil (format "can't reach the gateway: %S" (plist-get status :error))))
                            ((not (eql url-http-response-status 200)) (list nil (format "gateway answered %s" url-http-response-status)))
                            (t (goto-char (point-min)) (re-search-forward "\r?\n\r?\n" nil t)
                               (list t (buffer-substring (point) (point-max)))))
                    (error (list nil (error-message-string e))))))
             (when-let* ((p (get-buffer-process buf))) (set-process-query-on-exit-flag p nil) (delete-process p))
             (kill-buffer buf)
             (apply callback reply)))
         nil t t)
      (error (funcall callback nil (error-message-string e))))))

(defun neomoon--write (file body)
  (make-directory (file-name-directory file) t)
  (let ((coding-system-for-write 'binary)) (write-region body nil file nil 'silent)))

(defun neomoon--sha (file)
  (with-temp-buffer (set-buffer-multibyte nil) (insert-file-contents-literally file) (secure-hash 'sha256 (current-buffer))))

(defun neomoon--save ()
  "Keep `homun-conf' in init.el."
  (let ((init (or user-init-file (locate-user-emacs-file "init.el"))))
    (with-temp-buffer
      (insert-file-contents init)
      (when (re-search-forward "^(setq homun-conf .*$" nil t)
        (replace-match (format "(setq homun-conf '%S)" homun-conf) t t)
        (write-region nil nil init nil 'silent)))))

(defun neomoon--pem-pin (pem)
  (secure-hash 'sha256 (base64-decode-string (replace-regexp-in-string "-----[^-]+-----\\|\n\\|\r" "" pem))))

(defun neomoon--ca ()
  "Fetch the gateway's root certificate into ca.pem, if it is the pinned one."
  (let* ((code (plist-get homun-conf :code))
         (pem (neomoon--text (neomoon--get "ca.crt" (and code `(("X-Homun-Pair" . ,(car (split-string code "\\."))))) t))))
    (unless (equal (plist-get homun-conf :pin) (neomoon--pem-pin pem))
      (user-error "the gateway's certificate is not the pinned one"))
    (neomoon--write (expand-file-name "ca.pem" homun-dir) pem)))

(defun neomoon--pair ()
  "Trade the pairing code in `homun-conf' for a device key, once."
  (let ((key (plist-get (json-parse-string
                         (neomoon--text (neomoon--get "pair" nil nil (json-serialize (list :code (plist-get homun-conf :code)))))
                         :object-type 'plist)
                        :key)))
    (setq homun-conf (list :url (plist-get homun-conf :url) :key key :pin (plist-get homun-conf :pin)
                           :device (plist-get homun-conf :device)))
    (neomoon--save)))

(defun neomoon--frames (all)
  "The (SHA NAME BODY) frames of ALL, the body of GET /client, each checked
against its hash."
  (let ((pos 0) out)
    (while (and (< pos (length all))
                (eq pos (string-match "\\([0-9a-f]\\{64\\}\\) \\([A-Za-z0-9_-][A-Za-z0-9._-]*\\.el\\) \\([0-9]+\\)\n" all pos)))
      (let* ((sum (match-string 1 all)) (name (match-string 2 all)) (start (match-end 0))
             (end (+ start (string-to-number (match-string 3 all))))
             (body (substring all start end)))
        (unless (equal sum (secure-hash 'sha256 body)) (error "%s does not match its hash" name))
        (push (list sum name body) out)
        (setq pos (1+ end))))
    (nreverse out)))

(defalias 'homun-sync #'neomoon-sync)
(defun neomoon-sync ()
  "Fetch the gateway's files (one request) and write those that differ from the
cache; the names written."
  (let* ((all (neomoon--get "client" nil nil nil 600)) (frames (neomoon--frames all)) written)
    (unless frames (error "the gateway sent no files"))
    (pcase-dolist (`(,sum ,name ,body) frames)
      (let ((file (expand-file-name name homun-dir)))
        (unless (and (file-readable-p file) (equal sum (neomoon--sha file)))
          (neomoon--write file body)
          (push name written))))
    (dolist (f (directory-files homun-dir nil "\\.elc?\\'"))
      (unless (member f (mapcar #'cadr frames)) (delete-file (expand-file-name f homun-dir))))
    (setq neomoon-version (substring (secure-hash 'sha256 all) 0 8))
    written))

(defconst neomoon--el-re "\\`[^.].*\\.el\\'"
  "The Elisp files of the cache: a dot-file (a stray .dir-locals.el) is not code.")

(defun neomoon--wipe ()
  (dolist (f (directory-files homun-dir t "\\.elc?\\'")) (delete-file f)))

;; The last cache that started cleanly is kept in good/: a bad push never leaves the phone without code.
(defun neomoon--good-dir () (expand-file-name "good/" homun-dir))

(defun neomoon--copy-set (from to)
  "Make the .el files of directory TO those of FROM; a file of the same size
and time is not copied again."
  (make-directory to t)
  (let ((names (directory-files from nil neomoon--el-re)))
    (dolist (f (directory-files to nil "\\.elc?\\'"))
      (unless (member f names) (delete-file (expand-file-name f to))))
    (dolist (f names)
      (let ((a (file-attributes (expand-file-name f from))) (b (file-attributes (expand-file-name f to))))
        (unless (and b (eql (file-attribute-size a) (file-attribute-size b))
                     (time-equal-p (file-attribute-modification-time a) (file-attribute-modification-time b)))
          (copy-file (expand-file-name f from) (expand-file-name f to) t t))))))

(defun neomoon--promote () (neomoon--copy-set homun-dir (neomoon--good-dir)))
(defun neomoon--restore () (neomoon--copy-set (neomoon--good-dir) homun-dir))

;; A file the start itself needs: a change to it is not loaded behind a running start.
(defconst neomoon--needs '("claude-remote.el"))

(defun neomoon--manifest (text)
  "The (SHA NAME LENGTH) lines of TEXT, the body of GET /client/manifest."
  (let ((pos 0) out)
    (while (string-match "\\([0-9a-f]\\{64\\}\\) \\([A-Za-z0-9_-][A-Za-z0-9._-]*\\.el\\) \\([0-9]+\\)\n" text pos)
      (push (list (match-string 1 text) (match-string 2 text) (string-to-number (match-string 3 text))) out)
      (setq pos (match-end 0)))
    (nreverse out)))

(defun neomoon--plan (entries)
  "(CHANGED . REMOVED): the names of manifest ENTRIES that differ from the
cache, and the cached ones the manifest lacks."
  (cons (delq nil (mapcar (lambda (e)
                            (let ((file (expand-file-name (nth 1 e) homun-dir)))
                              (unless (and (file-readable-p file) (equal (car e) (neomoon--sha file))) (nth 1 e))))
                          entries))
        (cl-remove-if (lambda (f) (assoc f (mapcar #'cdr entries)))
                      (directory-files homun-dir nil "\\.elc?\\'"))))

(declare-function neomoon-struct-shapes "neomoon-structs")
(defun neomoon--shapes (names)
  "The struct shapes of the cached files NAMES, before they load."
  (when (require 'neomoon-structs nil t)
    (neomoon-struct-shapes (mapcar (lambda (f) (expand-file-name f homun-dir)) names))))

(defun neomoon--struct-report (shapes)
  (when (fboundp 'neomoon-struct-report) (neomoon-struct-report shapes)))

(defun neomoon--apply(text entries changed removed body &optional loader)
  "Write the fetched BODY (the frames of CHANGED, or nil), drop REMOVED, load.
The number of files changed or removed."
  (when changed
    (dolist (frame (neomoon--frames body))
      (unless (equal (car frame) (car (cl-find (cadr frame) entries :key #'cadr :test #'equal)))
        (error "%s is not the file of the manifest" (cadr frame)))
      (neomoon--write (expand-file-name (cadr frame) homun-dir) (nth 2 frame))))
  (dolist (f removed) (delete-file (expand-file-name f homun-dir)))
  (setq neomoon-version (substring (secure-hash 'sha256 text) 0 8))
  (condition-case err
      (if loader (funcall loader changed)
        (let ((shapes (neomoon--shapes changed)))
          (dolist (f changed) (load (expand-file-name f homun-dir) nil t))
          (neomoon--struct-report shapes)))
    (error (neomoon--restore) (signal (car err) (cdr err))))
  (+ (length changed) (length removed)))

(defun neomoon--delta (done &optional loader)
  "Bring the cache up to the gateway's manifest without blocking Emacs,
fetching only the files that differ, and load them.  Then call DONE with
(RESULT ERROR): RESULT the number of files changed or removed, `incompatible'
when a file the start needs changed (nothing was written), or `old-gateway'
when it has no manifest; ERROR the message of a failure."
  (let ((fail (lambda (msg) (funcall done nil msg))))
    (neomoon--get-async
     "client/manifest"
     (lambda (ok body)
       (condition-case err
           (cond
            ((not ok) (if (string-prefix-p "gateway answered" body) (funcall done 'old-gateway nil) (funcall fail body)))
            (t (let* ((text (neomoon--text body)) (entries (neomoon--manifest text))
                      (plan (neomoon--plan entries)) (changed (car plan)) (removed (cdr plan)))
                 (unless entries (error "the gateway sent no files"))
                 (cond
                  ((cl-intersection changed neomoon--needs :test #'equal) (funcall done 'incompatible nil))
                  ((null changed) (funcall done (neomoon--apply text entries nil removed nil loader) nil))
                  (t (neomoon--get-async
                      (concat "client?files=" (mapconcat #'identity changed ","))
                      (lambda (ok2 body2)
                        (condition-case err2
                            (if ok2 (funcall done (neomoon--apply text entries changed removed body2 loader) nil)
                              (funcall fail body2))
                          (error (funcall fail (error-message-string err2)))))))))))
         (error (funcall fail (error-message-string err))))))))

;; A pushed upgrade must not run inside the stream filter: fetch it
;; asynchronously, then load one file per timer slice.
(defvar neomoon-load-slice 0.03
  "Seconds of top-level forms `neomoon--load-sliced' evaluates before it yields.")

(defun neomoon--load-sliced (file next)
  "Load FILE like `load', but a slice of `neomoon-load-slice' seconds at a time,
so no timer holds the phone for the whole file (the biggest took 1.7 s).  Call
NEXT with nil, or with the error text, when it is done."
  (let ((buf (generate-new-buffer " *neomoon-load*" t)))
    (condition-case e (with-current-buffer buf (insert-file-contents file))
      (error (kill-buffer buf) (funcall next (error-message-string e)) (setq buf nil)))
    (when buf
      (named-let slice ()
        (let ((deadline (+ (float-time) neomoon-load-slice)) (load-file-name file)
              (load-in-progress t) err done)
          (condition-case e
              (while (not (or done (> (float-time) deadline)))
                (let ((form (condition-case nil (read buf) (end-of-file (setq done t) nil))))
                  (unless done (eval form t))))
            (error (setq err (error-message-string e) done t)))
          (cond (done (kill-buffer buf) (funcall next err))
                (t (run-at-time 0.01 nil #'slice))))))))

(defun neomoon-update-async (done)
  "Update like `neomoon-update' without blocking: fetch asynchronously, load one
file per timer slice, then call DONE with (COUNT ERROR).  A change the start
needs, or a gateway without manifest, falls back to a deferred `neomoon-update'."
  (let (pending shapes)
    (neomoon--delta
     (lambda (n msg)
       (run-at-time
        0 nil
        (lambda ()
          (cond
           (msg (funcall done nil msg))
           ((memq n '(incompatible old-gateway))
            (condition-case err (progn (neomoon-update) (funcall done nil nil))
              (error (funcall done nil (error-message-string err)))))
           (t (let (err)
                (named-let step ()
                  (if (and pending (not err))
                      (neomoon--load-sliced
                       (expand-file-name (pop pending) homun-dir)
                       (lambda (e) (setq err e) (run-at-time 0.05 nil #'step)))
                    (neomoon--struct-report shapes)
                    (funcall done n err)))))))))
     (lambda (changed) (setq shapes (neomoon--shapes changed) pending (copy-sequence changed))))))

(defvar neomoon-update-state nil
  "The last check: (:changed N :gateway VERSION :start BOOL :error MESSAGE
:files NAMES :subjects COMMIT-SUBJECTS :checked TIME :updated TIME), times in
float seconds; :files and :subjects name what an available update changes.
Nil before any.  The phone's Update button and dialog read it.")
(defvar neomoon-update-state-hook nil "Run after `neomoon-update-state' changes.")

(defun neomoon--updated ()
  "When the cache last changed (the newest file's time, float seconds), or nil."
  (let ((times (mapcar (lambda (f) (float-time (file-attribute-modification-time (file-attributes f))))
                       (directory-files neomoon-dir t neomoon--el-re))))
    (and times (apply #'max times))))

(defun neomoon--state-set (&rest state)
  "Set `neomoon-update-state' to STATE plus :checked and :updated (times)."
  (setq neomoon-update-state (append state (list :checked (float-time) :updated (neomoon--updated))))
  (run-hooks 'neomoon-update-state-hook))

(defun neomoon--changes (state names)
  "Ask the gateway for the commit subjects touching NAMES and add them to STATE
as :subjects.  An old gateway or a failure leaves the file names."
  (neomoon--get-async
   (concat "client/changes?files=" (mapconcat #'identity names ",")
           (let ((since (neomoon--updated))) (and since (format "&since=%d" (floor since)))))
   (lambda (ok body)
     (ignore-errors
       (when ok
         (let ((subjects (append (plist-get (json-parse-string (neomoon--text body) :object-type 'plist) :subjects) nil)))
           (when (and subjects (equal (plist-get neomoon-update-state :gateway) (plist-get state :gateway)))
             (apply #'neomoon--state-set (append state (list :subjects subjects))))))))))

(defun neomoon--check (done)
  "Ask the gateway for its manifest without blocking and set `neomoon-update-state'
from it, changing nothing (:took: its round trip); then call DONE."
  (let ((t0 (float-time)))
  (neomoon--get-async "client/manifest"
   (lambda (ok body)
     (condition-case err
         (if (not ok) (neomoon--state-set :error body)
           (let* ((text (neomoon--text body)) (plan (neomoon--plan (neomoon--manifest text)))
                  (files (append (car plan) (cdr plan)))
                  (state (list :took (- (float-time) t0) :changed (length files)
                               :gateway (substring (secure-hash 'sha256 text) 0 8)
                               :start (and (cl-intersection (car plan) neomoon--needs :test #'equal) t)
                               :files files)))
             (apply #'neomoon--state-set state)
             (when (car plan) (neomoon--changes state (car plan)))))
       (error (neomoon--state-set :error (error-message-string err))))
     (when done (funcall done neomoon-update-state))))))

(defun neomoon--good-differs-p ()
  "Non-nil when good/ holds a copy that differs from the cache."
  (let ((good (neomoon--good-dir)))
    (and (file-directory-p good)
         (let ((a (directory-files good nil neomoon--el-re)) (b (directory-files neomoon-dir nil neomoon--el-re)))
           (or (not (equal a b))
               (cl-some (lambda (f) (not (equal (neomoon--sha (expand-file-name f good))
                                                (neomoon--sha (expand-file-name f neomoon-dir)))))
                        a))))))

(defun neomoon-update ()
  "Fetch what changed and load it in this Emacs."
  (interactive)
  (let* ((fetched (neomoon-sync)) (shapes (neomoon--shapes fetched)))
    (dolist (f fetched) (load (expand-file-name f homun-dir) nil t))
    (neomoon--struct-report shapes)
    (message "homun %s: %d file%s updated" neomoon-version (length fetched) (if (= 1 (length fetched)) "" "s"))))

(defun neomoon--background ()
  "After the start from the cache: update it from the gateway, one line when
something changed."
  (neomoon--delta
   (lambda (n msg)
     (condition-case err
         (progn
           (when msg (error "%s" msg))
           (neomoon--state-set :changed 0 :gateway neomoon-version)
           (cond ((eq n 'incompatible)
                  (homun-update) (claude-remote-stop) (claude-remote-start) (neomoon--promote)
                  (message "Neomoon updated: restarted"))
                 ((eq n 'old-gateway) (homun-update)) ; no manifest: the whole fetch
                 ((> n 0) (neomoon--promote) (message "Neomoon updated: %d file%s" n (if (= n 1) "" "s")))))
       (error (neomoon--state-set :error (error-message-string err))
              (message "Neomoon: update failed (%s); M-x neomoon-retry, or neomoon-repair" (error-message-string err)))))))

(defun neomoon-retry ()
  "Update from the gateway again, now."
  (interactive)
  (neomoon--background))

(defalias 'homun-update #'neomoon-update)
(defalias 'homun-repair #'neomoon-repair)
(defun neomoon-repair ()
  "Throw the fetched files away, fetch them all again and reconnect; when that
fails, the last copy that started cleanly comes back."
  (interactive)
  (neomoon--wipe)
  (condition-case err
      (if (not (featurep 'claude-remote)) (homun-start t)
        (homun-update)
        (claude-remote-stop)
        (claude-remote-start)
        (neomoon--promote)
        t)
    (error (neomoon--restore)
           (message "Neomoon: repair failed (%s); the last good copy is back" (error-message-string err)))))

(defun neomoon--launch ()
  "Load the cached Elisp and start the remote Neomoon."
  (add-to-list 'load-path homun-dir)
  (require 'claude-remote)
  (setq claude-remote-url (plist-get homun-conf :url) claude-remote-key (plist-get homun-conf :key)
        claude-remote-device (plist-get homun-conf :device) claude-remote-ca-file (expand-file-name "ca.pem" homun-dir))
  (homun-remote-start))

(defun neomoon--boot (cached)
  "Start from the cache.  CACHED: it was there before this start, so the
gateway is asked for changes once the start is up.  When the start fails:
fetch everything once more (only when CACHED), then go back to the last copy
that started cleanly."
  (condition-case err
      (progn (neomoon--launch) (neomoon--promote)
             (when cached (run-at-time 3 nil #'neomoon--background)))
    (error
     (let ((how (or (and cached
                         (condition-case nil (progn (homun-sync) (neomoon--launch) (neomoon--promote) "fetched again")
                           (error nil)))
                    (and (file-directory-p (neomoon--good-dir))
                         (condition-case nil (progn (neomoon--restore) (neomoon--launch) "went back to the last good copy")
                           (error nil)))
                    "found nothing that starts")))
       (message "Neomoon: start failed (%s); %s.  M-x neomoon-retry updates, M-x homun-repair fetches everything again"
                (error-message-string err) how)))))

(defun homun-start (&optional wiped)
  "Pair when there is a code, then start: at once from the cache when there is
one (the gateway is asked for changes afterwards), else after fetching
everything.  A failure before the start is a message and a retry."
  (condition-case err
      (progn
        (make-directory homun-dir t)
        (let ((ca (expand-file-name "ca.pem" homun-dir)))
          (when (and (file-readable-p ca) (not (equal (plist-get homun-conf :pin) (neomoon--pem-pin (with-temp-buffer (insert-file-contents ca) (buffer-string))))))
            (delete-file ca))
          (unless (file-readable-p ca) (neomoon--ca)))
        (when (plist-get homun-conf :code) (neomoon--pair))
        (let ((cached (file-readable-p (expand-file-name "claude-remote.el" homun-dir))))
          (unless cached (homun-sync))
          (neomoon--boot cached)))
    (user-error (message "homun: %s" (error-message-string err)))
    (error (message "homun: %s; M-x homun-repair fetches everything again" (error-message-string err))
           (if wiped (run-at-time 60 nil #'homun-start t)
             (neomoon--wipe)
             (homun-start t)))))

(homun-start)
;; homun end
