;;; neomoon-look.el --- Write the desktop's look for a remote client -*- lexical-binding: t -*-

;; The old tree's publisher of the document `look' (the new tree's is
;; emacs-next/apps/nm-look.el, which reads the same sections): themes with the
;; source of one that is not built in, the nm-, neomoon- and base faces, the
;; font and the saved settings, written to look/look.json under the services,
;; which `session docs' serves.  A setting with a host-specific or secret
;; name or value is left out, and so is every path.  Checked every 30 s,
;; written only when it changed.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'json)
(require 'neomoon-paths)
(require 'neomoon-sched)

(declare-function claude-settings--saved "claude-settings")

(defvar neomoon-look-file (neomoon-service-file "look/look.json") "The file `session docs' serves.")
(defvar neomoon-look-max-source 65536 "The largest theme source, in bytes, that is sent.")
(defvar neomoon-look--written nil "The text last written.")
(defconst neomoon-look--attrs
  '(:foreground :background :weight :slant :underline :overline :strike-through :box
                :inverse-video :extend :inherit :height :width :distant-foreground))
(defconst neomoon-look--base
  '(default cursor region fringe mode-line mode-line-inactive header-line link shadow highlight
            minibuffer-prompt error warning success bold italic line-number vertical-border
            secondary-selection isearch lazy-highlight))
(defconst neomoon-look--private
  (concat "\\(path\\|dir\\|file\\|url\\|key\\|token\\|secret\\|password\\|socket\\|host\\|root\\|"
          "command\\|link\\|device\\|user\\|mail\\|address\\|credential\\)"))

(defun neomoon-look--plain-p (v)
  "Non-nil when V is symbols, numbers, strings without a path and lists of them."
  (cond ((or (symbolp v) (numberp v)) t)
        ((stringp v) (not (string-match-p "[/\\]" v)))
        ((proper-list-p v) (cl-every #'neomoon-look--plain-p v))))

(defun neomoon-look--spec (face)
  "The own attributes of FACE that travel."
  (let (plist)
    (pcase-dolist (`(,a . ,v) (face-all-attributes face (selected-frame)))
      (when (and (memq a neomoon-look--attrs) v (not (eq v 'unspecified))
                 (not (and (eq a :height) (integerp v))) (neomoon-look--plain-p v))
        (setq plist (plist-put plist a v))))
    plist))

(defun neomoon-look--source (name)
  "The source of the theme NAME unless it is built in or too big."
  (let* ((dirs (cl-loop for d in custom-theme-load-path
                        for dir = (if (eq d 'custom-theme-directory) custom-theme-directory d)
                        when (stringp dir) collect (expand-file-name dir)))
         (file (locate-file (format "%s-theme.el" name) dirs)))
    (when (and file (<= (file-attribute-size (file-attributes file)) neomoon-look-max-source))
      (with-temp-buffer (insert-file-contents file) (buffer-string)))))

(defun neomoon-look--family (face)
  "The family of FACE, or nil when it has none."
  (let ((x (face-attribute face :family (selected-frame))))
    (and (stringp x) (not (string= x "unspecified")) x)))

(defun neomoon-look--font ()
  "The font section."
  (let ((height (face-attribute 'default :height (selected-frame))))
    (delq nil
          (list (when-let* ((x (neomoon-look--family 'default)))
                  `("default" . ((family . ,x) ,@(and (integerp height) `((height . ,height))))))
                (when-let* ((x (neomoon-look--family 'fixed-pitch)))
                  `("fixed-pitch" . ((family . ,x))))
                (when-let* ((x (neomoon-look--family 'variable-pitch)))
                  `("variable-pitch" . ((family . ,x))))))))

(defun neomoon-look-capture ()
  "The sections of the document."
  (unless (fboundp 'claude-settings--saved) (require 'claude-settings))
  `(("theme" . ,(cl-loop for n in (reverse custom-enabled-themes) for i from 0
                         collect `(,(symbol-name n) . ((order . ,i) (source . ,(neomoon-look--source n))))))
    ("faces" . ,(cl-loop for f in (append neomoon-look--base
                                          (seq-filter (lambda (f) (string-match-p "\\`\\(nm\\|neomoon\\)-" (symbol-name f)))
                                                      (face-list)))
                         for s = (neomoon-look--spec f)
                         when s collect (cons (symbol-name f) (prin1-to-string s))))
    ("font" . ,(neomoon-look--font))
    ("settings" . ,(cl-loop for (var . value) in (claude-settings--saved)
                            unless (or (string-match-p neomoon-look--private (symbol-name var))
                                       (string-match-p "\"\\(/\\|~\\|[a-z]+://\\)" (prin1-to-string value)))
                            collect (cons (symbol-name var) (prin1-to-string value))))))

(defun neomoon-look-publish ()
  "Write the look when it differs from the last write."
  (condition-case err
      (let ((text (json-encode (neomoon-look-capture))))
        (unless (equal text neomoon-look--written)
          (make-directory (file-name-directory neomoon-look-file) t)
          (let ((tmp (concat neomoon-look-file ".tmp")))
            (with-temp-file tmp (insert text))
            (rename-file tmp neomoon-look-file t))
          (setq neomoon-look--written text)))
    (error (display-warning 'neomoon-look (error-message-string err)))))

(neomoon-sched-every 30 #'neomoon-look-publish 'look :always t :delay 2)

(provide 'neomoon-look)
;;; neomoon-look.el ends here
