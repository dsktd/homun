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

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'url-util)
(require 'nm-md)
(require 'nm-theme)
(require 'nm-widget)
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
            :choices (nm-inline--list (funcall arg "choices"))))))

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
          ((eq type 'click) (nm-widget-click (plist-get spec :label) id (nm-inline--group)))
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
       (`(buttons . ,items)
        (let ((ids (mapcar (lambda (i) (format "%s" (car i))) items)))
          (mapconcat (lambda (i) (nm-widget-click (format "%s" (cadr i)) (format "%s" (car i)) ids)) items " ")))
       (_ (nm-inline--draw (nm-inline--form-spec form)))))
   (nm-blocks-forms body) "\n"))

(defun nm-inline-fence (lang body)
  "The drawn fence LANG with BODY: a message component or a widget block, else nil."
  (when (or (member lang nm-blocks-languages) (equal lang "widgetry"))
    (condition-case err
        (if (equal lang "widgetry") (nm-inline--form body) (nm-blocks-render lang body))
      (error (nm-inline--failed lang (format "```%s\n%s\n```" lang body)
                                (if (eq (car err) 'nm-blocks-bad) (format "%s" (cdr err)) (error-message-string err)))))))

(defun nm-inline-state (role block)
  "What the drawing of BLOCK depends on beyond itself, or nil.
That is its answers and its set values.
The transcript keeps it in the node's data, so an answer redraws the node (P9)."
  (let ((text (alist-get 'text block)))
    (when (and (stringp text) (string-match-p "[a-z]+:\\(?:click\\|meter\\|slider\\|toggle\\|selector\\|chips\\|checks\\|link\\)\\|^[ \t]*```[a-z]" text))
      (let ((uuid (alist-get 'id block)))
        (list (nm-widget-answers role uuid)
              (seq-filter (lambda (c) (equal (car (car c)) uuid)) (nm-get "ui/widgets")))))))

(setq nm-md-link-function #'nm-inline-link nm-md-fence-function #'nm-inline-fence)

(provide 'nm-inline)
;;; nm-inline.el ends here
