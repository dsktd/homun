;;; neomoon-host.el --- What the Emacs running Neomoon can do -*- lexical-binding: t -*-

;; Neomoon runs on GNU Emacs and on Neomacs.  Code that depends on which one asks
;; `neomoon-has' for a capability instead of testing the build itself.

;;; Code:

(require 'homun-obsolete)
(require 'neomoon-paths)

(defvar neomoon-services-dir (file-name-as-directory (neomoon-service-file ""))
  "The services' directory; host features are present by their files there.")

(defconst neomoon-has-files
  `((ntfy . "ntfy/conf")
    (phone . ,(concat (neomoon-gateway-service) "devices/"))
    (mechanic . "mechanic/heartbeat"))
  "Host features a fresh host may lack, by the file under `neomoon-services-dir'
that shows them.  Its service counts only while it has no `disabled' marker.")

(declare-function neomoon-capable-p "neomoon-backend")
(declare-function neomacs--write-frame-snapshot nil)
(declare-function x-export-frames "xfns.c")

(defun neomoon-has (capability)
  "Non-nil when the backend has CAPABILITY: `neomoon-capable-p'.
The Neomoon backend answers with `neomoon-host--capable-p'."
  (require 'neomoon-backend)
  (neomoon-capable-p capability))

(defun neomoon-host--capable-p (capability)
  "Non-nil when this Emacs or its host has CAPABILITY:
`neomacs'       it is Neomacs;
`frame-export'  `neomoon-frame-png' can write its graphic frames: GNU's
                `x-export-frames', or a Neomacs whose
                `neomacs--write-frame-snapshot' takes the `png' format;
`gpu-fx'        shader surfaces draw widgets (`neomacs-surface-create');
a key of `neomoon-has-files' (`ntfy', `phone', `mechanic'): that service is
set up."
  (pcase capability
    ((app (lambda (c) (alist-get c neomoon-has-files)) (and (pred stringp) file))
     (let ((service (car (file-name-split file))))
       (and (file-exists-p (expand-file-name file neomoon-services-dir))
            (not (file-exists-p (expand-file-name (concat service "/disabled")
                                                  neomoon-services-dir))))))
    ('neomacs (fboundp 'neomacs--effect-set))
    ('frame-export (if (fboundp 'neomacs--effect-set)
                       (neomoon-host--neomacs-png-p)
                     (fboundp 'x-export-frames)))
    ('gpu-fx (and (fboundp 'neomacs-surface-available-p)
                  (ignore-errors (neomacs-surface-available-p))))))

(defun neomoon-host--neomacs-png-p ()
  "Non-nil when `neomacs--write-frame-snapshot' takes the `png' format.
An unknown format is refused before anything is drawn or written, and the
refusal lists the formats this build has."
  (and (fboundp 'neomacs--write-frame-snapshot)
       (condition-case err
           (progn (neomacs--write-frame-snapshot null-device nil 'neomoon-probe) nil)
         (error (string-search "png" (error-message-string err))))
       t))

(defun neomoon-frame-png (frame file)
  "Write FRAME's pixels to the PNG FILE; signal an error when this Emacs can't."
  (cond
   ((fboundp 'neomacs--effect-set)
    (unless (neomoon-host--neomacs-png-p) (error "This Neomacs has no frame PNG capture"))
    (neomacs--write-frame-snapshot file frame 'png))
   ((fboundp 'x-export-frames)
    (let ((data (x-export-frames frame 'png)))
      (unless data (error "Frame export gave nothing"))
      (with-temp-file file (set-buffer-multibyte nil) (insert data))))
   (t (error "No graphic frame export in this Emacs")))
  file)

(defun neomoon-client ()
  "Which Emacs sends a message: neomoon-desktop or neomoon-phone.
Before the rename it was host-gnu, host-neomacs, cockpit-gnu, cockpit-neomacs or
phone; readers still take those.  $NEOMOON_CLIENT overrides."
  (or (getenv "NEOMOON_CLIENT") (getenv "HOMUN_CLIENT")
      (if (eq system-type 'android) "neomoon-phone" "neomoon-desktop")))

(provide 'neomoon-host)

;;; neomoon-host.el ends here
