;;; nm-settings.el --- The settings page, generated from the defcustom groups -*- lexical-binding: t -*-

;; Every `defcustom' of the group `nm' (apps' too, when they join it) is a row:
;; its name, value, default, type and first doc line.  Choices are kept in
;; the document ui/settings, written to emacs/next/settings.eld by
;; `nm-state-persist', and applied again at start, so nothing is lost by a
;; restart and no file is read here (P1, P6).  `nm-settings-set' is the one
;; door, also for the API entries `settings get' and `settings set'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'cus-edit)
(require 'nm-paths)
(require 'nm-state)
(require 'nm-view)
(require 'nm-region)
(require 'nm-api)

(defun nm-settings-vars ()
  "The customizable variables of the group nm, sorted."
  (sort (delq nil (mapcar (lambda (m) (and (eq (cadr m) 'custom-variable) (car m)))
                          (custom-group-members 'nm nil)))
        (lambda (a b) (string< (symbol-name a) (symbol-name b)))))

(defun nm-settings-rows ()
  "The settings as alists: var, value, default, type, doc."
  (mapcar (lambda (v)
            `((var . ,(symbol-name v)) (value . ,(symbol-value v))
              (default . ,(eval (car (get v 'standard-value)) t))
              (type . ,(format "%S" (get v 'custom-type)))
              (doc . ,(car (split-string (or (documentation-property v 'variable-documentation) "")
                                         "\n")))))
          (nm-settings-vars)))

(defun nm-settings-set (var value &optional reset)
  "Set VAR, a setting, to VALUE, or to its default with RESET; keep the choice."
  (unless (memq var (nm-settings-vars)) (user-error "%s is not a setting" var))
  (let ((new (if reset (eval (car (get var 'standard-value)) t) value)))
    (set-default var new)
    (nm-ui-set "settings" (if reset (assq-delete-all var (copy-sequence (nm-get "ui/settings")))
                            (cons (cons var new) (assq-delete-all var (copy-sequence (nm-get "ui/settings"))))))
    new))

(defun nm-settings-restore ()
  "Apply the choices kept from an earlier run and keep them from now on."
  (nm-state-persist "ui/settings" (nm-ui-file "settings"))
  (nm-region-default 'settings (lambda () (nm-view-open 'settings)))
  (pcase-dolist (`(,var . ,value) (nm-get "ui/settings"))
    (when (memq var (nm-settings-vars)) (set-default var value))))

(defvar nm-settings-heads nil
  "What stands above the rows of the settings page: (DOCUMENT . FUNCTION)...
FUNCTION returns the text, buttons included, or nil; it is called again
when the UI document DOCUMENT changes (a remote client's update).")

(defun nm-settings--apps-head ()
  "The apps this transport cannot run, each with its reason; nil when none."
  (when-let* ((off (nm-get "ui/apps")))
    (concat (propertize "Not started" 'face 'nm-title) "\n"
            (mapconcat (lambda (c) (format "  %s: %s" (car c) (cdr c))) off "\n") "\n")))

(setf (alist-get "apps" nm-settings-heads nil nil #'equal) #'nm-settings--apps-head)

(nm-defview settings
  :reads (lambda (_) (cons '("ui/settings")
                           (mapcar (lambda (h) (list (concat "ui/" (car h)))) nm-settings-heads)))
  :nodes (lambda (_)
           (append (cl-loop for (doc . fn) in nm-settings-heads for text = (funcall fn)
                            when text collect (cons (concat "head/" doc) text))
                   (mapcar (lambda (r) (cons (alist-get 'var r) r)) (nm-settings-rows))))
  :draw (lambda (r _)
          (if (stringp r) (concat r "\n")
            (format "%-32s %-12S %s\n" (alist-get 'var r) (alist-get 'value r)
                    (alist-get 'doc r))))
  :keys (define-keymap "e" #'nm-settings-edit))

(defun nm-settings-edit ()
  "Read a new value for the setting on this line."
  (interactive)
  (let* ((var (intern (or (nm-view-key-at) (user-error "No setting here"))))
         (new (read-from-minibuffer (format "%s: " var) (format "%S" (symbol-value var)) nil t)))
    (nm-settings-set var new)))

;;;###autoload
(defun nm-settings ()
  "Show the settings page: its tab where the shape has one, else a window."
  (interactive)
  (or (nm-region-show 'settings) (pop-to-buffer (nm-view-open 'settings))))

(nm-api-define "settings get" "The rows of the settings page: var, value, default, type, doc."
    ()
  (json-serialize (vconcat (mapcar (lambda (r) (mapcar (lambda (c) (cons (car c) (format "%S" (cdr c)))) r))
                                   (nm-settings-rows)))))

(nm-api-define "settings set" "Set one setting to VALUE (Lisp data) and keep it, or RESET it."
    ((var symbol :required t) (value data) (reset bool))
  (condition-case err (nm-settings-set var value reset)
    (user-error (nm-api-fail 'refused "%s" (cadr err)))))

(provide 'nm-settings)
;;; nm-settings.el ends here
