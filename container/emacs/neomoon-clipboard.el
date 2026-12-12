;;; neomoon-clipboard.el --- The system clipboard on the containers' filtered Wayland socket -*- lexical-binding: t -*-

;; The containers draw on a security-context Wayland socket (docs/operating.md): the compositor
;; hides the privileged globals there, among them (ext|zwlr)_data_control, which wl-copy and
;; wl-paste need. Emacs pgtk's own selection (`gui-select-text', `gui-selection-value') speaks the
;; core wl_data_device protocol, which stays visible, and works while a frame has focus.
;;
;; So: use wl-copy / wl-paste (from Neomoon's own profile, never PATH) only when the socket offers
;; data-control, else leave the pgtk defaults. Whether it does is asked once per session, on the
;; first copy or paste, by a short async `wl-paste' run with WAYLAND_DEBUG=client, which prints the
;; globals the compositor offers; Emacs never waits for it (until it answers, pgtk is used).

(require 'subr-x)


(defvar neomoon-clipboard--data-control 'unknown
  "Whether the socket offers data-control: `unknown' until probed, then t or nil.")

(defvar neomoon-clipboard-probe-seconds 1
  "The longest the probe may run; `timeout' ends it.")

(defun neomoon-clipboard--bin (name)
  (expand-file-name (concat "bin/" name) (with-no-warnings neomoon-cockpit-profile)))

(defun neomoon-clipboard--offers-data-control-p (log)
  "Non-nil when LOG, a WAYLAND_DEBUG=client trace, lists data-control."
  (and (stringp log) (string-match-p "global(.*data_control_manager_v1" log)))

(defun neomoon-clipboard--probe ()
  "Ask the socket, without waiting, for data-control; the answer is set later."
  (setq neomoon-clipboard--data-control nil)
  (when (and (getenv "WAYLAND_DISPLAY") (file-executable-p (neomoon-clipboard--bin "wl-paste"))
             (executable-find "timeout"))
    (setq neomoon-clipboard--data-control 'probing)
    (let ((out (generate-new-buffer " *wl-probe*"))
          (process-environment (cons "WAYLAND_DEBUG=client" process-environment)))
      (condition-case nil
          (make-process
           :name "wl-probe" :buffer out :noquery t :connection-type 'pipe :stderr out
           :command (list "timeout" (number-to-string neomoon-clipboard-probe-seconds)
                          (neomoon-clipboard--bin "wl-paste") "--list-types")
           :sentinel (lambda (p _)
                       (unless (process-live-p p)
                         (setq neomoon-clipboard--data-control
                               (and (neomoon-clipboard--offers-data-control-p
                                     (with-current-buffer out (buffer-string)))
                                    t))
                         (kill-buffer out))))
        (error (setq neomoon-clipboard--data-control nil) (kill-buffer out))))))

(defun neomoon-clipboard-wl-p ()
  "Non-nil when wl-copy and wl-paste work here; probes on the first ask."
  (when (eq neomoon-clipboard--data-control 'unknown) (neomoon-clipboard--probe))
  (eq neomoon-clipboard--data-control t))

(defvar neomoon-clipboard--copying nil "The wl-copy that owns the clipboard; only the newest is kept.")
(defun neomoon-clipboard-wl-copy (text)
  "Make TEXT the clipboard through wl-copy, stopping the previous owner first."
  (when (and (stringp text) (file-executable-p (neomoon-clipboard--bin "wl-copy")))
    (when (process-live-p neomoon-clipboard--copying) (delete-process neomoon-clipboard--copying))
    (let ((process-environment (cons (concat "WAYLAND_DISPLAY=" (getenv "WAYLAND_DISPLAY"))
                                     process-environment)))
      (setq neomoon-clipboard--copying (make-process :name "wl-copy" :noquery t :connection-type 'pipe
                                             :command (list (neomoon-clipboard--bin "wl-copy") "--type" "text/plain")))
      (process-send-string neomoon-clipboard--copying text) (process-send-eof neomoon-clipboard--copying))))
(defun neomoon-clipboard-wl-paste ()
  "The clipboard text via wl-paste, or nil when empty, not text or over a second."
  (when (file-executable-p (neomoon-clipboard--bin "wl-paste"))
    (with-temp-buffer
      (let ((p (make-process :name "wl-paste" :buffer (current-buffer) :noquery t :connection-type 'pipe
                             :stderr (get-buffer-create " *wl-paste-err*")
                             :command (list (neomoon-clipboard--bin "wl-paste") "--no-newline" "--type" "text")))
            (deadline (+ (float-time) 1.0)))
        (while (and (process-live-p p) (< (float-time) deadline)) (accept-process-output p 0.05))
        (if (process-live-p p) (ignore (delete-process p))
          (and (zerop (process-exit-status p)) (> (buffer-size) 0) (buffer-string)))))))

(defun neomoon-clipboard-cut (text)
  "The `interprogram-cut-function': wl-copy, else pgtk's own selection."
  (if (neomoon-clipboard-wl-p) (neomoon-clipboard-wl-copy text) (gui-select-text text)))

(defun neomoon-clipboard-paste ()
  "The `interprogram-paste-function': wl-paste, else pgtk's own selection."
  (if (neomoon-clipboard-wl-p) (neomoon-clipboard-wl-paste) (gui-selection-value)))

(setq interprogram-cut-function #'neomoon-clipboard-cut
      interprogram-paste-function #'neomoon-clipboard-paste)

(provide 'neomoon-clipboard)
;;; neomoon-clipboard.el ends here
