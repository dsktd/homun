;;; nm-inline.el --- Widget links and fenced widget blocks in a reply; answers are say ops -*- lexical-binding: t -*-

;; An agent writes widgets as plain Markdown, so a reader that draws nothing
;; still shows data:
;;
;;   [Yes](neomoon:click/rebuild-yes)         a button (the scheme is any word: the type names the widget)
;;   [40%](neomoon:slider?id=vol&value=0.4)   toggle, slider, selector, chips, checks (value, on, min, max, choice, choices)
;;   [Docs](neomoon:link?url=https%3A%2F%2Fexample.org)   a button that opens an http, https, ftp or mailto URL
;;   ```widgetry                              (buttons (a "A") (b "B"))  (toggle id "Label" :on t)
;;   ```                                      (slider id "L" :value 3 :min 0 :max 10)  (selector id "L" "x" "y")
;;
;; `nm-md-link-function' and `nm-md-fence-function' are set here (P10: core
;; offers the hook, this draws).  A click answers `[clicked ID on UUID]'; a
;; value widget keeps its value in ui/widgets (`nm-widget-set': state, P1)
;; and a Send button answers `[set ID=VALUE on UUID]'; both are say ops, so a
;; press is one pending record until the user's own block arrives, and that
;; block marks the widget answered, read only, whatever redraws (P1, P4).
;; A block or link that cannot be drawn shows its source and the reason, and
;; is passed once to `nm-inline-signal-hook' (P3, P4).  Message components
;; (`nm-blocks') are drawn through the same fence function.
;;
;; Two more things a reply holds are drawn here.  A ```more block is a fold
;; the agent writes: one row, "› more", that TAB or a press opens to the
;; block's Markdown, indented and dim; its state is the document ui/folds,
;; keyed by message and text.  An image of a reply, ![caption](FILE) with FILE
;; a png, jpg, webp, gif or svg under the root (or neomoon:open?path=FILE), is
;; the picture, scaled to the window, over its caption; the display engine
;; reads the file, this code never does (P1).  Anything else, and every image
;; where the transport has no host files, stays the dim line of `nm-md'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'url-util)
(require 'nm-md)
(require 'nm-paths)
(require 'nm-state)
(require 'nm-transport)
(require 'nm-theme)
(require 'nm-widget)
(require 'nm-confirm)
(require 'nm-countdown)
(require 'nm-blocks)

(defvar nm-inline-signal-hook nil
  "Functions called once per broken block or link with (KIND DETAIL).
The self-healing loop listens here (P3).")

(defvar nm-inline--seen (make-hash-table :test #'equal) "Broken things already signalled.")

(defconst nm-inline--link-re
  (concat "\\`[a-z]+:\\(click\\|meter\\|slider\\|toggle\\|selector\\|chips\\|checks\\|link\\)"
          "\\(?:/\\([^?]*\\)\\)?\\(?:\\?\\(.*\\)\\)?\\'")
  "A widget link: a scheme, the type, an id as the path, arguments.")

(defconst nm-inline--id-re "\\`[A-Za-z0-9_.-]\\{1,64\\}\\'" "What a widget id may look like.")

(defun nm-inline--signal (kind detail)
  "Pass DETAIL of a broken KIND to the hook, once."
  (unless (gethash (cons kind detail) nm-inline--seen)
    (puthash (cons kind detail) t nm-inline--seen)
    (run-hook-with-args 'nm-inline-signal-hook kind detail)))

(defun nm-inline--failed (what source reason)
  "SOURCE shown as code with REASON, for the broken WHAT."
  (nm-inline--signal what reason)
  (concat (propertize source 'face 'nm-code) "\n" (propertize (format "⚠ %s not drawn: %s" what reason) 'face 'nm-error)))

(defun nm-inline--number (s) (and (stringp s) (string-match-p "\\`-?[0-9]+\\(?:\\.[0-9]+\\)?\\'" s) (string-to-number s)))
(defun nm-inline--list (s) (and (stringp s) (split-string s "," t " ")))

;;; Specs: plists (:type :id :label :value :on :min :max :choices :url) from a link or a form

(defun nm-inline--link-spec (label url)
  "The spec of the widget link URL with LABEL, or nil when URL is no widget link."
  (when (string-match nm-inline--link-re url)
    (let* ((type (intern (match-string 1 url))) (path (match-string 2 url))
           (args (url-parse-query-string (or (match-string 3 url) "")))
           (arg (lambda (k) (cadr (assoc k args)))) (id (or path (funcall arg "id") (symbol-name type))))
      (list :type type :id id :label (truncate-string-to-width (string-trim label) 60)
            :url (let ((u (funcall arg "url"))) (and u (string-match-p "\\`\\(?:https?://\\|ftp://\\|mailto:\\)[^ \t\n]+\\'" u) u))
            :on (member (funcall arg "on") '("1" "true" "yes" "on")) :min (nm-inline--number (funcall arg "min"))
            :max (nm-inline--number (funcall arg "max"))
            :value (if (memq type '(chips checks)) (nm-inline--list (funcall arg "value"))
                     (or (nm-inline--number (funcall arg "value")) (funcall arg "choice")))
            :choices (nm-inline--list (funcall arg "choices"))
            :confirm (nm-inline--confirm (funcall arg "confirm"))))))

(defun nm-inline--confirm (s)
  "The confirm kind S names, `hold' or `drag', or nil for a plain click."
  (car (member (and s (intern-soft s)) '(hold drag))))

(defun nm-inline--form-spec (form)
  "The spec of FORM, such as (toggle ID \"Label\" :on t), or an error."
  (pcase form
    (`(,(and type (or 'toggle 'slider 'meter 'selector 'chips 'checks)) ,id ,label . ,rest)
     (let* ((plist (seq-drop-while #'stringp rest)) (choices (seq-take-while #'stringp rest)))
       (list :type type :id (format "%s" id) :label (format "%s" label) :on (plist-get plist :on)
             :min (plist-get plist :min) :max (plist-get plist :max)
             :value (let ((v (or (plist-get plist :value) (plist-get plist :choice))))
                      (if (and (memq type '(chips checks)) (not (listp v))) (list v) v))
             :choices choices)))
    (`(countdown ,id ,label . ,plist)
     (list :type 'countdown :id (format "%s" id) :label (format "%s" label)
           :until (if (numberp (plist-get plist :until)) (plist-get plist :until)
                    (error "countdown needs :until"))))
    (_ (error "unknown form %S" form))))

;;; Drawing

(defun nm-inline--current (spec uuid)
  "The value of SPEC now.
The answer if there is one, else what the user set, else its start."
  (let* ((id (plist-get spec :id)) (answered (assoc id (nm-widget-answers (car nm-widget-context) uuid))))
    (cond (answered (cdr answered))
          (t (nm-widget-value uuid id (pcase (plist-get spec :type)
                                        ('toggle (if (plist-get spec :on) "on" "off"))
                                        ((or 'slider 'meter) (or (plist-get spec :value) (plist-get spec :min) 0))
                                        ('selector (or (plist-get spec :value) (car (plist-get spec :choices))))
                                        (_ (mapconcat #'identity (plist-get spec :value) ","))))))))

(defun nm-inline--pick (spec uuid new)
  "A function that makes NEW the value of SPEC's widget."
  (lambda () (nm-widget-set uuid (plist-get spec :id) new)))

(defun nm-inline--draw-value (spec uuid answered)
  "The widget of SPEC, its value, as chips and buttons; inert when ANSWERED."
  (let* ((type (plist-get spec :type)) (v (nm-inline--current spec uuid)) (label (plist-get spec :label))
         (act (lambda (new) (and (not answered) (nm-inline--pick spec uuid new)))))
    (concat
     (propertize (concat label " ") 'face 'nm-time)
     (pcase type
       ('toggle (nm-widget-button (if (equal v "on") "☑ on" "☐ off") (if (equal v "on") 'chip-on 'chip)
                                  (funcall act (if (equal v "on") "off" "on"))))
       ('meter (let ((lo (or (plist-get spec :min) 0)) (hi (or (plist-get spec :max) 1)))
                 (let ((n (if (numberp v) v (string-to-number v))))
                   (format "%s %g" (make-string (max 0 (min 10 (round (* 10 (/ (- n lo) (max 1e-9 (float (- hi lo)))))))) ?▰) n))))
       ('slider (let* ((lo (or (plist-get spec :min) 0)) (hi (or (plist-get spec :max) 100))
                       (n (if (numberp v) v (string-to-number v))) (step (/ (- hi lo) 10.0)))
                  (concat (nm-widget-button "−" 'chip (funcall act (max lo (- n step)))) (format " %g " n)
                          (nm-widget-button "+" 'chip (funcall act (min hi (+ n step)))))))
       ((or 'selector 'chips)
        (mapconcat (lambda (c) (nm-widget-button c (if (equal c v) 'chip-on 'chip) (funcall act c)))
                   (plist-get spec :choices) " "))
       ('checks
        (let ((have (nm-inline--list v)))
          (mapconcat (lambda (c) (nm-widget-button c (if (member c have) 'chip-on 'chip)
                                                   (funcall act (string-join (if (member c have) (remove c have) (append have (list c))) ","))))
                     (plist-get spec :choices) " "))))
     " "
     (if answered (nm-widget-button "✓ sent" 'disabled nil)
       (let ((role (car nm-widget-context)) (id (plist-get spec :id)))
         (nm-widget-button "Send" 'primary
                           (lambda () (nm-widget-send-once
                                       role (format "[set %s=%s on %s] neomoon:%s?id=%s&value=%s&state=done" id
                                                    (nm-inline--text (nm-inline--current spec uuid)) uuid type id
                                                    (url-hexify-string (nm-inline--text (nm-inline--current spec uuid))))))))))))

(defun nm-inline--text (v)
  "V as the text of an answer: numbers short, no spaces."
  (replace-regexp-in-string " " "_" (if (numberp v) (format "%g" v) (format "%s" v))))

(defun nm-inline--group ()
  "The ids of the click links of the line being drawn: one answer settles them all."
  (let ((pos 0) ids)
    (while (string-match "\\<[a-z]+:click/\\([A-Za-z0-9_.-]+\\)" (or nm-md-line "") pos)
      (push (match-string 1 nm-md-line) ids)
      (setq pos (match-end 0)))
    (nreverse ids)))

(defun nm-inline--draw (spec)
  "The string of the widget SPEC, in the message being drawn."
  (let* ((uuid (cdr nm-widget-context)) (type (plist-get spec :type)) (id (plist-get spec :id))
         (answered (and uuid (assoc id (nm-widget-answers (car nm-widget-context) uuid)))))
    (cond ((not (string-match-p nm-inline--id-re id)) (error "bad id %S" id))
          ((eq type 'link)
           (let ((url (or (plist-get spec :url) (error "no web url"))))
             (nm-widget-button (plist-get spec :label) 'secondary (lambda () (browse-url url)) :help url)))
          ((eq type 'countdown) (nm-countdown (plist-get spec :label) (plist-get spec :until)))
          ((eq type 'click) (nm-widget-click (plist-get spec :label) id (nm-inline--group)
                                             (plist-get spec :confirm)))
          ((null uuid) (propertize (plist-get spec :label) 'face 'nm-link))
          (t (nm-inline--draw-value spec uuid (and answered t))))))

(defun nm-inline-link (label url)
  "The widget string of the link LABEL to URL, or nil when it is not a widget link."
  (let ((spec (nm-inline--link-spec label url)))
    (when spec
      (condition-case err (nm-inline--draw spec)
        (error (nm-inline--signal 'link (format "%s: %s" url (error-message-string err)))
               (propertize label 'face 'nm-error 'help-echo (error-message-string err)))))))

(defun nm-inline--form (body)
  "The widgets of a `widgetry' fence BODY.
A row of buttons, or value widgets, one per line."
  (mapconcat
   (lambda (form)
     (pcase form
       (`(buttons . ,rest)
        (let* ((items (seq-filter #'consp rest))
               (all (plist-get (seq-remove #'consp rest) :confirm))
               (ids (mapcar (lambda (i) (format "%s" (car i))) items)))
          (mapconcat (lambda (i) (nm-widget-click (format "%s" (cadr i)) (format "%s" (car i)) ids
                                                  (nm-inline--confirm
                                                   (format "%s" (or (plist-get (cddr i) :confirm) all)))))
                     items " ")))
       (_ (nm-inline--draw (nm-inline--form-spec form)))))
   (nm-blocks-forms (nm-inline--confirm-sugar body)) "\n"))

(defun nm-inline--confirm-sugar (code)
  "CODE with each `?confirm=hold' (or drag) written as `:confirm hold'."
  (replace-regexp-in-string "\\(?:^\\|[ \t\n]\\)\\?confirm=\\(hold\\|drag\\)\\_>"
                            " :confirm \\1" code))

;;; Folds the agent writes, and images

(defun nm-inline-fold-toggle (key)
  "Open the fold KEY, a symbol of ui/folds, or close it again."
  (let ((folds (nm-get "ui/folds")))
    (nm-ui-set "folds" (if (alist-get key folds) (assq-delete-all key (copy-sequence folds))
                         (cons (cons key t) folds)))))

(defun nm-inline--more (body)
  "The ```more block BODY as a fold of the message being drawn.
Without a message it is the text, dim."
  (let* ((uuid (cdr nm-widget-context))
         (key (and uuid (intern (format "%s/%s" uuid (substring (md5 body) 0 10)))))
         (open (or (null key) (alist-get key (nm-get "ui/folds"))))
         (text (and open (replace-regexp-in-string "^" "  " (nm-md-render (string-trim body)))))
         (row (and key (concat (nm-widget-button (if open "⌄ more" "› more") 'chip
                                                 (lambda () (nm-inline-fold-toggle key)))
                               (and (not open) (propertize (format "  %d lines" (length (split-string (string-trim body) "\n")))
                                                           'face 'nm-time)))))
         (drawn (concat row (and row text "\n") text)))
    (when text (add-face-text-property (- (length drawn) (length text)) (length drawn) 'nm-time t drawn))
    (when key (put-text-property 0 (length drawn) 'nm-fold key drawn))
    drawn))

(defcustom nm-inline-image-max-height 0.6
  "The share of the window's height an inline image may take."
  :type 'number :group 'nm)

(defconst nm-inline--image-types
  '(("png" . png) ("jpg" . jpeg) ("jpeg" . jpeg) ("webp" . webp) ("gif" . gif) ("svg" . svg))
  "The file extensions drawn inline, with their image types.")

(defun nm-inline--image-file (target)
  "The true name of the image file TARGET names, else nil.
TARGET is an absolute path or an open?path= link; only a readable file of
a known type under `nm-root' counts, and only where the host's files are."
  (when-let* (((nm-can 'files))
              (path (cond ((string-prefix-p "/" target) target)
                          ((string-match "\\`[a-z]+:open\\?\\(?:[^#]*&\\)?path=\\([^&#]+\\)" target)
                           (url-unhex-string (match-string 1 target)))))
              ((string-prefix-p "/" path))
              ((assoc (downcase (or (file-name-extension path) "")) nm-inline--image-types))
              ((file-regular-p path)) ((file-readable-p path))
              (file (file-truename path))
              ((file-in-directory-p file (file-truename nm-root))))
    file))

(defun nm-inline-image (caption target)
  "The picture TARGET over CAPTION, in a reply; nil when it is not drawn."
  (when-let* (((car nm-widget-context)) (file (nm-inline--image-file target)))
    (let* ((windows (get-buffer-window-list nil nil t))
           (size (lambda (of-window of-frame)
                   (if windows (apply #'min (mapcar (lambda (w) (funcall of-window w t)) windows))
                     (funcall of-frame)))))
      (concat (propertize
               " " 'nm-image file 'help-echo file
               'display (list 'image :file file :ascent 'center
                              :type (cdr (assoc (downcase (file-name-extension file)) nm-inline--image-types))
                              :max-width (max 50 (- (funcall size #'window-body-width #'frame-pixel-width) 16))
                              :max-height (max 50 (round (* nm-inline-image-max-height
                                                            (funcall size #'window-body-height #'frame-pixel-height))))))
              "\n" (propertize caption 'face 'nm-time)))))

(defun nm-inline-image-open ()
  "Open the file of the inline image at point, full size.
The image itself takes no click: so large a target is hit by accident."
  (interactive)
  (pop-to-buffer (find-file-noselect (or (get-text-property (point) 'nm-image) (user-error "No image here")))))

(defun nm-inline-fence (lang body)
  "The drawn fence LANG with BODY, or nil.
It draws a message component, a widget block or a fold."
  (when (or (member lang nm-blocks-languages) (member lang '("widgetry" "more")))
    (condition-case err
        (pcase lang ("widgetry" (nm-inline--form body)) ("more" (nm-inline--more body))
               (_ (nm-blocks-render lang body)))
      (error (nm-inline--failed lang (format "```%s\n%s\n```" lang body)
                                (if (eq (car err) 'nm-blocks-bad) (format "%s" (cdr err)) (error-message-string err)))))))

(defvar nm-inline--widget-text (make-hash-table :test #'eq :weakness 'key)
  "Whether a text string holds a widget or a fenced block, by the string itself.
A delta rebuilds only the path it changes, so the other blocks' strings are the
same objects at the next flush and are not scanned again.")

(defun nm-inline--widget-text-p (text)
  "Non-nil when TEXT holds a widget link or a fenced block."
  (let ((hit (gethash text nm-inline--widget-text 'unseen)))
    (if (not (eq hit 'unseen)) hit
      (puthash text (and (string-match-p "[a-z]+:\\(?:click\\|meter\\|slider\\|toggle\\|selector\\|chips\\|checks\\|link\\)\\|^[ \t]*```[a-z]" text) t)
               nm-inline--widget-text))))

(defun nm-inline-state (role block)
  "What the drawing of BLOCK depends on beyond itself, or nil.
That is its answers and its set values.
The transcript keeps it in the node's data, so an answer redraws the node (P9)."
  (let ((text (alist-get 'text block)))
    (when (and (stringp text) (nm-inline--widget-text-p text))
      (let ((uuid (alist-get 'id block)))
        (list (nm-widget-answers role uuid)
              (seq-filter (lambda (c) (equal (car (car c)) uuid)) (nm-get "ui/widgets"))
              (seq-filter (lambda (c) (string-prefix-p (concat uuid "/") (symbol-name (car c))))
                          (nm-get "ui/folds")))))))

(setq nm-md-link-function #'nm-inline-link nm-md-fence-function #'nm-inline-fence
      nm-md-image-function #'nm-inline-image)

(provide 'nm-inline)
;;; nm-inline.el ends here
