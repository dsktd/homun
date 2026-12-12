;;; claude-transcript-widgets.el --- Widgets of the transcript: links, blocks, state, press, answer -*- coding: utf-8; lexical-binding: t -*-

;; SPDX-License-Identifier: Unlicense

;;; Commentary:

;; The widgets of an agent's reply (links, widgetry blocks, state log and shared
;; store, make, press, answer, source rewrite, send, row fitting) and the secret
;; glue (it stays here: it writes into the block source and the agent's message,
;; and the pill itself is widgetry/widgetry-secret.el).  Split from claude-transcript.el.

;;; Code:

(require 'claude-transcript-faces)
(require 'neomoon-sched)
(require 'claude-transcript-read)
(require 'claude-transcript-md)
(require 'cl-lib)
(require 'json)
(declare-function claude-transcript-view-widgets-sync "claude-transcript-view")
(declare-function widgetry-scene-read "widgetry-scene")
(require 'seq)
(require 'subr-x)
(require 'neomoon-dir)

(defvar claude-transcript-phone)
(declare-function claude-transcript--shape "claude-transcript")
(declare-function claude-transcript--note-unhandled "claude-transcript")

;;;; Widgets

;; The agent's replies may carry widgets, all plain data in the Markdown, so a
;; terminal shows them as ordinary links and code:
;;
;;   [Yes](homun:click/rebuild-yes)            a button, the link text its label
;;   [Yes][r1] ... [r1]: homun:click/...       the same, as a reference link
;;   [Docs](homun:link?url=https%3A%2F%2Fexample.org)  a pill that opens the URL
;;                                             (https, ftp or mailto), sends nothing
;;   [40%](homun:meter?id=vol&value=0.4)       a meter, slider, toggle, selector or
;;                                             vector (value=1,2,3), then a send button
;;   ```widgetry                               a group: a row of buttons, or a form
;;   (buttons (rebuild-yes "Rebuild now") (later "Later"))
;;   ```
;;
;; Every widget carries its whole state in that syntax (state=done, value,
;; on, choice; :chosen, :done in a block), so the agent can write one preset or
;; answered.  A press sends the user's message `[clicked ID on UUID]' or
;; `[set K=V ... on UUID]', followed by the new state as homun: links; the
;; answered state comes back from those messages in the cal channel log, so it
;; outlives renders without a file of its own.
;;
;; The buffer's text stays the Markdown source: the source of a widget is
;; hidden (shown again by `claude-transcript-toggle-markup') and the widget is
;; drawn after it.  A press rewrites that source with the new state, and
;; copying or saving the buffer leaves the drawn widgets out, so what is
;; written is the Markdown, which renders the same again.

(defcustom claude-transcript-widgetry-directory
  (expand-file-name "widgetry" neomoon-cockpit-dir)
  "Directory of the widgetry library (next to this file), added to `load-path' when
it exists."
  :group 'claude-transcript
  :type 'directory)

(defcustom claude-transcript-reply-program
  (list "python3" (neomoon-launcher-file "bin/claude-cal") "send")
  "The command that reads a message on stdin and sends it to the agent as the
user's."
  :group 'claude-transcript
  :type '(repeat string))

(defcustom claude-transcript-channel-log (neomoon-service-file "cal/log.jsonl")
  "The log of the user's channel messages, where answered widgets are read from."
  :group 'claude-transcript
  :type 'file)

(let ((dir (expand-file-name claude-transcript-widgetry-directory)))
  (when (file-directory-p dir)
    (add-to-list 'load-path dir t)))
(require 'widgetry nil t)
(require 'url-util)

(declare-function widgetry-round "widgetry-slider")
(require 'neomoon-apps)
(require 'claude-transcript-blocks)
(require 'claude-transcript-diff)
(require 'claude-transcript-open)

(defconst claude-transcript--widget-types '(click meter slider toggle selector vector chips checks link download open)
  "The widget types a homun: link or a widgetry block may name.")

(defconst claude-transcript--widget-args '("id" "state" "value" "min" "max" "on" "choice" "choices" "confirm" "url" "path" "watch" "link")
  "The query arguments a homun: link may carry; others are ignored.")

(defconst claude-transcript--widget-id-regexp "\\`[A-Za-z0-9_.-]\\{1,64\\}\\'"
  "What a widget id may look like.")

(defvar claude-transcript--widget-message nil
  "The uuid of the assistant message being inserted, while widgets may be made.")

(defvar claude-transcript--widget-refs nil
  "Alist of reference link names to their homun: URL in the message being inserted.")

(defvar claude-transcript--widget-lines 0
  "Number of prose lines so far in the message being inserted.
The click links of one line form one group.")

(defvar claude-transcript--widget-blocks 0
  "Number of widgetry blocks so far in the message being inserted.")

(defvar claude-transcript--widget-states (make-hash-table :test #'equal)
  "Hash table of (UUID . ID) to the state plist the user's messages gave it.")

(defvar claude-transcript--widget-versions (make-hash-table :test #'equal)
  "Hash table of a message uuid to the number of answers noted for its widgets.")

(defvar claude-transcript--widget-log-time nil
  "Modification time of the channel log when it was last read.")

(defvar-local claude-transcript--widget-groups nil
  "Hash table of (UUID . GROUP) to its widgets, in order.")

(defun claude-transcript--widget-number (string)
  "Return STRING as a number, or nil when it is not one."
  (and (stringp string)
       (string-match-p "\\`-?[0-9]+\\(?:\\.[0-9]+\\)?\\'" string)
       (string-to-number string)))

(defun claude-transcript--widget-label (label)
  "Return LABEL, a string, cut to a sane length, or nil."
  (and (stringp label) (truncate-string-to-width (string-trim label) 60)))

(defun claude-transcript--widget-id (id)
  "Return ID, a symbol or string, as a valid id string, or nil."
  (let ((id (if (and id (symbolp id)) (symbol-name id) id)))
    (and (stringp id) (string-match-p claude-transcript--widget-id-regexp id) id)))

(defun claude-transcript--widget-vector (value)
  "Return VALUE, a comma list string or a sequence of numbers, as a vector.
Return nil unless it holds two or three numbers."
  (let ((numbers (if (stringp value)
                     (mapcar #'claude-transcript--widget-number (split-string value "," nil " "))
                   (and (or (vectorp value) (proper-list-p value)) (append value nil)))))
    (and (<= 2 (length numbers) 3) (seq-every-p #'numberp numbers)
         (vconcat (mapcar #'float numbers)))))

(defun claude-transcript--vector-text (vector)
  "Return VECTOR as a comma list of rounded numbers."
  (mapconcat (lambda (n) (format "%s" (widgetry-round n 2))) vector ","))

(defun claude-transcript--widget-true-p (string)
  "Whether STRING says on."
  (and (member string '("1" "t" "true" "on" "yes")) t))

(defun claude-transcript--web-url (url)
  "Return URL when it is an http, https, ftp or mailto URL, else nil."
  (and (stringp url)
       (string-match-p "\\`\\(?:\\(?:https?\\|ftp\\)://\\|mailto:\\)[^ \t\n]+\\'" url)
       url))

(defun claude-transcript--link-parse (url label)
  "Return the widget spec of the homun: URL with LABEL, or nil.
The spec is a plist; only the types and arguments listed in
`claude-transcript--widget-types' and `claude-transcript--widget-args' count."
  (when (string-match "\\`\\(?:neomoon\\|homun\\):\\([a-z]+\\)\\(?:/\\([^?]*\\)\\)?\\(?:\\?\\(.*\\)\\)?\\'" url)
    (let* ((type (intern-soft (match-string 1 url)))
           (path (match-string 2 url))
           (args (seq-filter (lambda (arg) (member (car arg) claude-transcript--widget-args))
                             (url-parse-query-string (or (match-string 3 url) ""))))
           (arg (lambda (name) (cadr (assoc name args))))
           (id (if (eq type 'download)
                   (and path (claude-transcript--widget-id path))
                 (claude-transcript--widget-id
                  (or path (funcall arg "id") (and (memq type '(link open)) (symbol-name type)))))))
      (when (and id (memq type claude-transcript--widget-types))
        (list :type type :id id :label (claude-transcript--widget-label label)
              :url (claude-transcript--web-url (funcall arg "url"))
              :path (funcall arg "path")
              :watch (claude-transcript--widget-true-p (funcall arg "watch"))
              :done (equal (funcall arg "state") "done")
              :link (claude-transcript--widget-id (funcall arg "link"))
              :value (if (eq type 'vector)
                         (claude-transcript--widget-vector (funcall arg "value"))
                       (claude-transcript--widget-number (funcall arg "value")))
              :min (claude-transcript--widget-number (funcall arg "min"))
              :max (claude-transcript--widget-number (funcall arg "max"))
              :on (claude-transcript--widget-true-p (funcall arg "on"))
              :confirm (pcase (funcall arg "confirm") ("hold" 'hold) ("drag" 'drag))
              :choice (funcall arg "choice")
              :picked (and (memq type '(chips checks)) (funcall arg "value")
                           (split-string (funcall arg "value") "," t " "))
              :choices (and (funcall arg "choices")
                            (split-string (funcall arg "choices") "," t " ")))))))

(defun claude-transcript--spec (spec group)
  "Return a copy of SPEC in GROUP."
  (plist-put (copy-sequence spec) :group group))

(defun claude-transcript--source (source group items &optional forms component)
  "Return SOURCE hidden, to be drawn as ITEMS of GROUP.
ITEMS are strings and widget specs, drawn in order after it.  FORMS are the
data of a widgetry block, nil for a link; COMPONENT the language of a message
component."
  (propertize source 'invisible 'claude-transcript-markup
              ;; the phone hides it for sure: not by the invisibility spec alone
              'display (and claude-transcript-phone "")
              'claude-transcript-widget (list :group group :items items :forms forms :component component)))

(defun claude-transcript--link-widget (source label url line)
  "Return the link SOURCE to URL with LABEL as a widget, or nil when it is none.
LINE, the prose line of the message, groups the click links."
  (when-let* ((spec (claude-transcript--link-parse url label))
              ((pcase (plist-get spec :type)
                 ('link (plist-get spec :url))
                 ('open (plist-get spec :path))
                 (_ t))))
    (if (memq (plist-get spec :type) '(click link download open))
        (let ((group (format "line%d" line)))
          (claude-transcript--source source group (list (claude-transcript--spec spec group))))
      (let ((group (plist-get spec :id)))
        (claude-transcript--source
         source group
         (list (claude-transcript--spec spec group) " "
               (claude-transcript--spec (list :type 'submit :id "send" :done (plist-get spec :done))
                                        group)))))))

(defun claude-transcript--link-refs (text)
  "Return an alist of the homun: reference definitions in TEXT."
  (let ((start 0) refs)
    (while (string-match "^\\[\\([^]\n]+\\)\\]:[ \t]*\\(\\(?:neomoon\\|homun\\):[^ \t\n]+\\)[ \t]*$" text start)
      (push (cons (match-string 1 text) (match-string 2 text)) refs)
      (setq start (match-end 0)))
    refs))

(defun claude-transcript--fmt-neomoon-links (text)
  "Return TEXT with its homun: links as widgets to draw.
Reference definitions of homun: links are hidden; other links, and links
in inline code, stay."
  (if (not claude-transcript--widget-message)
      text
    (let ((start 0) parts)
      (while (string-match (concat "\\[\\([^]\n]+\\)\\]\\(?:(\\(\\(?:neomoon\\|homun\\):[^) \t\n]+\\))"
                                   "\\|\\[\\([^]\n]+\\)\\]\\)"
                                   "\\|^\\[[^]\n]+\\]:[ \t]*\\(?:neomoon\\|homun\\):[^ \t\n]+[ \t]*\n?")
                           text start)
        (let* ((from (match-beginning 0))
               (to (match-end 0))
               (label (match-string 1 text))
               (url (or (match-string 2 text)
                        (cdr (assoc (match-string 3 text) claude-transcript--widget-refs))))
               (code (eq (get-text-property from 'face text) 'markdown-inline-code-face))
               (widget (cond (code nil)
                             ((not label)
                              (propertize (match-string 0 text)
                                          'invisible 'claude-transcript-markup))
                             ((and url (string-match "\\`\\(?:neomoon\\|homun\\):scene/\\([^?]+\\)\\'" url)
                                   (neomoon-apps-first 'scene-embed (substring text from to) (match-string 1 url))))
                             (url (claude-transcript--link-widget
                                   (match-string 0 text) (substring-no-properties label) url
                                   (+ claude-transcript--widget-lines
                                      (seq-count (lambda (c) (eq c ?\n)) (substring text 0 from))))))))
          (push (substring text start (if widget from to)) parts)
          (when widget (push widget parts))
          (setq start to)))
      (push (substring text start) parts)
      (setq claude-transcript--widget-lines
            ;; One more, so the next piece never shares a line number
            (+ claude-transcript--widget-lines 1 (seq-count (lambda (c) (eq c ?\n)) text)))
      (apply #'concat (nreverse parts)))))

(defun claude-transcript--choice-spec (id label rest)
  "Return the spec of (choice ID LABEL . REST), or nil.
REST is [:chosen VALUE] [:done t] then (VALUE TEXT) options."
  (let ((chosen nil) (done nil) options)
    (while (keywordp (car-safe rest))
      (pcase (car rest)
        (:chosen (setq chosen (claude-transcript--choice-value (cadr rest))))
        (:done (setq done (and (cadr rest) t))))
      (setq rest (cddr rest)))
    (dolist (option (and (proper-list-p rest) rest))
      (pcase option
        (`(,value ,(and text (pred stringp)))
         (when-let* ((value (claude-transcript--choice-value value)))
           (push (cons value text) options)))))
    (when-let* ((id (claude-transcript--widget-id id))
                (options (nreverse options)))
      (list :type 'choice :id id :label (claude-transcript--widget-label label)
            :options options :choice chosen :picked (and done t)))))

(defun claude-transcript--choice-value (value)
  "VALUE, a symbol, number or string, as a valid option id string, or nil."
  (claude-transcript--widget-id (if (numberp value) (number-to-string value) value)))

(defun claude-transcript--block-normalize (form)
  "FORM with the looser shapes of a chips or checks group made the usual one:
the label may be left out, and the choices given as `:options' or as (ID
\"Label\") pairs, of which the labels are the choices; the pairs may also follow
the id (or label) directly, like the items of `buttons'."
  (pcase form
    (`(,(and type (or 'chips 'checks)) ,id . ,rest)
     (let* ((label (if (stringp (car-safe rest)) (pop rest) ""))
            (plist (cond ((and rest (proper-list-p rest) (seq-every-p #'consp rest))
                          (list :choices rest))
                         ((and (proper-list-p rest) (cl-evenp (length rest))) rest)))
            (choices (or (plist-get plist :choices) (plist-get plist :options))))
       (if (not (and plist (proper-list-p choices)))
           form
         (let ((plist (copy-sequence plist)))
           (cl-remf plist :options)
           `(,type ,id ,label
                   :choices ,(mapcar (lambda (c) (pcase c
                                                   (`(,_ ,(and l (pred stringp))) l)
                                                   ((pred symbolp) (symbol-name c))
                                                   (_ c)))
                                     choices)
                   ,@(cl-loop for (k v) on plist by #'cddr
                              unless (eq k :choices) append (list k v)))))))
    (_ form)))

(defun claude-transcript--block-item (item)
  "Return the spec of the form ITEM, (TYPE ID LABEL . PLIST), or nil."
  (pcase (claude-transcript--block-normalize item)
    (`(choice ,id ,(and label (pred stringp)) . ,rest)
     (claude-transcript--choice-spec id label rest))
    (`(,(and type (or 'meter 'slider 'toggle 'selector 'vector 'chips 'checks 'text)) ,id ,(and label (pred stringp)) . ,plist)
     ;; A tail that is no plist ((ID "Label") pairs after the label) is no widget: its
     ;; answer would `plist-put' into it from the sentinel of the reply
     (when-let* ((id (claude-transcript--widget-id id))
                 ((plistp plist)))
       (let ((value (plist-get plist :value))
             (choices (plist-get plist :choices))
             (choice (plist-get plist :choice)))
         (list :type type :id id :label (claude-transcript--widget-label label)
               :value (if (eq type 'vector)
                          (claude-transcript--widget-vector value)
                        (and (numberp value) value))
               :min (and (numberp (plist-get plist :min)) (plist-get plist :min))
               :max (and (numberp (plist-get plist :max)) (plist-get plist :max))
               :on (and (plist-get plist :on) t)
               :text (and (eq type 'text) (stringp value) value)
               :placeholder (and (stringp (plist-get plist :placeholder))
                                 (plist-get plist :placeholder))
               :choice (and (stringp choice) choice)
               :picked (and (memq type '(chips checks)) (proper-list-p value)
                            (seq-filter #'stringp value))
               :choices (and (proper-list-p choices) (seq-filter #'stringp choices))))))))

(defun claude-transcript--confirm-mode (confirm)
  "The widgetry `:confirm' of a transcript button asking CONFIRM: a plain click
unless the spec asked for `hold' (risky, recoverable) or `drag' (the worst)."
  (pcase confirm ('hold 'hold) ('drag t)))

(defun claude-transcript--block-row (form group)
  "Return the items of the widgetry FORM in GROUP, or nil.
FORM is (buttons [:chosen ID] [:confirm hold|drag] (ID LABEL)...) or (form
[:done t] [:submit LABEL] ITEM...), see `claude-transcript--block-item'."
  (pcase (claude-transcript--block-normalize form)
    (`(link ,id ,(and label (pred stringp)) . ,plist)
     (when-let* ((id (claude-transcript--widget-id id)) ((proper-list-p plist))
                 (url(claude-transcript--web-url (plist-get plist :url))))
       `("  " ,(claude-transcript--spec
               (list :type 'link :id id :label (claude-transcript--widget-label label) :url url)
               group)
         "\n")))
    (`(,(and type (or 'text 'chips 'checks 'meter 'slider 'toggle 'selector 'vector))
       ,id ,(and label (pred stringp)) . ,plist)
     ;; Alone, a value row is a form of one field with its send button
     (claude-transcript--block-row
      `(form ,@(and (plist-get plist :done) '(:done t)) (,type ,id ,label ,@plist)) group))
    (`(secret ,id ,(and label (pred stringp)) . ,plist)
     (when-let* ((id (claude-transcript--widget-id id)) ((plistp plist))
                 (name(claude-transcript--secret-name (plist-get plist :name))))
       `("  " ,(claude-transcript--spec
               (list :type 'secret :id id :label (claude-transcript--widget-label label)
                     :name name :saved (and (plist-get plist :saved) t))
               group)
         "\n")))
    (`(countdown . ,_) (neomoon-apps-first 'countdown-row form group))
    (`(buttons . ,rest)
     (let ((chosen nil) (confirm nil) (link nil))
       (while (keywordp (car-safe rest))
         (pcase (car rest)
           (:link (setq link (and (stringp (cadr rest)) (claude-transcript--widget-id (cadr rest)))))
           (:chosen (setq chosen (claude-transcript--widget-id (cadr rest))))
           (:confirm (setq confirm (car (memq (cadr rest) '(hold drag))))))
         (setq rest (cddr rest)))
       (let ((buttons rest))
       (when-let* ((parts (delq nil
                                (mapcar (lambda (button)
                                          (pcase button
                                            (`(,id ,(and label (pred stringp)) . ,item)
                                             (when-let* ((id (claude-transcript--widget-id id))
                                                         ((plistp item)))
                                               (claude-transcript--spec
                                                (list :type 'click :id id :label label
                                                      :done (equal id chosen)
                                                      :confirm (or (car (memq (plist-get item :confirm)
                                                                              '(hold drag)))
                                                                   confirm)
                                                      :link link)
                                                group)))))
                                        (and (proper-list-p buttons) buttons)))))
         `("  " ,(list :type 'buttons :group group :buttons parts) "\n")))))
    (`(form . ,rest)
     (let (done submit)
       (while (keywordp (car-safe rest))
         (pcase (car rest)
           (:done (setq done (and (cadr rest) t)))
           (:submit (setq submit (and (stringp (cadr rest)) (cadr rest)))))
         (setq rest (cddr rest)))
       (when-let* ((items (and (proper-list-p rest)
                               (mapcar (lambda (item)
                                         (or (claude-transcript--block-item item)
                                             (list :unknown item)))
                                       rest))))
         (let ((width (apply #'max 0 (mapcar (lambda (spec) (string-width (plist-get spec :label)))
                                              (seq-remove (lambda (item) (plist-get item :unknown))
                                                          items)))))
           `(,@(mapcan (lambda (item)
                         (if (plist-get item :unknown)
                             (claude-transcript--unknown-row (cadr item) group)
                           (list (concat "  " (string-pad (plist-get item :label) (+ 2 width)))
                                 (claude-transcript--spec (plist-put item :done done) group)
                                 "\n")))
                       items)
             "  " ,(claude-transcript--spec (list :type 'submit :id "send" :done done
                                                  :label (or submit "Send"))
                                            group)
             "\n")))))))

(defvar claude-transcript--unknown-logged nil
  "The unknown widgetry texts already logged this session.")

(declare-function claude-bus-unhandled "claude-bus")

(defun claude-transcript--unknown-pairs (form)
  "The (ID \"Label\") pairs anywhere in FORM, as (ID LABEL) with valid ids."
  (let (pairs)
    (named-let walk ((x form))
      (when (proper-list-p x)
        (pcase x
          (`(,(and id (or (pred symbolp) (pred numberp))) ,(and label (pred stringp)))
           (when (claude-transcript--widget-id id) (push (list id label) pairs)))
          (_ (mapc #'walk x)))))
    (nreverse pairs)))

(defun claude-transcript--unknown-row (form &optional group)
  "A visible row for the widgetry FORM nothing can draw; logged once per session.
Its (ID \"Label\") pairs become plain buttons in GROUP; without any, its
source shows as code."
  (let* ((text (format "unknown widgetry element: %S" form))
         (pairs (and group (claude-transcript--unknown-pairs form)))
         (row (and pairs (claude-transcript--block-row `(buttons ,@pairs) group))))
    (claude-transcript--note-unhandled "unknown widgetry element"
                                       (claude-transcript--shape form) (format "%S" form))
    (unless (member text claude-transcript--unknown-logged)
      (push text claude-transcript--unknown-logged)
      (message "widgetry: %s" text)
      (when (fboundp 'claude-bus-unhandled)
        (ignore-errors (claude-bus-unhandled "transcript" (list :msg text) "unknown widgetry element"))))
    (if row
        (cons (claude-transcript--drawn
               (propertize (format "  unknown widgetry element %s, as buttons:\n" (car-safe form))
                           'face 'shadow))
              row)
      (list (claude-transcript--drawn
             (concat "  " (propertize "⚠ unknown widgetry element: " 'face 'shadow)
                     (propertize (format "%S" form) 'face 'font-lock-constant-face) "\n"))))))

(defun claude-transcript--block-rows (forms rows group)
  "Return ROWS, one per form of FORMS, with the choice forms made one form.
The choices and bare value rows (meter, slider, toggle, selector, vector) of a
block share one Send; their rows become the row of the first."
  (let* ((choices (seq-filter (lambda (form)
                                (and (memq (car-safe form)
                                           '(choice meter slider toggle selector vector))
                                     (claude-transcript--block-item form)))
                              forms))
         (done (seq-some (lambda (form) (plist-get (claude-transcript--block-item form) :picked))
                         choices))
         (combined (and choices
                        (claude-transcript--block-row
                         `(form ,@(and done '(:done t)) ,@choices) group))))
    (cl-loop for form in forms
             for row in rows
             if (not (memq form choices)) collect row
             else if combined collect (prog1 combined (setq combined nil)))))

(defun claude-transcript-demo-group-p (group)
  "Non-nil when GROUP is the group of a widgetry-demo block."
  (and (stringp group) (string-prefix-p "demo" group)))

;; `?confirm=hold' after a button's label is the link syntax's way to ask for a
;; friction tier; as Lisp it does not read, so it is read as `:confirm hold'.
(defun claude-transcript--confirm-sugar (code)
  "CODE with each `?confirm=hold' (or drag) written as `:confirm hold'."
  (replace-regexp-in-string "\\(?:^\\|[ \t\n]\\)\\?confirm=\\(hold\\|drag\\)\\_>"
                            " :confirm \\1" code))

(defun claude-transcript--fmt-widgetry (source code &optional demo)
  "Return the widgetry block SOURCE, whose data is CODE, as widgets, or nil.
CODE is read as data, never evaluated.  DEMO non-nil makes a demo block:
its widgets work but send nothing."
  (when claude-transcript--widget-message
    (condition-case nil
        (let ((group (format (if demo "demo%d" "block%d") (setq claude-transcript--widget-blocks
                                             (1+ claude-transcript--widget-blocks))))
              (read-circle nil)
              (start 0)
              forms rows)
          (setq code (claude-transcript--confirm-sugar code))
          (while (string-match-p "[^ \t\n]" code start)
            (pcase-let ((`(,form . ,end) (read-from-string code start)))
              (push form forms)
              ;; A valid choice has no row of its own: `claude-transcript--block-rows' joins them
              (push (or (claude-transcript--block-row form group)
                        (and (eq (car-safe form) 'choice) (claude-transcript--block-item form) 'choice)
                        (claude-transcript--unknown-row form group))
                    rows)
              (setq start end)))
          (setq forms (nreverse forms)
                rows (claude-transcript--block-rows forms (nreverse rows) group))
          (and rows (claude-transcript--source source group (if demo
                                                   (cons (claude-transcript--drawn "demo ")
                                                         (apply #'append rows))
                                                 (apply #'append rows))
                                               forms)))
      (error nil))))

;;; State

(defun claude-transcript--widget-record (line)
  "Note the widget states of the user's message LINE, if it answers widgets."
  (when (string-match "\\`\\[\\(?:clicked\\|set\\) [^]\n]* on \\([^] \n]+\\)\\]" line)
    (let ((uuid (match-string 1 line))
          (start (match-end 0)))
      (while (string-match "\\(?:neomoon\\|homun\\):[^ \t\n]+" line start)
        (setq start (match-end 0))
        (when-let* ((spec (claude-transcript--link-parse (match-string 0 line) nil)))
          ;; A linked button answers its original message's too: the same id there
          (dolist (at (delq nil (list uuid (plist-get spec :link))))
            (unless (equal spec (gethash (cons at (plist-get spec :id)) claude-transcript--widget-states))
              (cl-incf (gethash at claude-transcript--widget-versions 0)))
            (puthash (cons at (plist-get spec :id)) spec claude-transcript--widget-states)))))))

(defvar claude-transcript--widget-links (make-hash-table :test #'equal)
  "Hash table of a message uuid to the uuids its linked buttons name.")

(defun claude-transcript-widget-version (uuid)
  "How many answers to the widgets of message UUID, or of the messages its
linked buttons name, were noted: a node's signature."
  (apply #'+ (gethash uuid claude-transcript--widget-versions 0)
         (mapcar (lambda (link) (gethash link claude-transcript--widget-versions 0))
                 (gethash uuid claude-transcript--widget-links))))

(defun claude-transcript--widget-state-get (uuid spec)
  "The state noted for SPEC of message UUID, else that of its linked message."
  (or (gethash (cons uuid (plist-get spec :id)) claude-transcript--widget-states)
      (when-let* ((link (plist-get spec :link)))
        (cl-pushnew link (gethash uuid claude-transcript--widget-links) :test #'equal)
        (gethash (cons link (plist-get spec :id)) claude-transcript--widget-states))))

(defun claude-transcript--widget-log-read ()
  "Read the answered widgets from the channel log when it changed."
  (let* ((file (expand-file-name claude-transcript-channel-log))
         (time (file-attribute-modification-time (file-attributes file))))
    (when (and time (not (equal time claude-transcript--widget-log-time)))
      (setq claude-transcript--widget-log-time time)
      (with-temp-buffer
        (insert-file-contents file)
        (goto-char (point-min))
        (while (search-forward "\"first\":\"[" nil t)
          (when-let* ((entry (ignore-errors
                               (json-parse-string (buffer-substring (line-beginning-position)
                                                                    (line-end-position))
                                                  :object-type 'alist)))
                      (first (alist-get 'first entry)))
            (claude-transcript--widget-record first))
          (forward-line 1))))))

(defun claude-transcript--widget-state (uuid spec)
  "Return SPEC of message UUID with the state the user's messages gave it."
  (if (eq (plist-get spec :type) 'buttons)
      (plist-put (copy-sequence spec) :buttons
                 (mapcar (lambda (b) (claude-transcript--widget-state uuid b))
                         (plist-get spec :buttons)))
    (claude-transcript--widget-state-1 uuid spec)))

(defun claude-transcript--widget-state-1 (uuid spec)
  "Return the plain SPEC of message UUID with its state."
  (if-let* ((state (claude-transcript--widget-state-get uuid spec)))
      (let ((spec (copy-sequence spec)))
        (dolist (key '(:done :value :on :choice :picked :text))
          (when (or (plist-get state key) (memq key '(:done :on)))
            (setq spec (plist-put spec key (plist-get state key)))))
        spec)
    spec))

;;; Shared state

;; An answer is kept once for every device: its text in <store>/<uuid>/<id>.  The desktop writes
;; it when it sends; the gateway writes a phone's, and tells the phone of the desktop's as a
;; `widget' record.  Each side draws the answered widgets of the buffers it has from that state.

(defcustom claude-transcript-widget-store (neomoon-root-file ".homun/state/widgets/")
  "Directory of the answers to transcript widgets, shared by every device."
  :group 'claude-transcript
  :type 'directory)

(defvar claude-transcript--widget-store-time nil
  "Modification time of the newest store directory read.")

(defvar claude-transcript--widget-timer nil
  "The scheduler name of the tick that draws other devices' answers, or nil.")

(defun claude-transcript--widget-answered (text)
  "Keep TEXT, the user's answer to a widget, for every device."
  (claude-transcript--widget-record text)
  (when (string-match "\\`\\[\\(?:clicked\\|set\\) \\([A-Za-z0-9_.-]+\\)[^]\n]* on \\([A-Za-z0-9_-]+\\)\\]" text)
    (let ((id (match-string 1 text))
          (link (and (string-match "[?&]link=\\([A-Za-z0-9_.-]+\\)" text) (match-string 1 text))))
      (dolist (uuid (delq nil (list (and (string-match "\\` *\\[[^]\n]* on \\([A-Za-z0-9_-]+\\)\\]" text)
                                         (match-string 1 text))
                                    link)))
        (let ((file (expand-file-name (concat uuid "/" id) claude-transcript-widget-store)))
          (unless (file-exists-p file)
            (neomoon-sched-guard "widget-store-write"
              (make-directory (file-name-directory file) t)
              (write-region text nil file nil 'silent))))))))

(defvar claude-transcript--widget-store-root-time nil
  "Modification time of the store directory at the last full scan.")

(defvar claude-transcript--widget-store-full-at 0
  "Time (float seconds) of the last full scan of the store directory.")

(defvar claude-transcript--widget-store-hot nil
  "Subdirectories of the store changed in the last ten minutes, as full names.")

(defconst claude-transcript--widget-store-full-every 60
  "Seconds after which the whole store is scanned again.")

(defun claude-transcript--widget-store-candidates (dir)
  "Return the (NAME . ATTRIBUTES) subdirectories of DIR worth a look this tick.
A scan of every entry runs when DIR itself changed or a minute passed; between
two, only the directories changed in the last ten minutes are statted."
  (let ((root (file-attribute-modification-time (file-attributes dir)))
        (now (float-time)))
    (if (or (null claude-transcript--widget-store-root-time)
            (not (equal root claude-transcript--widget-store-root-time))
            (> (- now claude-transcript--widget-store-full-at)
               claude-transcript--widget-store-full-every))
        (let ((all (directory-files-and-attributes dir t "\\`[^.]" t)))
          (setq claude-transcript--widget-store-root-time root
                claude-transcript--widget-store-full-at now
                claude-transcript--widget-store-hot
                (delq nil (mapcar (lambda (sub)
                                    (and (eq (car (cdr sub)) t)
                                         (< (- now (float-time (file-attribute-modification-time (cdr sub)))) 600)
                                         (car sub)))
                                  all)))
          all)
      (delq nil (mapcar (lambda (name) (let ((attrs (file-attributes name))) (and attrs (cons name attrs))))
                        claude-transcript--widget-store-hot)))))

(defun claude-transcript--widget-store-read ()
  "Read the answers kept since the last read; non-nil when there were new ones."
  (let ((dir (expand-file-name claude-transcript-widget-store))
        (before (hash-table-count claude-transcript--widget-states))
        (newest claude-transcript--widget-store-time))
    (dolist (sub (and (file-directory-p dir) (claude-transcript--widget-store-candidates dir)))
      (let ((time (file-attribute-modification-time (cdr sub))))
        (when (and (eq (car (cdr sub)) t)
                   (or (null claude-transcript--widget-store-time)
                       (time-less-p claude-transcript--widget-store-time time)))
          (when (or (null newest) (time-less-p newest time)) (setq newest time))
          (when (< (- (float-time) (float-time time)) 600)
            (cl-pushnew (car sub) claude-transcript--widget-store-hot :test #'equal))
          (dolist (file (directory-files (car sub) t "\\`[^.]"))
            (with-temp-buffer
              (insert-file-contents file)
              (claude-transcript--widget-record (buffer-string)))))))
    (setq claude-transcript--widget-store-time newest)
    (> (hash-table-count claude-transcript--widget-states) before)))

(defun claude-transcript-widget-apply ()
  "Show answered, in every transcript buffer, the widgets the shared state says
are."
  (dolist (buffer (buffer-list))
    ;; Only a buffer that holds widget groups is entered: most have none.
    (when (and (buffer-local-boundp 'claude-transcript--widget-groups buffer)
               (buffer-local-value 'claude-transcript--widget-groups buffer))
     (with-current-buffer buffer
      (when (and claude-transcript--widget-groups (not (claude-transcript-buffer-p)))
        (maphash
         (lambda (key widgets)
           (let ((chosen (seq-find
                          (lambda (w)
                            (plist-get (claude-transcript--widget-state-get
                                        (car key) (widget-get w :claude-spec))
                                       :done))
                          widgets)))
             (when (and chosen
                        (not (claude-transcript-demo-group-p (cdr key)))
                        (marker-buffer (widget-get (or (widget-get chosen :group) chosen) :from))
                        (not (seq-some (lambda (w)
                                         (and (claude-transcript--button-p w)
                                              (or (widgetry-inert-p w)
                                                  (plist-get (widget-get w :claude-spec) :done))))
                                       widgets)))
               (condition-case err
                   (claude-transcript--widget-answer chosen widgets)
                 (error (message "widget answer: %S" err))))))
         claude-transcript--widget-groups))))))

(defun claude-transcript-widget-sync ()
  "Draw the answers other devices gave, when there are new ones."
  ;; Apply on every tick, not only when the store grew: a group drawn after
  ;; the read, or one whose first apply failed, is retried; answered groups
  ;; are skipped.
  (claude-transcript--widget-store-read)
  (claude-transcript-widget-apply)
  (dolist (buffer (buffer-list))
    (when (claude-transcript-buffer-p buffer)
      (with-current-buffer buffer (claude-transcript-view-widgets-sync)))))

(defun claude-transcript--widget-timer ()
  "Start the timer that follows the shared answers, once."
  (unless claude-transcript--widget-timer
    (setq claude-transcript--widget-timer
          (neomoon-sched-every 5 #'claude-transcript--widget-tick 'transcript-widget-tick))))

(when (fboundp 'neomoon-sched-retime) (neomoon-sched-retime 'transcript-widget-tick 5))

(defvar claude-transcript--widget-ticks 0 "Ticks of the widget sync timer so far.")

(defun claude-transcript--widget-tick ()
  "Sync the widgets; on every fifth tick only, once the frame was idle for 30 s."
  (when (or (zerop (% (cl-incf claude-transcript--widget-ticks) 5))
            (< (float-time (or (current-idle-time) 0)) 30))
    (with-demoted-errors "widget sync: %S"
      (claude-transcript-widget-sync))))

;;; Secrets

(defcustom claude-transcript-secrets-dir "/run/claude-secrets"
  "Where a secret widget writes its secret: one 0600 file per slot name.
The editor container mounts it read-write and the Manager read-only; no
other role sees it.  Only the Manager's `claude-secret take' reads it."
  :type 'directory
  :group 'claude-transcript)

(defun claude-transcript--secret-name (name)
  "NAME as a string when it is a plain slot name ([a-z0-9-]{1,40}), else nil."
  (let ((name (and (symbolp name) name (symbol-name name))))
    (and name
         (let ((case-fold-search nil))
           (string-match-p "\\`[a-z0-9-]\\{1,40\\}\\'" name))
         name)))

(defun claude-transcript--secret-write (name secret)
  "Write SECRET to the slot NAME in `claude-transcript-secrets-dir'.
Mode 0600 from creation, by a temp file and a rename; non-nil on success."
  (let* ((dir (file-name-as-directory claude-transcript-secrets-dir))
         (file (concat dir name))
         (temp (make-temp-name (concat dir "." name ".tmp")))
         (coding-system-for-write 'utf-8-unix)
         (file-name-handler-alist nil)
         (ok nil))
    (unwind-protect
        (progn
          (with-file-modes #o600
            (write-region secret nil temp nil 'silent))
          (set-file-modes temp #o600)
          (rename-file temp file t)
          (setq ok t))
      (when (file-exists-p temp) (delete-file temp)))
    ok))

(defun claude-transcript--secret-accept (secret widget)
  "Save SECRET for the secret WIDGET, then tell the agent how much, never what."
  (let* ((spec (widget-get widget :claude-spec))
         (name (plist-get spec :name))
         (uuid (widget-get widget :claude-message))
         (count (length secret))
         (buffer (current-buffer)))
    (when (condition-case err
              (claude-transcript--secret-write name secret)
            (error (message "Secret not saved: %s" (error-message-string err)) nil))
      (let ((text (format "[set %s=saved %s %d chars on %s] saved, waiting for the manager" (plist-get spec :id) name count uuid)))
        (claude-transcript--widget-send
         text (lambda ()
                (claude-transcript--widget-answered text)
                (when (buffer-live-p buffer)
                  (with-current-buffer buffer
                    (claude-transcript--secret-saved widget))))))
      t)))

(defun claude-transcript--secret-saved (widget)
  "Write the saved state of the secret WIDGET into its block source."
  (let ((source (nth 2 (widget-get widget :claude-source))))
    (when (and source
               (seq-every-p (lambda (form) (eq (car-safe form) 'secret))
                            (plist-get source :forms)))
      (claude-transcript--source-rewrite widget (list widget)))))

;;; Fitting rows to the window

(defcustom claude-transcript-narrow-width 60
  "Columns under which a widgetry row is stacked: its label on a line of its own
and its buttons below, at the left margin.  A phone frame is about 53."
  :type 'natnum
  :group 'claude-transcript)

(defun claude-transcript--row-width ()
  "Columns the narrowest window showing this buffer has, else the frame's."
  (+ 6 (claude-transcript--table-width)))

(defun claude-transcript--pill-cells (label)
  "Cells of one pill showing LABEL."
  (+ 2 (string-width label)))

(defun claude-transcript--pill-chunks (labels room)
  "LABELS (strings) as lists of consecutive indexes, each line within ROOM cells.
A line holds at least one pill."
  (let (chunks line (used 0))
    (cl-loop for label in labels
             for i from 0
             for cells = (claude-transcript--pill-cells label)
             do (when (and line (> (+ used cells 1) room))
                  (push (nreverse line) chunks)
                  (setq line nil used 0))
             (push i line)
             (setq used (+ used cells)))
    (when line (push (nreverse line) chunks))
    (nreverse chunks)))

(defun claude-transcript--fit-row (spec indent stacked)
  "The items drawing SPEC, a buttons or choice row, from column INDENT, wrapped
onto lines the window fits.  STACKED drops the choice tag."
  (let* ((width (claude-transcript--row-width))
         (choice (eq (plist-get spec :type) 'choice))
         (entries (if choice
                      (plist-get spec :options)
                    (plist-get spec :buttons)))
         (labels (mapcar (lambda (e) (if choice (cdr e) (plist-get e :label))) entries))
         (room (- width indent (if (and choice (not stacked)) 3 0)))
         (chunks (claude-transcript--pill-chunks labels room))
         (break (claude-transcript--drawn (concat "\n" (make-string indent ?\s))))
         out)
    (cl-loop for chunk in chunks
             for first = t then nil
             do (unless first (push break out))
                (let ((part (mapcar (lambda (i) (nth i entries)) chunk)))
                  (push (if choice
                            (append (append (list :subset (mapcar #'car part) :leader first)
                                    (and (or stacked (not first)) (list :tag "")))
                                    spec)
                          (plist-put (copy-sequence spec) :buttons part))
                        out)))
    (nreverse out)))

(defun claude-transcript--fit-items (items)
  "ITEMS of a widgetry block fitted to the window: a narrow window stacks each
row's label above its buttons at the left margin, and a row too long wraps."
  (let ((narrow (< (claude-transcript--row-width) claude-transcript-narrow-width))
        out)
    (while items
      (let ((item (pop items)))
        (if (and (stringp item) (string-prefix-p "  " item)
                 (memq (plist-get (car items) :type) '(buttons choice)))
            (let* ((spec (pop items))
                   (label (string-trim item))
                   (cells (+ (string-width item) 3
                             (apply #'+ (mapcar #'claude-transcript--pill-cells
                                                (if (eq (plist-get spec :type) 'choice)
                                                    (mapcar #'cdr (plist-get spec :options))
                                                  (mapcar (lambda (b) (plist-get b :label))
                                                          (plist-get spec :buttons)))))))
                   (stacked (and (not (string-empty-p label))
                                 (or narrow (> cells (claude-transcript--row-width)))))
                   (indent (if (or narrow stacked) 0 (string-width item))))
              (cond (stacked (push (concat label "\n") out))
                    ((not narrow) (push item out)))
              (dolist (piece (claude-transcript--fit-row spec indent stacked))
                (push piece out)))
          (push item out))))
    (nreverse out)))

(defun claude-transcript--choice-changed (widget &rest _)
  "Keep the pills of a wrapped choice one choice: WIDGET was just changed."
  (let* ((leader (or (widget-get widget :leader) widget)))
    (unless (eq widget leader)
      (widget-value-set leader (widget-value widget)))
    (dolist (other (widget-get leader :siblings))
      (unless (eq other widget)
        (widget-value-set other nil)))))

;;; Making and pressing

(defun claude-transcript--widget-make (spec uuid done)
  "Insert the widgetry widget of SPEC in message UUID.
DONE is non-nil when its group is answered."
  (let* ((chosen (plist-get spec :done))
         (label (or (plist-get spec :label) (plist-get spec :id)))
         (common (list :claude-spec spec :claude-message uuid)))
    (pcase (plist-get spec :type)
      ('buttons
       (apply #'widget-create 'widgetry-buttons :answered (and done t)
              :buttons
              (mapcar (lambda (b)
                        (list :label (plist-get b :label)
                              :status (and (plist-get b :done) 'done)
                              :confirm (claude-transcript--confirm-mode (plist-get b :confirm))
                              :fill-face 'widgetry-button-fill-choice
                              :notify #'claude-transcript--widget-pressed
                              :claude-spec b :claude-message uuid))
                      (plist-get spec :buttons))
              (list :claude-spec spec :claude-message uuid)))
      ((or 'chips 'checks)
       (let* ((choices (or (plist-get spec :choices) (list label)))
              (start (point))
              (chips (apply #'widget-create 'widgetry-chips
                            :checkbox t
                            :choices (mapcar #'intern choices)
                            :value (mapcar #'intern (seq-filter (lambda (c) (member c choices))
                                                                (plist-get spec :picked)))
                            common)))
         ;; Checks of more than 3 options get a master box in front: all, or none
         (when (and (eq (plist-get spec :type) 'checks) (> (length choices) 3))
           (save-excursion (goto-char start) (widgetry-chips-master-insert chips)))
         chips))
      ('choice
       (let ((options (plist-get spec :options)))
         (let* ((subset (if (plist-member spec :subset)
                            (seq-filter (lambda (o) (member (car o) (plist-get spec :subset)))
                                        options)
                          options))
                (leader (or (not (plist-member spec :subset)) (plist-get spec :leader))))
           (apply #'widget-create 'widgetry-chips :single t :answered (and done t)
                  :choices (mapcar (lambda (o) (intern (car o))) subset)
                  :labels (mapcar (lambda (o) (cons (intern (car o)) (cdr o))) subset)
                  :value (and (assoc (plist-get spec :choice) (if leader options subset))
                              (list (intern (plist-get spec :choice))))
                  :notify #'claude-transcript--choice-changed
                  (append (and (plist-member spec :tag) (list :tag (plist-get spec :tag)))
                          common)))))
      ('download
       ;; Fetches the gateway's file by this name (the desktop opens it); sends nothing
       (let ((name (plist-get spec :id)))
         (widget-create 'widgetry-link :value (concat " " label " ")
                        :url (concat "neomoon:download/" name)
                        :notify (lambda (&rest _) (neomoon-apps-run 'download-open name)))))
      ('link
       ;; Opens the page; sends nothing and never locks
       (widget-create 'widgetry-link :value (concat " " label " ") :url (plist-get spec :url)))
      ('open
       ;; Opens the file on the stage; sends nothing and never locks
       (let* ((path (plist-get spec :path)) (watch (plist-get spec :watch))
              (watching (lambda () (and watch (claude-transcript-open-watching-p path))))
              (widget (widget-create
                       'widgetry-link :value (concat " " label " ")
                       :tag (if (funcall watching) " ◉ " " ⎘ ")
                       :url (format "file:%s" path)
                       :notify (lambda (widget &rest _)
                                 (claude-transcript-open-path path watch)
                                 (when watch
                                   (widget-put widget :tag " ◉ ")
                                   (widget-value-set widget (widget-value widget)))))))
         widget))
      ('text
       (apply #'widget-create 'widgetry-text
              :value (or (plist-get spec :text) "")
              :placeholder (or (plist-get spec :placeholder) "")
              :prompt (format "%s: " label) :answered (and done t) common))
      ('secret
       (apply #'widget-create 'widgetry-secret
              :status (and (plist-get spec :saved) 'done)
              :value (concat " " label (if (plist-get spec :saved) " saved " " "))
              :disabled (plist-get spec :saved)
              :name (plist-get spec :name)
              :prompt (format "Enter secret for %s: " (plist-get spec :name))
              :accept #'claude-transcript--secret-accept common))
      ('countdown (neomoon-apps-first 'countdown-make spec common))
      ('click
       (apply #'widget-create 'widgetry-button
              :status (and chosen 'done) :value (concat " " label " ")
              :answered (and done t)
              :confirm (claude-transcript--confirm-mode (plist-get spec :confirm))
              :fill-face 'widgetry-button-fill-choice
              :notify #'claude-transcript--widget-pressed common))
      ('copy
       (apply #'widget-create 'widgetry-button :value (concat " " label " ") :fill-face 'widgetry-button-fill-choice
              :confirm (claude-transcript--confirm-mode (plist-get spec :confirm))
              :notify (or (plist-get spec :notify) #'claude-transcript-blocks-copy) common))
      ('submit
       (apply #'widget-create 'widgetry-button
              :tag " ➤ " :status (and done 'done)
              :value (concat " " (or (plist-get spec :label) "send") " ")
              :answered done
              :fill-face 'widgetry-button-fill-choice
              :notify #'claude-transcript--widget-pressed common))
      ('meter
       (apply #'widget-create 'widgetry-meter
              :value (float (or (plist-get spec :value) 0)) :min (float (or (plist-get spec :min) 0))
              :max (float (or (plist-get spec :max) 1)) :read-only done common))
      ('scene
       ;; Read again from the source each time: a node is live state of one drawing
       (require 'widgetry-scene)
       (apply #'widget-create 'widgetry-scene
              :node (nth (plist-get spec :index) (widgetry-scene-read (plist-get spec :source)))
              :label-width (plist-get spec :label-width) common))
      ('slider
       (let ((min (plist-get spec :min)) (max (plist-get spec :max)))
         (apply #'widget-create 'widgetry-slider
                :value (float (or (plist-get spec :value) min 0))
                :min (and min (float min)) :max (and max (float max)) common)))
      ('vector
       (apply #'widget-create 'widgetry-vector
              :value (or (plist-get spec :value) (vector 0.0 0.0 0.0)) common))
      ('toggle
       (apply #'widget-create 'widgetry-toggle :value (plist-get spec :on) common))
      ('selector
       (let ((choices (or (plist-get spec :choices) (list label))))
         (apply #'widget-create 'widgetry-selector :choices choices
                :value (or (car (member (plist-get spec :choice) choices)) (car choices))
                common))))))

(defun claude-transcript--drawn (string)
  "Return STRING marked as drawn, not part of the source."
  (propertize string 'claude-transcript-drawn t))

(defun claude-transcript--widget-carry (widget spec old)
  "Keep the unsent value of WIDGET's twin among OLD (the same message and group
drawn before), whatever the kind: a refresh or a reload must not lose it.
Marks WIDGET's drawn value, and carries it unless SPEC is sent already."
  (when (and (memq (plist-get spec :type)
                   '(meter slider toggle chips checks choice selector vector text))
             (not (plist-get spec :done)))
    (widget-put widget :carry-key (cons (plist-get spec :type) (plist-get spec :id)))
    (widgetry-carry-mark widget)
    (widgetry-carry widget old)))

(defconst claude-transcript-phone-button-gap 10
  "Pixels between two click buttons on a phone, one per line.")

(defun claude-transcript--lone-click-p (items)
  "Non-nil when ITEMS are one click button (a link, not a widgetry block)."
  (and (= (length items) 1) (eq (plist-get (car items) :type) 'click)))

(defun claude-transcript--phone-break ()
  "End the line at point after a click button on a phone, with a gap below.
The button face is padded by `widgetry-touch-face' (at least 44 px tall)."
  (unless (eq (char-after) ?\n)
    (insert (propertize "\n" 'claude-transcript-drawn t
                        'line-spacing claude-transcript-phone-button-gap))))

(defun claude-transcript--widgets-make (start end)
  "Draw the widgets of the sources from START to END after each of them."
  (when (featurep 'widgetry)
    (claude-transcript--widget-timer)
    (claude-transcript--widget-log-read)
    (unless claude-transcript--widget-groups
      (setq claude-transcript--widget-groups (make-hash-table :test #'equal)))
    (let ((uuid claude-transcript--widget-message)
          (done (make-hash-table :test #'equal))
          (sources nil))
      (save-excursion
        (goto-char start)
        (let (match)
          (while (and (setq match (text-property-search-forward 'claude-transcript-widget))
                      (<= (prop-match-end match) end))
            (let ((source (prop-match-value match)))
              (push (list (prop-match-beginning match) (prop-match-end match) source
                          (mapcar (lambda (item)
                                    (if (stringp item)
                                        item
                                      (claude-transcript--widget-state uuid item)))
                                  (plist-get source :items)))
                    sources))))
        (pcase-dolist (`(,_ ,_ ,source ,items) sources)
          (dolist (item items)
            (dolist (item (if (and (consp item) (eq (plist-get item :type) 'buttons))
                              (plist-get item :buttons)
                            (list item)))
              (when (and (consp item) (plist-get item :done))
                (puthash (plist-get source :group) t done)))))
        ;; Last first, so the earlier positions stay valid
        (pcase-dolist (`(,from ,to ,source ,items) sources)
          (let ((key (cons uuid (plist-get source :group)))
                (place (list (copy-marker from) (copy-marker to) source))
                (widgets nil))
            (goto-char to)
            (dolist (item (claude-transcript--fit-items items))
              (cond
               ((stringp item) (insert (claude-transcript--drawn item)))
               (t
                (let ((widget (claude-transcript--widget-make
                               item uuid (gethash (plist-get source :group) done))))
                  (widget-put widget :claude-source place)
                  (cond
                   ((eq (plist-get item :type) 'buttons)
                    (dolist (segment (widget-get widget :segments))
                      (widget-put segment :claude-source place)
                      (push segment widgets)))
                   ;; The later pills of a wrapped choice follow its first
                   ((and (plist-member item :subset) (not (plist-get item :leader)))
                    (let ((leader (seq-find (lambda (w)
                                              (equal (plist-get (widget-get w :claude-spec) :id)
                                                     (plist-get item :id)))
                                            widgets)))
                      (widget-put widget :leader leader)
                      (widget-put leader :siblings (cons widget (widget-get leader :siblings)))))
                   (t (push widget widgets)))
                  (claude-transcript--widget-carry
                   widget item (gethash key claude-transcript--widget-groups))))))
            (when (claude-transcript-demo-group-p (plist-get source :group))
              (add-face-text-property to (point) 'claude-transcript-code t))
            (when (and claude-transcript-phone (claude-transcript--lone-click-p items))
              (claude-transcript--phone-break))
            ;; The row is a node of its own (message, group): a press is known by
            ;; it and its place there (`widgetry-target-at'), whatever is drawn above
            (put-text-property to (point) 'neomoon-view-key (cons 'transcript key))
            ;; A message drawn again replaces its widgets, never doubles them
            (let ((ids (mapcar (lambda (w) (plist-get (widget-get w :claude-spec) :id)) widgets)))
              (puthash key (append (nreverse widgets)
                                   (seq-remove
                                    (lambda (w)
                                      (member (plist-get (widget-get w :claude-spec) :id) ids))
                                    (gethash key claude-transcript--widget-groups)))
                       claude-transcript--widget-groups))))))))

(defun claude-transcript--widget-link (widget &optional done)
  "Return the homun: link of WIDGET's state, answered when DONE."
  (let* ((spec (widget-get widget :claude-spec))
         (id (plist-get spec :id))
         (state (and done "&state=done")))
    (pcase (plist-get spec :type)
      ('click (format "neomoon:click/%s%s" id
                      (concat (if done "?state=done" "")
                              (if-let* ((link (plist-get spec :link)))
                                  (format "%slink=%s" (if done "&" "?") link)
                                ""))))
      ('meter (format "neomoon:meter?id=%s&value=%s&min=%s&max=%s%s" id
                      (widgetry-round (widget-value widget) 2)
                      (widget-get widget :min) (widget-get widget :max) (or state "")))
      ('slider (format "neomoon:slider?id=%s&value=%s%s%s%s" id
                       (widgetry-round (widget-value widget) 2)
                       (if (widget-get widget :min) (format "&min=%s" (widget-get widget :min)) "")
                       (if (widget-get widget :max) (format "&max=%s" (widget-get widget :max)) "")
                       (or state "")))
      ('vector (format "neomoon:vector?id=%s&value=%s%s" id
                       (claude-transcript--vector-text (widget-value widget)) (or state "")))
      ('text (format "neomoon:text?id=%s&value=%s%s" id (url-hexify-string (widget-value widget))
                     (or state "")))
      ('toggle (format "neomoon:toggle?id=%s&on=%d%s" id (if (widget-value widget) 1 0) (or state "")))
      ((and type (or 'chips 'checks))
       (format "neomoon:%s?id=%s&choices=%s&value=%s%s" type id
                      (mapconcat (lambda (c) (url-hexify-string (symbol-name c)))
                                 (widget-get widget :choices) ",")
                      (mapconcat (lambda (c) (url-hexify-string (symbol-name c)))
                                 (widget-value widget) ",")
                      (or state "")))
      ('choice (format "neomoon:selector?id=%s&choice=%s&choices=%s%s" id
                       (url-hexify-string (symbol-name (or (car (widget-value widget)) '||)))
                       (mapconcat #'url-hexify-string
                                  (mapcar #'car (plist-get spec :options)) ",")
                       (or state "")))
      ('selector (format "neomoon:selector?id=%s&choice=%s&choices=%s%s" id
                         (url-hexify-string (widget-value widget))
                         (mapconcat #'url-hexify-string (widget-get widget :choices) ",")
                         (or state ""))))))

(defun claude-transcript--widget-pair (widget)
  "Return ID=VALUE of the value WIDGET."
  (let ((value (widget-value widget)))
    (format "%s=%s" (plist-get (widget-get widget :claude-spec) :id)
            (cond ((numberp value) (widgetry-round value 2))
                  ((vectorp value) (claude-transcript--vector-text value))
                  ((and (null value) (eq (plist-get (widget-get widget :claude-spec) :type) 'choice))
                   "unanswered")
                  ((memq (plist-get (widget-get widget :claude-spec) :type) '(chips checks choice))
                   (mapconcat #'symbol-name value ","))
                  ((eq (plist-get (widget-get widget :claude-spec) :type) 'toggle)
                   (if value "on" "off"))
                  ((or (eq (plist-get (widget-get widget :claude-spec) :type) 'text)
                       (string-match-p "[ \t]" value))
                   (format "%S" value))
                  (t value)))))

(defun claude-transcript--widget-reply (widget others)
  "Return the user's message for pressing WIDGET, with the value widgets OTHERS."
  (let ((uuid (widget-get widget :claude-message)))
    (if (eq (plist-get (widget-get widget :claude-spec) :type) 'click)
        (format "[clicked %s on %s] %s" (plist-get (widget-get widget :claude-spec) :id) uuid
                (claude-transcript--widget-link widget t))
      (format "[set %s on %s] %s"
              (mapconcat #'claude-transcript--widget-pair others " ") uuid
              (mapconcat (lambda (other) (claude-transcript--widget-link other t)) others " ")))))

(defun claude-transcript--button-p (widget)
  "Non-nil when WIDGET is a button or a segment of a row of them."
  (memq (widget-type widget) '(widgetry-button widgetry-buttons-segment)))

(defun claude-transcript--widget-pressed (widget &rest _)
  "Send the user's answer for the button WIDGET, then show its group answered.
The group is read in WIDGET's own buffer: a drag may end with another
buffer current."
  (let* ((buffer (marker-buffer (widget-get (or (widget-get widget :group) widget) :from)))
         (uuid (widget-get widget :claude-message))
         (group (plist-get (widget-get widget :claude-spec) :group))
         (groups (buffer-local-value 'claude-transcript--widget-groups buffer))
         (widgets (and groups (gethash (cons uuid group) groups)))
         ;; A group re-armed by a hold may be answered once more
         (answered (and (not (seq-some #'widgetry-rearmed-p widgets))
                        (seq-some (lambda (w)
                                    (and (claude-transcript--button-p w)
                                         (or (widgetry-inert-p w)
                                             (plist-get (widget-get w :claude-spec) :done))))
                                  widgets))))
    (cond
     ;; A demo block stays live: a press never answers or disables it.
     ((claude-transcript-demo-group-p group)
      (message "demo: %s" (plist-get (widget-get widget :claude-spec) :id)))
     (answered (message "Already answered"))
     ((eq (widget-get widget :status) 'pending) (message "Already sending"))
     (t
      (let ((reply (claude-transcript--widget-reply
                    widget (seq-remove (lambda (w) (claude-transcript--button-p w)) widgets))))
        (claude-transcript--widget-status widget 'pending)
        (with-current-buffer buffer
         (claude-transcript--widget-send
         reply
         (lambda ()
           (claude-transcript--widget-answered reply)
           (when (buffer-live-p buffer)
             (with-current-buffer buffer
               (claude-transcript--widget-answer widget widgets))))
         (lambda ()
           (when (buffer-live-p buffer)
             (claude-transcript--widget-status widget 'failed)))
         (list "transcript" (plist-get (widget-get widget :claude-spec) :id)
               (if (eq (plist-get (widget-get widget :claude-spec) :type) 'click) "click" "set")
               (if (eq (plist-get (widget-get widget :claude-spec) :type) 'click)
                   "t"
                 (mapconcat #'claude-transcript--widget-pair
                            (seq-remove #'claude-transcript--button-p widgets) " "))))))))))

(defun claude-transcript--widget-status (widget status)
  "Show the button WIDGET in STATUS: `pending' (a spinner in its tag), `done' or
`failed'."
  (widget-put widget :status status)
  (when (marker-buffer (widget-get (or (widget-get widget :group) widget) :from))
    (widgetry-redraw (or (widget-get widget :group) widget))
    (when (eq status 'pending) (widgetry-spin widget))))

(defun claude-transcript--widget-answer (widget widgets)
  "Show WIDGETS answered by pressing WIDGET."
  (save-excursion
    (dolist (w widgets)
      (when (marker-buffer (widget-get (or (widget-get w :group) w) :from))
        (pcase (widget-type w)
          ((or 'widgetry-button 'widgetry-buttons-segment)
           (widget-put w :status (and (eq w widget) 'done))
           (widget-put (or (widget-get w :group) w) :answered t)
           (widget-put w :claude-spec (plist-put (widget-get w :claude-spec) :done (eq w widget)))
           (if (widget-get w :group)
               (widgetry-redraw (widget-get w :group))
             (widget-value-set w (widget-value w))))
          ('widgetry-meter
           (widget-put w :read-only t)
           (widget-value-set w (widget-value w)))
          ('widgetry-text
           (widget-put w :answered t)
           (widget-value-set w (widget-value w)))
          ('widgetry-chips
           (when (eq (plist-get (widget-get w :claude-spec) :type) 'choice)
             (dolist (pill (cons w (widget-get w :siblings)))
               (widget-put pill :answered t))))))))
  (claude-transcript--source-rewrite widget widgets))

(defun claude-transcript--form-answer (form widgets chosen)
  "Return the widgetry FORM with the state of WIDGETS, answered by CHOSEN."
  (let ((widget-of (lambda (id)
                     (seq-find (lambda (w) (equal (plist-get (widget-get w :claude-spec) :id) id))
                               widgets))))
    (pcase form
      (`(text ,id ,label . ,plist)
       (if-let* ((w (funcall widget-of (claude-transcript--widget-id id))))
           `(text ,id ,label ,@(plist-put (plist-put (copy-sequence plist) :value (widget-value w))
                                          :done t))
         form))
      (`(checks ,id ,label . ,plist)
       (if-let* ((w (funcall widget-of (claude-transcript--widget-id id))))
           `(checks ,id ,label ,@(plist-put (plist-put (copy-sequence plist) :value
                                                       (mapcar #'symbol-name (widget-value w)))
                                            :done t))
         form))
      (`(choice ,id ,label . ,rest)
       (if-let* ((w (funcall widget-of (claude-transcript--widget-id id))))
           (let (keys)
             (while (keywordp (car-safe rest))
               (unless (memq (car rest) '(:chosen :done))
                 (setq keys (append keys (list (car rest) (cadr rest)))))
               (setq rest (cddr rest)))
             `(choice ,id ,label ,@(and (widget-value w) `(:chosen ,(let* ((name (symbol-name (car (widget-value w))))
                                                                (n (string-to-number name)))
                                                           (if (equal (number-to-string n) name) n (intern name)))))
                      :done t ,@keys ,@rest))
         form))
      (`(secret ,id ,label . ,plist)
       (if (equal (format "%s" id) chosen)
           `(secret ,id ,label ,@(plist-put (copy-sequence plist) :saved t))
         form))
      (`(buttons . ,rest)
       (let (keys)
         (while (keywordp (car-safe rest))
           (unless (eq (car rest) :chosen)
             (setq keys (append keys (list (car rest) (cadr rest)))))
           (setq rest (cddr rest)))
         `(buttons :chosen ,(intern chosen) ,@keys ,@rest)))
      (`(form . ,rest)
       (let (keys)
         (while (keywordp (car-safe rest))
           (unless (eq (car rest) :done)
             (setq keys (append keys (list (car rest) (cadr rest)))))
           (setq rest (cddr rest)))
         `(form :done t ,@keys
                ,@(mapcar
                   (lambda (item)
                     (if (eq (car-safe item) 'choice)
                         (claude-transcript--form-answer item widgets chosen)
                     (if-let* ((w (and (proper-list-p item) (cddr item)
                                       (funcall widget-of (claude-transcript--widget-id
                                                           (cadr item))))))
                         (let ((plist (copy-sequence (cdddr item)))
                               (value (widget-value w)))
                           (pcase (car item)
                             ((or 'meter 'slider)
                              (setq plist (plist-put plist :value (widgetry-round value 2))))
                             ('vector
                              (setq plist (plist-put plist :value
                                                     (vconcat (mapcar (lambda (n) (widgetry-round n 2))
                                                                      value)))))
                             ('toggle (setq plist (plist-put plist :on (and value t))))
                             ('text (setq plist (plist-put plist :value value)))
                             ('selector (setq plist (plist-put plist :choice value)))
                             ((or 'chips 'checks) (setq plist (plist-put plist :value
                                                            (mapcar #'symbol-name value)))))
                           `(,(car item) ,(cadr item) ,(caddr item) ,@plist))
                       item)))
                   rest))))
      (_ form))))

(defun claude-transcript--source-text (widget widgets source)
  "Return the new text of SOURCE after WIDGET was pressed.
SOURCE is the source of some of WIDGETS, the widgets of WIDGET's group."
  (let ((chosen (plist-get (widget-get widget :claude-spec) :id))
        (forms (plist-get source :forms)))
    (if (and forms (plist-get source :component))
        (claude-transcript-blocks-answer (plist-get source :component) forms chosen)
     (if forms
        (concat (if (claude-transcript-demo-group-p (plist-get source :group))
                    "```widgetry-demo\n"
                  "```widgetry\n")
                (mapconcat (lambda (form)
                             (prin1-to-string (claude-transcript--form-answer form widgets chosen)))
                           forms "\n")
                "\n```\n")
      (let* ((owner (seq-find (lambda (w)
                                (and (eq (nth 2 (widget-get w :claude-source)) source)
                                     (not (eq (plist-get (widget-get w :claude-spec) :type)
                                              'submit))))
                              widgets))
             (spec (widget-get owner :claude-spec)))
        (format "[%s](%s)" (or (plist-get spec :label) (plist-get spec :id))
                (claude-transcript--widget-link
                 owner (or (not (eq (plist-get spec :type) 'click))
                           (equal (plist-get spec :id) chosen)))))))))

(defun claude-transcript--source-rewrite (widget widgets)
  "Write the state of WIDGETS, answered by pressing WIDGET, into their sources.
Works in the buffer of WIDGET's source markers, whatever buffer is current
(a sentinel's callback may run in the compose buffer); nothing when the
markers point nowhere (the message was drawn again meanwhile)."
  (let ((inhibit-read-only t)
        (done nil)
        (buffer (marker-buffer (car (widget-get widget :claude-source)))))
    (when (buffer-live-p buffer)
     (with-current-buffer buffer
     (save-excursion
      (dolist (w widgets)
        (pcase-let ((`(,start ,end ,source) (widget-get w :claude-source)))
          (unless (memq source done)
            (push source done)
            (let ((text (claude-transcript--source-text widget widgets source))
                  (props (text-properties-at start)))
              ;; Insert before the old text and delete it after, so the
              ;; markers of the widget drawn after it stay put
              (goto-char start)
              (insert (apply #'propertize text props))
              (delete-region (point) end))))))))))

(defun claude-transcript--source-only (start end)
  "Return the text from START to END without the drawn widgets."
  (let ((pos start)
        (parts nil))
    (while (< pos end)
      (let ((next (min (next-single-char-property-change pos 'claude-transcript-drawn nil end)
                       (next-single-char-property-change pos 'button nil end))))
        (unless (or (get-char-property pos 'claude-transcript-drawn)
                    (get-char-property pos 'button))
          (push (buffer-substring-no-properties pos next) parts))
        (setq pos next)))
    (apply #'concat (nreverse parts))))

(defun claude-transcript--filter-substring (start end delete)
  "The `filter-buffer-substring-function': START to END without drawn widgets.
DELETE non-nil deletes the text too."
  (prog1 (claude-transcript--source-only start end)
    (when delete
      (delete-region start end))))

(defun claude-transcript--write-source ()
  "Write the buffer as its source, without the drawn widgets.
For `write-contents-functions'."
  (let ((text (claude-transcript--source-only (point-min) (point-max))))
    (with-temp-file buffer-file-name
      (insert text))
    (set-buffer-modified-p nil)
    t))

(defvar claude-transcript-widget-sender nil
  "When non-nil, a function (TEXT DONE FAILED ATTRS) that sends a widget's message
instead of the python3 helper: the remote Neomoon routes it through the gateway.")

(defun claude-transcript--widget-send (text done &optional failed attrs)
  "Send TEXT to the agent as the user's message, then call DONE; FAILED when it is
not sent.
ATTRS (scene node kind value) also go as the channel attributes of a stage
event."
  (if claude-transcript-widget-sender
      (funcall claude-transcript-widget-sender text done failed attrs)
    (claude-transcript--widget-send-process text done failed attrs)))

(declare-function claude-compose--route-for-file "claude-compose")
(declare-function claude-compose-route-send "claude-compose")
(declare-function claude-compose-route-role "claude-compose")
(declare-function claude-bus-user-write "claude-bus")
(declare-function claude-transcript-file "claude-transcript-faces")

(defun claude-transcript--widget-send-process (text done failed attrs)
  "The python3 helper way of `claude-transcript--widget-send'.
The answer goes to the role whose transcript is the current buffer: the
Manager's usual command, the Mechanic's request command, another role's bus."
  (let* ((file (claude-transcript-file))
         (route (and file (claude-compose--route-for-file file)))
         (other (and route (not (eq (claude-compose-route-role route) 'manager)))))
    (if (and other (not (claude-compose-route-send route)))
        (progn (claude-bus-user-write (claude-compose-route-role route) text)
               (funcall done))
      (let* ((base (or (and other (claude-compose-route-send route))
                       (if (boundp 'claude-compose-program)
                           (symbol-value 'claude-compose-program)
                         claude-transcript-reply-program)))
             (process (make-process
                       :name "claude-transcript-reply" :connection-type 'pipe
                       :command (if (and attrs (not other))
                                    (let ((neomoon-stage-event-program base))
                                      (apply #'neomoon-stage-event-command attrs))
                                  base)
                       :buffer (generate-new-buffer " *claude-transcript-reply*")
                       :sentinel (lambda (process _)
                                   (unless (process-live-p process)
                                     (if (zerop (process-exit-status process))
                                         (funcall done)
                                       (message "Not sent: %s"
                                                (with-current-buffer (process-buffer process)
                                                  (string-trim (buffer-string))))
                                       (when failed (funcall failed)))
                                     (kill-buffer (process-buffer process)))))))
        (process-send-string process text)
        (process-send-eof process)))))

(defun claude-transcript--widget-key (key position)
  "The command of the widget KEY at buffer POSITION, or nil."
  (when-let* ((map (get-char-property position 'keymap)))
    (lookup-key map key)))

(defun claude-transcript-widget-mouse (event)
  "Hand a mouse press on a widget (EVENT) to the widget, else drag as usual."
  (interactive "e")
  (let* ((posn (event-start event))
         (win (posn-window posn))
         (pos (posn-point posn))
         ;; The press still names a live window and a position of its
         ;; buffer: a redraw or a re-render between the press and this
         ;; command can delete the window or shrink the buffer under it.
         (valid (and (window-live-p win) (integerp pos)
                     (with-current-buffer (window-buffer win)
                       (<= (point-min) pos (point-max)))))
         (command (and valid
                       (with-current-buffer (window-buffer win)
                         (claude-transcript--widget-key [down-mouse-1] pos)))))
    (cond ((not valid) nil)
          ((commandp command) (funcall command event))
          ;; A web link opens from the press itself: not every display engine
          ;; hands the release to the link's own keymap.
          ((claude-transcript--url-at event) (claude-transcript-open-link event))
          ((and (bound-and-true-p evil-local-mode) (fboundp 'evil-mouse-drag-region))
           (funcall 'evil-mouse-drag-region event))
          (t (mouse-drag-region event)))))

(provide 'claude-transcript-widgets)
;;; claude-transcript-widgets.el ends here
