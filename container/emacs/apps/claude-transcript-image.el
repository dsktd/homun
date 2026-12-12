;;; claude-transcript-image.el --- Inline images in the agent's messages -*- lexical-binding: t -*-

;; This is free and unencumbered software released into the public domain.

;;; Commentary:

;; In a message of the conversation (not tool results), a Markdown image
;;
;;   ![caption](ROOT/shots/login.png)
;;   ![caption](homun:open?path=ROOT%2Fshots%2Flogin.png)
;;
;; of a png, jpg, webp, gif or svg file under `neomoon-root' draws the picture on
;; a line of its own, scaled down to fit the window (width, and
;; `claude-transcript-image-max-height' of its height, aspect kept), and the
;; caption under it in a dim face.  RET or a click opens the file full size
;; (the stage, else another window).  Nothing else is shown as a picture: a
;; file that is missing, outside `neomoon-root' or of another type, and any URL,
;; stays a dim line with the caption and the target.  The phone has none of
;; the files, so it always gets that line.
;;
;; The display spec carries the file's bytes (`:data', read here, so a renderer
;; that cannot open the path still draws it; files over
;; `claude-transcript-image-max-bytes' stay a line) and caps its size (`:max-width',
;; `:max-height'); the display engine decodes it only when the line is drawn
;; (on Neomacs on the GPU, from the plain `image' spec: `neomacs-image-*' is
;; the floating-layer API and not needed), so a large PNG never blocks a
;; transcript refresh and scrolled-away images cost nothing.  On a resize the
;; specs are redone after a short pause, the windows keeping their view.

;;; Code:

(require 'subr-x)
(require 'seq)
(require 'neomoon-paths)
(require 'neomoon-sched)

(defvar claude-transcript-phone)
(defvar claude-transcript--own-message)
(declare-function claude-transcript-open-path "claude-transcript-open")
(declare-function claude-transcript-buffer-p "claude-transcript")
(declare-function claude-transcript--keeping-windows "claude-transcript-follow")
(declare-function widgetry-click-bind "widgetry-click")

(defgroup claude-transcript-image nil "Inline images of the transcript."
  :group 'claude-transcript)

(defcustom claude-transcript-image-max-height 0.6
  "The share of a window's height an inline image may take."
  :type 'float)

(defcustom claude-transcript-image-max-bytes 8000000
  "Largest image file in bytes drawn inline; a bigger one stays a dim line."
  :type 'integer)

(defcustom claude-transcript-image-resize-delay 0.3
  "Seconds a window size must hold before the images are scaled to it."
  :type 'number)

(defface claude-transcript-image-caption '((t (:inherit shadow)))
  "The caption of an inline image, and the line standing in for one."
  :group 'claude-transcript-image)

(defconst claude-transcript-image--types
  '(("png" . png) ("jpg" . jpeg) ("jpeg" . jpeg) ("webp" . webp) ("gif" . gif) ("svg" . svg))
  "File extensions drawn inline, with their image types.")

(defconst claude-transcript-image--re "!\\[\\([^]\n]*\\)\\](\\([^) \t\n]+\\))"
  "A Markdown image: group 1 its caption, group 2 its target.")

(defun claude-transcript-image--target-path (target)
  "The file path TARGET names: an absolute path or a `homun:open?path=' link."
  (cond ((string-prefix-p "/" target) target)
        ((string-match "\\`\\(?:neomoon\\|homun\\):open\\?\\(?:[^#]*&\\)?path=\\([^&#]+\\)" target)
         (let ((path (url-unhex-string (match-string 1 target))))
           (and (string-prefix-p "/" path) path)))))

(defun claude-transcript-image-file (target)
  "The true name of the image file TARGET names, else nil.
Only a readable file of a known image type under `neomoon-root' counts."
  (when-let* ((path (claude-transcript-image--target-path target))
              ((assoc (downcase (or (file-name-extension path) ""))
                      claude-transcript-image--types))
              ((file-regular-p path))
              ((file-readable-p path))
              (file (file-truename path))
              ((file-in-directory-p file (file-truename neomoon-root))))
    file))

(defun claude-transcript-image--limits ()
  "The (WIDTH . HEIGHT) in pixels an image may take in the windows of this buffer.
The smallest window counts; with none, the selected frame."
  (let ((windows (get-buffer-window-list nil nil t)))
    (if windows
        (cons (max 50 (- (apply #'min (mapcar (lambda (w) (window-body-width w t)) windows)) 16))
              (max 50 (round (* claude-transcript-image-max-height
                                (apply #'min (mapcar (lambda (w) (window-body-height w t)) windows))))))
      (cons (max 50 (- (frame-pixel-width) 16))
            (max 50 (round (* claude-transcript-image-max-height (frame-pixel-height))))))))

(defun claude-transcript-image--bytes (file)
  "The bytes of FILE, or nil when it cannot be read or is over the size cap."
  (ignore-errors
    (when (<= (file-attribute-size (file-attributes file)) claude-transcript-image-max-bytes)
      (with-temp-buffer
        (set-buffer-multibyte nil)
        (insert-file-contents-literally file)
        (buffer-string)))))

(defun claude-transcript-image--spec (file)
  "The display spec of FILE, scaled to the windows of this buffer, else nil.
The bytes go in `:data', so the renderer needs no access to the path."
  (when-let* ((data (claude-transcript-image--bytes file))
              (limits (claude-transcript-image--limits)))
    (list 'image :type (cdr (assoc (downcase (file-name-extension file))
                                   claude-transcript-image--types))
          :data data :max-width (car limits) :max-height (cdr limits)
          :ascent 'center)))

(defvar claude-transcript-image-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "RET") #'claude-transcript-image-open)
    (define-key map [mouse-1] #'claude-transcript-image-open)
    (define-key map [mouse-2] #'claude-transcript-image-open)
    (require 'widgetry-click)
    (widgetry-click-bind map))
  "Keymap on an inline image.")

(defun claude-transcript-image-open (&optional event)
  "Open the image at point, or under the mouse EVENT, full size."
  (interactive (list last-nonmenu-event))
  (let* ((posn (and (mouse-event-p event) (event-end event)))
         (win (and posn (posn-window posn)))
         (buf (if (window-live-p win) (window-buffer win) (current-buffer)))
         (pos (if posn (posn-point posn) (point)))
         (file (with-current-buffer buf
                 (and (integerp pos) (<= (point-min) pos (point-max))
                      (get-text-property pos 'claude-transcript-image)))))
    (unless file (user-error "No image here"))
    (require 'claude-transcript-open)
    (claude-transcript-open-path file nil)))

(defun claude-transcript-image--line (caption target)
  "The dim line standing for an image CAPTION whose TARGET is not drawn."
  (propertize (if (string-empty-p caption)
                  (format "image not reachable: %s" target)
                (format "%s (image not reachable: %s)" caption target))
              'face 'claude-transcript-image-caption))

(defun claude-transcript-image-format (text)
  "Return TEXT with its Markdown images drawn, else as a dim line.
Only messages of the conversation draw them (`claude-transcript--own-message'),
and never on the phone.  Images in inline code are left alone."
  (if (not (string-match-p claude-transcript-image--re text))
      text
    (let ((start 0) parts)
      (while (string-match claude-transcript-image--re text start)
        (let* ((from (match-beginning 0)) (to (match-end 0))
               (caption (match-string-no-properties 1 text))
               (target (match-string-no-properties 2 text))
               (file (and claude-transcript--own-message
                          (not claude-transcript-phone)
                          (claude-transcript-image-file target)))
               (spec (and file (claude-transcript-image--spec file)))
               (break (and (> from 0) (/= (aref text (1- from)) ?\n)))
               (shown
                (cond
                 ((eq (get-text-property from 'face text) 'markdown-inline-code-face) nil)
                 ((not claude-transcript--own-message) nil)
                 (spec
                  (concat
                   (propertize (substring-no-properties text from to)
                               'invisible 'claude-transcript-markup)
                   (if break "\n" "")
                   (propertize " " 'display spec
                               ;; inert: a large target is too easy to hit by accident
                               ;; (the user); M-x claude-transcript-image-open still opens it
                               'claude-transcript-image file)
                   "\n"
                   (propertize caption 'face 'claude-transcript-image-caption)))
                 (t (concat (if break "\n" "")
                            (propertize (substring-no-properties text from to)
                                        'invisible 'claude-transcript-markup)
                            (claude-transcript-image--line caption target))))))
          (push (substring text start (if shown from to)) parts)
          (when shown (push shown parts))
          (setq start to)))
      (push (substring text start) parts)
      (apply #'concat (nreverse parts)))))

;;;; Resize


(defun claude-transcript-image--rescale-buffer ()
  "Scale the images of this buffer to its windows, which keep their view."
  (let ((pos (point-min)))
    (when (text-property-not-all (point-min) (point-max) 'claude-transcript-image nil)
      (claude-transcript--keeping-windows
       0
       (lambda ()
         (with-silent-modifications
           (while (setq pos (text-property-not-all pos (point-max) 'claude-transcript-image nil))
             (let ((file (get-text-property pos 'claude-transcript-image))
                   (end (next-single-property-change pos 'claude-transcript-image nil (point-max))))
               (when-let* ((file) (spec (claude-transcript-image--spec file)))
                 (put-text-property pos end 'display spec))
               (setq pos end)))))))))

(defun claude-transcript-image--rescale ()
  "Scale the images of every transcript buffer in a window to its size."
  (dolist (buffer (delete-dups (mapcar #'window-buffer (window-list-1 nil 'no-mini t))))
    (when (claude-transcript-buffer-p buffer)
      (with-current-buffer buffer
        (claude-transcript-image--rescale-buffer)))))

(defun claude-transcript-image--resized (&rest _)
  "Rescale the images once the size held `claude-transcript-image-resize-delay'."
  (neomoon-sched-cancel 'image-rescale)
  (neomoon-sched-after-idle 0 #'claude-transcript-image--rescale 'image-rescale
                            :wait claude-transcript-image-resize-delay))

(add-hook 'window-size-change-functions #'claude-transcript-image--resized)

(provide 'claude-transcript-image)
;;; claude-transcript-image.el ends here
