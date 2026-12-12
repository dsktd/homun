;;; pages.el --- the real pages in a terminal frame, driven by tests/tty/pages.py -*- lexical-binding: t -*-

;; Run in a terminal Emacs under a pty, with $NEOMOON_ROOT and HOME in a temp dir (pages.py makes
;; them) and tests/tty/pages-fixtures.el loaded.  `tty-pages-run' serves one request at a time: the
;; driver writes a page name to OUT.page; the page opens in the one window, filled from the fixtures,
;; and OUT.report says what happened: errors, GUI-only calls, face and font complaints, lines that
;; do not fit, the screen text and "button COL ROW LABEL" for the first button.  A click on it logs
;; to OUT.cmds (the command that ran, any error or message).  OUT.page-done marks a request served.

(require 'cl-lib)
(require 'subr-x)

(defvar tty-pages-out nil)
(defvar tty-pages-gui nil "GUI-only calls made so far, as strings.")
(defvar tty-pages-errors nil)
(defvar tty-pages-openers nil "Alist of PAGE . function that shows the page in the selected window.")

(defconst tty-pages-gui-functions
  '(create-image insert-image put-image make-frame x-create-frame posframe-show svg-create
    play-sound-internal)
  "Calls that only make sense on a graphic display.")

(defun tty-pages--log (file fmt &rest args)
  (write-region (apply #'format fmt args) nil (concat tty-pages-out file) t 'quiet))

(defun tty-pages--watch-gui ()
  "Advise every GUI-only function, and every `neomacs-' one that exists, to log its caller."
  (let ((names (copy-sequence tty-pages-gui-functions)))
    (mapatoms (lambda (s) (when (and (fboundp s) (string-prefix-p "neomacs-" (symbol-name s))) (push s names))))
    (dolist (f names)
      (when (and (fboundp f) (not (macrop f)))
        (advice-add f :before
                    (lambda (&rest _)
                      (push (format "%s from %s" f
                                    (mapconcat #'symbol-name
                                               (cl-loop for i from 6 below 16
                                                        for fn = (nth 1 (backtrace-frame i))
                                                        when (and (symbolp fn) fn) collect fn)
                                               " < "))
                            tty-pages-gui))
                    '((name . tty-pages-gui)))))))

(defun tty-pages--shown ()
  "The buffer as the screen shows it: display strings stand in for what they cover."
  (let ((pos (point-min)) out)
    (while (< pos (point-max))
      (let ((next (next-single-property-change pos 'display nil (point-max)))
            (disp (get-text-property pos 'display)))
        (push (cond ((stringp disp) disp)
                    ((and (consp disp) (eq (car disp) 'space)) " ")
                    (disp "[display]")
                    (t (buffer-substring-no-properties pos next)))
              out)
        (setq pos next)))
    (apply #'concat (nreverse out))))

(defun tty-pages--buttons ()
  "The buttons of the buffer: (POS . LABEL) of each run with a mouse-1 key map."
  (let (found (pos (point-min)))
    (while (< pos (point-max))
      (let ((next (or (next-single-property-change pos 'keymap) (point-max)))
            (map (get-text-property pos 'keymap)))
        (when (and (keymapp map) (commandp (lookup-key map [mouse-1])))
          (push (cons pos (string-trim (buffer-substring-no-properties pos next))) found))
        (setq pos next)))
    ;; widgetry widgets (overlays): `widget-at' reads the `button' property of either kind
    (setq pos (point-min))
    (while (and pos (< pos (point-max)))
      (let ((next (next-single-char-property-change pos 'button nil (point-max))))
        (when (get-char-property pos 'button)
          (push (cons pos (string-trim (buffer-substring-no-properties pos next))) found))
        (setq pos (and (> next pos) next))))
    (sort found (lambda (a b) (< (car a) (car b))))))

(defun tty-pages--overflow ()
  "Lines wider than the window: they wrap or end in the truncation mark."
  (let ((width (window-width)) bad)
    (save-excursion
      (goto-char (point-min))
      (while (not (eobp))
        (let ((w (car (window-text-pixel-size nil (point) (line-end-position)))))
          (when (>= w width)
            (push (format "%d cols: %s" w (buffer-substring-no-properties
                                           (point) (min (line-end-position) (+ (point) 60))))
                  bad)))
        (forward-line 1)))
    (nreverse bad)))

(defun tty-pages--face-trouble ()
  "Messages that name a font or face problem."
  (with-current-buffer "*Messages*"
    (let (hits)
      (goto-char (point-min))
      (while (re-search-forward "face\\|font\\|glyph" nil t)
        (push (buffer-substring (line-beginning-position) (line-end-position)) hits))
      (nreverse hits))))

(defun tty-pages--one-window ()
  "Leave one window, side windows (the compose box) included."
  (let ((ignore-window-parameters t))
    (select-window (or (seq-find (lambda (w) (not (window-parameter w 'window-side)))
                                 (window-list nil 'no-minibuf))
                       (selected-window)))
    (delete-other-windows)))

(defun tty-pages--serve (page)
  (setq tty-pages-gui nil tty-pages-errors nil)
  (message nil)                         ; the start-up notice would wrap in the echo area
  ;; What the last page's tap left open (a transient, a minibuffer) must not catch this page's mouse
  (when (fboundp 'transient-quit-all) (ignore-errors (transient-quit-all)))
  (tty-pages--one-window)
  (condition-case err
      (funcall (cdr (assoc page tty-pages-openers)))
    (error (push (format "open: %S" err) tty-pages-errors)))
  (unless (equal page "compose") (tty-pages--one-window))
  (force-window-update t)
  (redraw-display)
  (let ((win (selected-window)) report)
    (with-current-buffer (window-buffer win)
      (let* ((buttons (seq-filter (lambda (b) (pos-visible-in-window-p (car b) win)) (tty-pages--buttons)))
             (first (car buttons)))
        (push (format "buffer %s" (buffer-name)) report)
        (push (format "frame %dx%d window %d" (frame-width) (frame-height) (window-width win)) report)
        (dolist (e (reverse tty-pages-errors)) (push (format "error %s" e) report))
        (dolist (g (reverse tty-pages-gui)) (push (format "gui %s" g) report))
        (dolist (f (tty-pages--face-trouble)) (push (format "face %s" f) report))
        (dolist (o (tty-pages--overflow)) (push (format "overflow %s" o) report))
        (push (format "windows %s"
                      (mapconcat (lambda (w) (format "%s%s" (buffer-name (window-buffer w)) (window-edges w)))
                                 (window-list nil 'no-minibuf) ", "))
              report)
        (push (format "text %S start %s end %s" (buffer-substring-no-properties
                                                  (point-min) (min (point-max) (+ (point-min) 60)))
                      (window-start win) (window-end win))
              report)
        (push (format "buttons %d" (length buttons)) report)
        ;; No button in the text: one in the header line, the row above the window's body
        (unless first
          (when-let* ((line (and header-line-format (format-mode-line header-line-format nil win)))
                      (at (let ((i 0) found)
                            (while (and (not found) (< i (length line)))
                              (let ((map (get-text-property i 'keymap line)))
                                (if (and (keymapp map) (commandp (lookup-key map [header-line mouse-1])))
                                    (setq found i)
                                  (setq i (or (next-single-property-change i 'keymap line) (length line))))))
                            found)))
            (push (format "button %d %d %s" (+ (nth 0 (window-edges win)) (string-width (substring line 0 at)) 1)
                          (nth 1 (window-edges win))
                          (string-trim (substring line at (or (next-single-property-change at 'keymap line) (length line)))))
                  report)))
        (when first
          (goto-char (car first))
          ;; Frame cells: the window's body edges (a header line sits above them) plus the point's cell
          (let ((p (posn-col-row (posn-at-point))) (edges (window-body-edges win)))
            (push (format "button %d %d %s" (+ (nth 0 edges) (car p)) (+ (nth 1 edges) (cdr p)) (cdr first))
                  report)))
        (push (format "screen\n%s" (tty-pages--shown)) report)))
    ;; What a later timer (the compose box's pairing) did to the windows
    (run-with-timer 1 nil (lambda ()
                            (tty-pages--log ".cmds" "windows later: %s\n"
                                            (mapconcat (lambda (w) (format "%s%s" (buffer-name (window-buffer w)) (window-edges w)))
                                                       (window-list nil 'no-minibuf) ", "))))
    (write-region (mapconcat #'identity (nreverse report) "\n") nil
                  (concat tty-pages-out ".report") nil 'quiet)))

(defun tty-pages-run (out)
  "Serve pages for the driver: see the top of this file."
  (setq tty-pages-out out)
  (xterm-mouse-mode 1)
  (menu-bar-mode -1)                    ; its row would shift the cells
  (add-hook 'pre-command-hook
            (lambda ()
              (tty-pages--log ".cmds" "cmd %S %S in %s\n" this-command
                              (and (consp last-command-event) (car last-command-event)) (buffer-name))))
  (setq command-error-function
        (lambda (data context _signal) (tty-pages--log ".cmds" "error %S in %S\n" data context)))
  (add-hook 'post-command-hook
            (lambda () (when-let* ((m (current-message))) (tty-pages--log ".cmds" "message %s\n" m))))
  (tty-pages--watch-gui)
  (write-region "up" nil (concat out ".up") nil 'quiet)
  ;; A timer, not a loop: the command loop must run to read the mouse
  (run-with-timer
   0.1 0.1
   (lambda ()
     (let ((req (concat out ".page")))
       (when (file-exists-p req)
         (let ((page (string-trim (with-temp-buffer (insert-file-contents req) (buffer-string)))))
           (delete-file req)
           (condition-case err (tty-pages--serve page)
             (error (tty-pages--log ".report" "error serving %s: %S\n" page err)))
           (write-region "" nil (concat out ".page-done") nil 'quiet)))))))
