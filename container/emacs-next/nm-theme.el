;;; nm-theme.el --- Faces and the palette they share -*- lexical-binding: t -*-

;; Every face of the new tree is here, so a look changes in one file (P12:
;; calm by default).  Faces inherit the standard ones, so any Emacs theme
;; gives them its colours; the palette only names the few accents of the
;; default look.  A face carries no motion: effects are `nm-fx' (P8).

;;; Code:

(defgroup nm nil "Neomoon next." :group 'applications)

(defcustom nm-theme-palette
  '((accent . "#7aa2f7") (calm . "#9aa5ce") (warn . "#e0af68") (bad . "#f7768e"))
  "The accents of the default look, by role, as colours."
  :type '(alist :key-type symbol :value-type color) :group 'nm)

(defun nm-theme-color (role)
  "The palette colour of ROLE."
  (alist-get role nm-theme-palette))

(defmacro nm-theme--defaces (&rest specs)
  "Define the faces of SPECS, each (NAME DOC . ATTRS)."
  `(progn ,@(mapcar (lambda (s)
                      `(defface ,(car s) '((t ,@(cddr s))) ,(cadr s) :group 'nm))
                    specs)))

(nm-theme--defaces
 (nm-title "A view's heading line." :inherit (bold shadow))
 (nm-you "The name of the user's turn." :inherit bold :foreground "#7aa2f7")
 (nm-name "The name of the assistant's reply." :inherit bold)
 (nm-time "Times, counts and statuses." :inherit shadow)
 (nm-tool "A tool row." :inherit shadow)
 (nm-error "A failure." :inherit error)
 (nm-pending "Something sent and not yet acknowledged." :inherit warning)
 (nm-note "A note of the session." :inherit (italic shadow))
 (nm-code "Code, inline and in fences." :inherit fixed-pitch :background "#2a2e3a")
 (nm-heading "A Markdown heading." :inherit bold :height 1.1)
 (nm-bold "Markdown strong text." :inherit bold)
 (nm-italic "Markdown emphasis." :inherit italic)
 (nm-quote "A Markdown quote." :inherit (italic shadow))
 (nm-link "A link." :inherit link)
 (nm-rule "A horizontal rule." :inherit shadow)
 (nm-table "A table's lines." :inherit shadow)
 (nm-button "A button: roles differ by colour, never by shape." :inherit highlight :box (:line-width -1))
 (nm-button-primary "The one action a view is for: Send, Allow." :inherit nm-button :weight bold :foreground "#7aa2f7")
 (nm-button-danger "An action that loses something: Deny, Discard." :inherit nm-button :foreground "#f7768e")
 (nm-button-on "A choice taken." :inherit nm-button :weight bold :underline t)
 (nm-button-off "A button that does nothing now." :inherit (nm-button shadow))
 (nm-status-ok "A finished step." :inherit success)
 (nm-status-run "A running step." :inherit warning))

(provide 'nm-theme)
;;; nm-theme.el ends here
