;;; neomoon-stage-livepage.el --- The Live page: every open pinned scene, one tap from full size -*- lexical-binding: t -*-

;; A list of the pinned (long-running) scenes of the stage, as the `live' tool tab of the stage
;; region on the desktop and the Live tab of the phone.  RET or a tap on a row opens the scene
;; full size in the window; g redraws.  It redraws when a scene is shown or closed.

;;; Code:

(require 'homun-obsolete)

(require 'cl-lib)
(require 'subr-x)
(require 'neomoon-stage)
(require 'neomoon-stage-store)

(defconst neomoon-stage-livepage-buffer "*stage live*")

(defun neomoon-stage-livepage-scenes ()
  "The open scenes with lifetime pinned, most recently used first."
  (seq-filter (lambda (s) (equal (alist-get 'lifetime s) "pinned")) (neomoon-stage-list)))

(defun neomoon-stage-livepage-open (id)
  "Open the scene ID full size in the selected window."
  (interactive (list (get-text-property (point) 'neomoon-live-scene)))
  (if (not (and id (gethash id neomoon-stage-scenes)))
      (user-error "No such scene")
    (let ((buf (or (get-buffer (neomoon-stage-buffer-name id))
                   (neomoon-stage-render (neomoon-stage-scene id)))))
      (neomoon-stage--tab-show buf)
      buf)))

(defvar-keymap neomoon-stage-livepage-row-map
  :doc "Keys on a row of the Live page."
  "RET" #'neomoon-stage-livepage-open
  "<mouse-1>" (lambda (e) (interactive "e")
                (neomoon-stage-livepage-open
                 (with-current-buffer (window-buffer (posn-window (event-start e)))
                   (get-text-property (posn-point (event-start e)) 'neomoon-live-scene)))))
(require 'widgetry-click)
(widgetry-click-bind neomoon-stage-livepage-row-map)

(defun neomoon-stage-livepage-insert ()
  "Insert the rows at point: one line per pinned scene, tappable."
  (let ((rows (neomoon-stage-livepage-scenes)))
    (if (null rows)
        (insert (propertize "No pinned scene is open.\n" 'face 'shadow))
      (dolist (r rows)
        (let ((id (alist-get 'id r)))
          (insert (propertize (format " %s  " (alist-get 'title r))
                              'neomoon-live-scene id 'keymap neomoon-stage-livepage-row-map
                              'mouse-face 'highlight 'follow-link t 'face 'bold
                              'help-echo "RET: open full size")
                  (propertize (format "%s%s\n" id (if (eq (alist-get 'shown r) t) "  shown" ""))
                              'neomoon-live-scene id 'keymap neomoon-stage-livepage-row-map 'face 'shadow)))))))

(define-derived-mode neomoon-stage-livepage-mode special-mode "Live"
  "The pinned scenes of the stage.  RET opens one, g redraws."
  (setq-local cursor-type nil truncate-lines t)
  (setq neomoon-stage-tab "live"))

(defun neomoon-stage-livepage-draw ()
  "Redraw the page when it exists."
  (interactive)
  (when-let* ((buf (get-buffer neomoon-stage-livepage-buffer)))
    (with-current-buffer buf
      (let ((inhibit-read-only t) (line (line-number-at-pos)))
        (erase-buffer)
        (neomoon-stage-livepage-insert)
        (goto-char (point-min)) (forward-line (1- line))))))

(defun neomoon-stage-livepage ()
  "The Live page buffer, drawn."
  (with-current-buffer (get-buffer-create neomoon-stage-livepage-buffer)
    (unless (derived-mode-p 'neomoon-stage-livepage-mode) (neomoon-stage-livepage-mode))
    (define-key (current-local-map) "g" #'neomoon-stage-livepage-draw)
    (neomoon-stage-livepage-draw)
    (let ((inhibit-read-only t)) (when (= (point-min) (point-max)) (neomoon-stage-livepage-insert)))
    (current-buffer)))

(defun neomoon-stage-livepage--changed (&rest _) (neomoon-stage-livepage-draw))

(add-hook 'neomoon-stage-shown-hook #'neomoon-stage-livepage--changed)
(add-hook 'neomoon-stage-closed-hook #'neomoon-stage-livepage--changed)

(provide 'neomoon-stage-livepage)
;;; neomoon-stage-livepage.el ends here
