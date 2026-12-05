;;; neomoon-bus-rpc.el --- Serve the API registry over the bus  -*- lexical-binding: t; -*-

;;; Commentary:
;; Scripts call the registry with `homund rpc call <word>...' (core/homund/src/rpc.rs): a
;; request envelope {id, ts, from, to, topic "rpc", kind "request", body {words, timeout,
;; session, caller, client}} appended to bus/editor/rpc/requests.jsonl.  TO names one daemon,
;; `gnu' or `neomacs': the primary the user chose (`homun editor use').  The daemon so named
;; runs the words through `neomoon-api-call', writes the result envelope (reply_to the request,
;; body {reply}) to bus/editor/rpc/replies/<id>.json and logs the call in
;; emacs/eval-log.jsonl as kind `rpc', as the eval wrapper does for emacsclient.  While it
;; serves, registry-<daemon>.json lists its entries; without that file callers fall back to
;; emacsclient and log it in fallback.jsonl.

;;; Code:

(require 'homun-obsolete)

(require 'neomoon-paths)

(require 'claude-bus)
(require 'neomoon-api)
(require 'neomoon-host)
(require 'neomoon-slot)

(defvar neomoon-bus-rpc--tail nil "The tail on the request journal while this Emacs serves.")

(defvar neomoon-bus-rpc--seen nil "Ids of the latest requests answered (kept across a reload).")

(defconst neomoon-bus-rpc-eval-log (neomoon-service-file "emacs/eval-log.jsonl")
  "The audit log shared with container/homun-eval.")

(defun neomoon-bus-rpc--daemon ()
  "This daemon's name on the bus: `neomacs' (slot a), `b' (slot b) or `gnu'."
  (if (neomoon-has 'neomacs) (neomoon-slot-bus-name) "gnu"))

(defun neomoon-bus-rpc--path (&rest parts)
  (apply #'claude-bus-path "editor" "rpc" parts))

(defun neomoon-bus-rpc--registry ()
  (neomoon-bus-rpc--path (format "registry-%s.json" (neomoon-bus-rpc--daemon))))

(defun neomoon-bus-rpc--audit (m words reply ms)
  "Log the call M of WORDS, answered REPLY in MS, as container/homun-eval does."
  (let* ((body (plist-get m :body))
         (secret (seq-some (lambda (w) (string-match-p "widgetry-secret\\|secret-widget" w)) words))
         (form (string-join (cons "(homun-rpc)" (if secret (list "<redacted>") words)) " ")))
    (ignore-errors
      (write-region
       (concat (json-encode
                `((ts . ,(format-time-string "%FT%T%z")) (role . ,(or (plist-get m :from) ""))
                  (session . ,(plist-get body :session)) (caller . ,(or (plist-get body :caller) ""))
                  (argv0 . ,(or (plist-get body :client) "")) (kind . "rpc") (via . "bus")
                  (daemon . ,(neomoon-bus-rpc--daemon)) (form . ,form)
                  (code . ,(if (string-prefix-p "ok\n" reply) 0 1)) (ms . ,ms)
                  (result_len . ,(length reply))
                  (result . ,(if secret "" (substring reply 0 (min 2000 (length reply)))))))
               "\n")
       nil (expand-file-name neomoon-bus-rpc-eval-log) 'append 'silent))))

(defun neomoon-bus-rpc--handle (m)
  "Answer the request M, a plist, when it is addressed to this daemon and still
awaited."
  (let ((id (plist-get m :id)) (body (plist-get m :body)))
    (unless (and (equal (plist-get m :kind) "request") (equal (plist-get m :topic) "rpc")
                 (stringp id) (string-match-p "\\`[A-Za-z0-9-]+\\'" id))
      (error "not an rpc request"))
    (let ((words (append (plist-get body :words) nil))
          (late (> (- (float-time) (or (plist-get m :ts) 0)) (or (plist-get body :timeout) 25))))
      (when (and (equal (plist-get m :to) (neomoon-bus-rpc--daemon)) (not late)
                 (not (member id neomoon-bus-rpc--seen)))
        ;; A reload re-reads the journal: never run a request twice (a write)
        (setq neomoon-bus-rpc--seen (seq-take (cons id neomoon-bus-rpc--seen) 50))
        (let* ((words (if (and words (seq-every-p #'stringp words)) words '("api" "list")))
               (start (float-time))
               (reply (neomoon-api-call words))
               (dir (neomoon-bus-rpc--path "replies")))
          (claude-bus--mkdir dir)
          ;; A caller that timed out never collects its reply: sweep those
          (dolist (f (directory-files dir t "\\.json\\'"))
            (when (> (float-time (time-since (file-attribute-modification-time (file-attributes f)))) 120)
              (ignore-errors (delete-file f))))
          (claude-bus--write-atomic
           (expand-file-name (concat id ".json") dir)
           (json-encode `((id . ,(format "%s-r" id)) (ts . ,(floor (float-time)))
                          (from . ,(neomoon-bus-rpc--daemon)) (to . ,(or (plist-get m :from) ""))
                          (topic . "rpc") (kind . "result") (reply_to . ,id)
                          (body . ((reply . ,reply))))))
          (neomoon-bus-rpc--audit m words reply (round (* 1000 (- (float-time) start)))))))))

(defun neomoon-bus-rpc--register ()
  "Write this daemon's registry file: the entries it answers."
  (claude-bus--write-atomic
   (neomoon-bus-rpc--registry)
   (json-encode `((ts . ,(floor (float-time))) (pid . ,(emacs-pid))
                  (daemon . ,(neomoon-bus-rpc--daemon))
                  ;; The slot this daemon is, "a", "b" or "" (GNU): the rpc router refuses a dev call
                  ;; unless it differs from the active slot
                  (slot . ,(or (neomoon-slot) ""))
                  (entries . ,(vconcat (mapcar #'car neomoon-api--entries)))))))

(defun neomoon-bus-rpc-stop ()
  "Stop serving: callers fall back to emacsclient."
  (ignore-errors (delete-file (neomoon-bus-rpc--registry)))
  (when neomoon-bus-rpc--tail (claude-bus-untail neomoon-bus-rpc--tail))
  (setq neomoon-bus-rpc--tail nil))

(defun neomoon-bus-rpc-start ()
  "Serve the registry over the bus (the desktop daemons only, local bus files)."
  (when (and (daemonp) (null claude-bus-transport))
    (neomoon-bus-rpc-stop)
    ;; The single registry of the first slice, which named no daemon
    (ignore-errors (delete-file (neomoon-bus-rpc--path "registry.json")))
    (let ((file (neomoon-bus-rpc--path "requests.jsonl")))
      (claude-bus--mkdir (file-name-directory file))
      (unless (file-exists-p file) (write-region "" nil file nil 'silent))
      ;; No cursor: a request older than its caller's timeout is skipped anyway
      (setq neomoon-bus-rpc--tail (claude-bus-tail file #'neomoon-bus-rpc--handle)))
    (neomoon-bus-rpc--register)
    ;; The live fixer asks for the patch list only after this event: a restart drops the patches
    (when (fboundp 'neomoon-events-emit)
      (neomoon-events-emit "editor" "editor.start" (neomoon-bus-rpc--daemon)))
    (add-hook 'kill-emacs-hook #'neomoon-bus-rpc-stop)))

(neomoon-bus-rpc-start)

(provide 'neomoon-bus-rpc)
;;; neomoon-bus-rpc.el ends here
