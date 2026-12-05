;;; neomoon-compat.el --- Aliases for the Neomoon rename -*- lexical-binding: t -*-

;;; Code:

(defvar claude-livefix-daily-cap-usd nil "Obsolete and ignored; see `claude-livefix-daily-cap'.")
(make-obsolete-variable 'claude-livefix-daily-cap-usd 'claude-livefix-daily-cap "neomoon 5b")

;; New names for the layout's tab click, so code that uses them adds no old name.
(defalias 'neomoon-layout-tab-click 'neomoon-layout--tab-click)

(declare-function neomoon-service-file "neomoon-paths" (rel))
(defun neomoon-state-service-file (rel)
  "REL under .services/neomoon, else the old .services/homun while only it exists."
  (require 'neomoon-paths)
  (let ((new (neomoon-service-file (concat "neomoon/" rel))) (old (neomoon-service-file (concat "homun/" rel))))
    (if (or (file-exists-p new) (not (file-exists-p old))) new old)))

(defun neomoon-compat-update-function ()
  "The init.el block's updater: the new name, else an old block's."
  (if (fboundp 'neomoon-update) 'neomoon-update 'homun-update))

;; A phone paired before the updater existed has an old copy of the init.el block.  The gateway also
;; serves the current block as neomoon-boot.el (start-up lines turned into comments); loading it
;; defines the updater here, and the block in init.el is rewritten for the next cold start.
(defvar neomoon-dir)
(defvar homun-conf)

(defun neomoon-compat-boot-file ()
  "The cached neomoon-boot.el, or nil."
  (let ((file (expand-file-name "neomoon-boot.el" (or (bound-and-true-p neomoon-dir) (locate-user-emacs-file "homun/")))))
    (and (file-readable-p file) file)))

(defun neomoon-compat-boot-block (boot old)
  "The block text of BOOT (a file) for the init.el block text OLD: BOOT's
start-up comments replaced by OLD's own `homun-conf' line and the start call.
Nil when OLD has no such line or BOOT lacks the comments."
  (let ((text (with-temp-buffer (insert-file-contents boot) (buffer-string))))
    (when (and (string-match "^(setq homun-conf .*$" old)
               (string-match-p ";; neomoon-conf-line" text) (string-match-p ";; neomoon-start-line" text))
      (string-replace ";; neomoon-start-line" "(homun-start)"
                      (string-replace ";; neomoon-conf-line" (match-string 0 old) text)))))

(defun neomoon-compat-boot-rewrite (&optional init boot)
  "Replace the block of INIT (default `user-init-file') with the one of BOOT, the
pairing line carried over.  INIT is backed up as init.el.bak-DATE and written
atomically; nothing is touched when a marker or the pairing line is missing.
Non-nil when INIT changed."
  (let ((init (or init user-init-file (locate-user-emacs-file "init.el"))) (boot (or boot (neomoon-compat-boot-file))))
    (when (and boot (file-readable-p init))
      (with-temp-buffer
        (insert-file-contents init)
        (when (re-search-forward "^;; homun begin" nil t)
          (let ((beg (match-beginning 0)))
            (when (re-search-forward "^;; homun end\n?" nil t)
              (let* ((end (point)) (old (buffer-substring beg end))
                     (new (neomoon-compat-boot-block boot old)))
                (when (and new (not (equal new old)))
                  (copy-file init (concat init ".bak-" (format-time-string "%Y%m%d")) t)
                  (delete-region beg end)
                  (goto-char beg)
                  (insert new (if (string-suffix-p "\n" new) "" "\n"))
                  (let ((tmp (concat init ".tmp")) (coding-system-for-write 'utf-8-unix))
                    (write-region nil nil tmp nil 'silent)
                    (rename-file tmp init t))
                  t)))))))))

(defun neomoon-compat-boot ()
  "When the init.el block has no updater, load neomoon-boot.el (functions and
variables only; `homun-conf' stays as it is) and rewrite the block."
  (when (and (not (fboundp 'neomoon--check)) (neomoon-compat-boot-file))
    (condition-case err
        (progn (load (neomoon-compat-boot-file) nil t)
               (ignore-errors (neomoon-compat-boot-rewrite)))
      (error (message "Neomoon: could not load the updater (%s)" (error-message-string err))))))

(provide 'neomoon-compat)
;;; neomoon-compat.el ends here
