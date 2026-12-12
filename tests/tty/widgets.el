;;; widgets.el --- widgetry in a terminal frame, driven by tests/tty/mouse.py -*- lexical-binding: t -*-

;; Run in a terminal Emacs under a pty.  Builds one widget per line, writes "name col row" of each
;; (window cells, 0 based) to OUT.pos, logs every change by the user to OUT.log and dumps the
;; screen to OUT.screen when the file OUT.dump appears.

(require 'cl-lib)
(require 'widget)
(require 'wid-edit)
(require 'widgetry)
(require 'widgetry-meter)
(require 'widgetry-selector)
(require 'widgetry-toggle)
(require 'widgetry-slider)

(defvar tty-widgets-out nil)

(defun tty-widgets--notify (name)
  (lambda (widget &rest _)
    (write-region (format "%s %S\n" name (widget-value widget)) nil
                  (concat tty-widgets-out ".log") t 'quiet)))

(defun tty-widgets-run (out)
  "Build the widgets, record their cells in OUT.pos, then serve the driver forever."
  (setq tty-widgets-out out)
  (xterm-mouse-mode 1)
  (menu-bar-mode -1)                    ; the cells are window ones: a menu bar would shift the rows
  (add-hook 'pre-command-hook
            (lambda ()
              (write-region (format "cmd %S %S\n" this-command
                                    (and (consp last-command-event) (car last-command-event)))
                            nil (concat out ".cmds") t 'quiet)))
  (setq command-error-function
        (lambda (data context _signal)
          (write-region (format "error %S in %S\n" data context) nil (concat out ".cmds") t 'quiet)))
  (switch-to-buffer "*tty*")
  (let (marks)
    (cl-flet ((mark (name) (push (cons name (point)) marks)))
      (mark 'button)
      (widget-create 'widgetry-button :tag " Go " :notify (tty-widgets--notify 'button))
      (insert "\n")
      (mark 'toggle)
      (widget-create 'widgetry-toggle :value nil :notify (tty-widgets--notify 'toggle))
      (insert "\n")
      (mark 'slider)
      (widget-create 'widgetry-slider :value 0.0 :min 0.0 :max 1.0 :notify (tty-widgets--notify 'slider))
      (insert "\n")
      (mark 'meter)
      (widget-create 'widgetry-meter :value 0.25 :notify (tty-widgets--notify 'meter))
      (insert "\n")
      (mark 'selector)
      (widget-create 'widgetry-selector :value "a" :choices '("a" "b" "c" "d")
                     :notify (tty-widgets--notify 'selector))
      (insert "\n"))
    (use-local-map widget-keymap)
    (widget-setup)
    (goto-char (point-min))
    (redisplay t)
    (let (lines)
      (dolist (m (reverse marks))
        (goto-char (cdr m))
        (let ((p (posn-col-row (posn-at-point))))
          (push (format "%s %d %d\n" (car m) (car p) (cdr p)) lines)))
      (write-region (apply #'concat (nreverse lines)) nil (concat out ".pos") nil 'quiet)))
  ;; A timer, not a loop: the command loop must run to read the mouse
  (run-with-timer
   0.1 0.1
   (lambda ()
     (when (file-exists-p (concat out ".dump"))
       (delete-file (concat out ".dump"))
       (redisplay t)
       (write-region (format "frame %dx%d\n%s\n%S\n" (frame-width) (frame-height)
                             (with-current-buffer "*tty*" (buffer-string))
                             (with-current-buffer "*tty*"
                               (save-excursion (goto-char (point-min)) (forward-line 3)
                                               (buffer-substring (point) (line-end-position)))))
                     nil (concat out ".screen") nil 'quiet)))))
