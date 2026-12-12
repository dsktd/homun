;;; nm-look.el --- The desktop's look, mirrored to a remote client -*- lexical-binding: t -*-

;; The desktop writes its look (themes, the nm- faces and a few base ones, the
;; font, the user's settings) to `look/look.json' under the services; the
;; session daemon's `docs' service serves it as the relayed document "look",
;; and a remote client (`nm-remote' follows it) applies it at start and on
;; every change.  The document is read only and carries no path and no
;; secret: a setting with such a name or value is neither written nor applied.
;;
;;   theme/<name>     {order, source}: source only for a theme that is not built in
;;   faces/<face>     the face's own attributes, a Lisp plist printed as text
;;   font/<face>      {family, height} of default; {family} of the pitch faces
;;   settings/<var>   the value, printed as text
;;
;; A theme that is installed loads as it is; one that is not is written from
;; its source (checked: only the forms a theme is made of) and loaded; when
;; neither works the face specs are applied directly.  No document: nothing
;; changes, so the remote's fallback theme stays.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'json)
(require 'nm-paths)
(require 'nm-state)
(require 'nm-sched)
(require 'nm-source)
(require 'nm-settings)
(require 'nm-apps)

(defconst nm-look--face-attrs
  '(:foreground :background :weight :slant :underline :overline :strike-through :box
                :inverse-video :extend :inherit :height :width :distant-foreground)
  "The attributes of a face that travel; fonts have a section of their own.")

(defconst nm-look--base-faces
  '(default cursor region fringe mode-line mode-line-inactive header-line link shadow highlight
            minibuffer-prompt error warning success bold italic line-number vertical-border
            secondary-selection isearch lazy-highlight)
  "The faces besides nm- and neomoon- ones that carry the desktop's colours.")

(defconst nm-look--private
  (concat "\\(path\\|dir\\|file\\|url\\|key\\|token\\|secret\\|password\\|socket\\|host\\|root\\|"
          "command\\|link\\|device\\|user\\|mail\\|address\\|credential\\)")
  "A setting whose name matches is host-specific or secret.")

(defconst nm-look--own-settings '(nm-apps nm-apps-disabled nm-roles)
  "Settings that describe the host's wiring, not its look.")

(defconst nm-look--theme-heads
  '(deftheme custom-theme-set-faces custom-theme-set-variables provide-theme provide)
  "The only top-level forms a theme source may have.")

(defcustom nm-look-max-source 65536 "The largest theme source (bytes) that is sent."
  :type 'integer :group 'nm)

(deftheme nm-look "The desktop's face specs, applied where its theme is missing.")

(defvar read-eval)
(defvar nm-look--sub nil "The subscription to the document \"look\".")
(defvar nm-look--local-sub nil "The subscription to the settings, on the desktop.")
(defvar nm-look--missing-fonts nil "The families already reported as not installed.")
(defvar nm-look--written nil "The text of the file as last written.")

;;; Capture (the desktop)

(defun nm-look--private-p (var value)
  "Non-nil when the setting VAR with VALUE is host-specific or secret."
  (or (memq var nm-look--own-settings)
      (string-match-p nm-look--private (symbol-name var))
      (string-match-p "\"\\(/\\|~\\|[a-z]+://\\)" (prin1-to-string value))))

(defun nm-look--plain-p (v)
  "Non-nil when V is made of symbols, numbers, strings and proper lists of them."
  (cond ((or (symbolp v) (numberp v)) t)
        ((stringp v) (not (string-match-p "[/\\]" v)))
        ((proper-list-p v) (cl-every #'nm-look--plain-p v))))

(defun nm-look--spec (face)
  "The own attributes of FACE that travel, as a plist."
  (let (plist)
    (pcase-dolist (`(,attr . ,value) (face-all-attributes face (selected-frame)))
      (when (and (memq attr nm-look--face-attrs) value (not (eq value 'unspecified))
                 (not (and (eq attr :height) (integerp value)))
                 (nm-look--plain-p value))
        (setq plist (plist-put plist attr value))))
    plist))

(defun nm-look--faces ()
  "The faces section: name and printed spec of every nm-, neomoon- and base face."
  (cl-loop for face in (append nm-look--base-faces
                               (seq-filter (lambda (f) (string-match-p "\\`\\(nm\\|neomoon\\)-" (symbol-name f)))
                                           (face-list)))
           for spec = (nm-look--spec face)
           when spec collect (cons (symbol-name face) (prin1-to-string spec))))

(defun nm-look--theme-source (name)
  "The source of the theme NAME when it is not built in and small, else nil."
  (let* ((dirs (cl-loop for d in custom-theme-load-path
                        for dir = (if (eq d 'custom-theme-directory) custom-theme-directory d)
                        when (stringp dir) collect (expand-file-name dir)))
         (file (locate-file (format "%s-theme.el" name) dirs)))
    (when (and file (<= (file-attribute-size (file-attributes file)) nm-look-max-source))
      (nm-source-text file))))

(defun nm-look--themes ()
  "The theme section: each enabled theme with its order, oldest first."
  (cl-loop for name in (reverse (remq 'nm-look custom-enabled-themes))
           for i from 0
           collect `(,(symbol-name name) . ((order . ,i) (source . ,(nm-look--theme-source name))))))

(defun nm-look--font ()
  "The font section: family and size of default, families of the pitch faces."
  (let ((family (lambda (f) (let ((x (face-attribute f :family (selected-frame))))
                              (and (stringp x) (not (string= x "unspecified")) x))))
        (height (face-attribute 'default :height (selected-frame))))
    (delq nil
          (list (when-let* ((x (funcall family 'default)))
                  `("default" . ((family . ,x) ,@(and (integerp height) `((height . ,height))))))
                (when-let* ((x (funcall family 'fixed-pitch))) `("fixed-pitch" . ((family . ,x))))
                (when-let* ((x (funcall family 'variable-pitch))) `("variable-pitch" . ((family . ,x))))))))

(defun nm-look--settings ()
  "The settings section: the user's choices, printed, without the private ones."
  (cl-loop for (var . value) in (nm-get "ui/settings")
           unless (nm-look--private-p var value)
           collect (cons (symbol-name var) (prin1-to-string value))))

(defun nm-look-capture ()
  "The look of this editor as the sections of the document."
  `(("theme" . ,(nm-look--themes)) ("faces" . ,(nm-look--faces))
    ("font" . ,(nm-look--font)) ("settings" . ,(nm-look--settings))))

(defun nm-look-file ()
  "The file the docs service serves as the document \"look\"."
  (nm-service-file "look/look.json"))

(defun nm-look-publish ()
  "Write the look when it changed since the last write."
  (let ((text (json-encode (nm-look-capture))) (file (nm-look-file)))
    (unless (equal text nm-look--written)
      (make-directory (file-name-directory file) t)
      (let ((tmp (concat file ".tmp")))
        (with-temp-file tmp (insert text))
        (rename-file tmp file t))
      (setq nm-look--written text))))

(defun nm-look--changed (&rest _)
  "Write the look soon, once for a burst of changes."
  (nm-defer #'nm-look-publish 0.5 'nm-look-publish))

;;; Apply (the remote client)

(defun nm-look--safe-source-p (text name)
  "Non-nil when TEXT is the source of a theme NAME and has only theme forms."
  (condition-case nil
      (let ((read-eval nil) (pos 0) (forms 0) (ok t))
        (condition-case nil
            (while t
              (pcase-let ((`(,form . ,next) (read-from-string text pos)))
                (setq pos next forms (1+ forms))
                (unless (and (consp form) (memq (car form) nm-look--theme-heads)) (setq ok nil))))
          (end-of-file nil))
        (and ok (> forms 0)
             (string-match-p (format "(deftheme[ \t\n]+%s[ \t\n)]" (regexp-quote (symbol-name name))) text)))
    (error nil)))

(defun nm-look--load-source (name text)
  "Write the source TEXT of the theme NAME among the client's files; load it."
  (let* ((dir (nm-service-file "emacs/next/look/")) (file (expand-file-name (format "%s-theme.el" name) dir)))
    (make-directory dir t)
    (with-temp-file file (insert ";;; -*- lexical-binding: t -*-\n" text))
    (add-to-list 'custom-theme-load-path dir)
    (load-theme name t)))

(defun nm-look--apply-themes (themes)
  "Make the THEMES of the document the enabled ones; return those that failed."
  (let (missing)
    (pcase-dolist (`(,name . ,props)
                   (sort (copy-sequence themes)
                         (lambda (a b) (< (or (alist-get 'order (cdr a)) 0) (or (alist-get 'order (cdr b)) 0)))))
      (unless (or (memq name custom-enabled-themes) (not (string-match-p "\\`[a-z0-9][a-z0-9-]*\\'" (symbol-name name))))
        (let ((source (alist-get 'source props)))
          (unless (condition-case err
                      (cond ((memq name (custom-available-themes)) (load-theme name t) t)
                            ((and (stringp source) (nm-look--safe-source-p source name))
                             (nm-look--load-source name source) t))
                    (error (display-warning 'nm-look (format "theme %s: %s" name (error-message-string err)))
                           nil))
            (push name missing)))))
    (let ((keep (append '(nm-look nm-desk) (mapcar #'car themes))))
      (when themes
        (dolist (old custom-enabled-themes)
          (unless (memq old keep) (disable-theme old)))))
    missing))

(defun nm-look--read-spec (text)
  "The face spec printed in TEXT, only its known attributes, or nil."
  (let ((v (condition-case nil (let ((read-eval nil)) (car (read-from-string text))) (error nil))) spec)
    (when (proper-list-p v)
      (cl-loop for (k x) on v by #'cddr
               when (and (memq k nm-look--face-attrs) (nm-look--plain-p x))
               do (setq spec (plist-put spec k x))))
    spec))

(defun nm-look--apply-faces (faces all)
  "Apply FACES, an alist of face and printed spec: nm- ones, every one with ALL."
  (let (specs)
    (pcase-dolist (`(,face . ,text) faces)
      (when (and (facep face) (stringp text)
                 (or all (string-match-p "\\`\\(nm\\|neomoon\\)-" (symbol-name face))))
        (when-let* ((spec (nm-look--read-spec text)))
          (push `(,face ((t ,@spec))) specs))))
    (when specs
      (apply #'custom-theme-set-faces 'nm-look (nreverse specs))
      (enable-theme 'nm-look))))

(defun nm-look--installed-p (family)
  "Non-nil when the font FAMILY exists on this display."
  (and (display-graphic-p) (find-font (font-spec :family family))))

(defun nm-look--apply-font (fonts)
  "Use the families and size of FONTS where installed; say once where not."
  (pcase-dolist (`(,face . ,props) fonts)
    (let ((family (alist-get 'family props)) (height (alist-get 'height props)))
      (when (and (facep face) (stringp family))
        (cond ((nm-look--installed-p family)
               (set-face-attribute face nil :family family)
               (when (and (eq face 'default) (integerp height) (<= 40 height 400))
                 (set-face-attribute face nil :height height)))
              ((not (member family nm-look--missing-fonts))
               (push family nm-look--missing-fonts)
               (message "nm-look: the font %s is not installed here" family)))))))

(defun nm-look--apply-settings (settings)
  "Set each of SETTINGS (var and printed value) that is a setting of that type."
  (require 'wid-edit)
  (pcase-dolist (`(,var . ,text) settings)
    (let ((value (condition-case nil (let ((read-eval nil)) (car (read-from-string text))) (error 'nm-look--bad))))
      (when (and (memq var (nm-settings-vars)) (not (eq value 'nm-look--bad))
                 (not (nm-look--private-p var value))
                 (widget-apply (widget-convert (get var 'custom-type)) :match value))
        (set-default var value)))))

(defun nm-look-apply ()
  "Apply the document \"look\" when this client has one."
  (when-let* ((doc (nm-get "look")))
    (condition-case err
        (let ((missing (nm-look--apply-themes (alist-get 'theme doc))))
          (nm-look--apply-faces (alist-get 'faces doc) (or missing (null (alist-get 'theme doc))))
          (nm-look--apply-font (alist-get 'font doc))
          (nm-look--apply-settings (alist-get 'settings doc))
          (nm-theme-ground))
      (error (display-warning 'nm-look (format "apply: %s" (error-message-string err)))))))

;;; Start

(defun nm-look--start ()
  "Follow the document on a remote client, publish it on the desktop."
  (when nm-look--sub (nm-unsubscribe nm-look--sub) (setq nm-look--sub nil))
  (when nm-look--local-sub (nm-unsubscribe nm-look--local-sub) (setq nm-look--local-sub nil))
  (cond ((nm-source-relayed-p "look")
         (setq nm-look--sub (nm-subscribe '("look") (lambda (_) (nm-look-apply))))
         (nm-look-apply))
        ((nm-can 'files)
         (dolist (fn '(load-theme enable-theme disable-theme))
           (advice-add fn :after #'nm-look--changed))
         (setq nm-look--local-sub (nm-subscribe '("ui/settings") #'nm-look--changed))
         (nm-look--changed))))

(nm-app nm-look :points ((nm-start-hook . nm-look--start)))

(provide 'nm-look)
;;; nm-look.el ends here
