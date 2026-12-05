;;; neomoon-at-point-test.el --- ERT for the at-point context and actions -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -l tests/el/neomoon-at-point-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'neomoon-at-point)
;; Loaded now, so the send's own require does not replace a test's stubs
(require 'claude-compose)

(ert-deftest neomoon-at-point-context-symbol ()
  (with-temp-buffer
    (emacs-lisp-mode)
    (insert "(defun foo ()\n  (message \"hi\")\n  (bar-baz 1))\n")
    (goto-char (point-min))
    (search-forward "bar-")
    (let ((ctx (neomoon-at-point-context)))
      (should (eq (plist-get ctx :type) 'symbol))
      (should (equal (plist-get ctx :text) "bar-baz"))
      (should (= (plist-get ctx :line) 3))
      (should (eq (plist-get ctx :mode) 'emacs-lisp-mode))
      (should (string-match-p "message" (plist-get ctx :around)))
      (let ((m (neomoon-at-point-message "why?" ctx)))
        (should (string-prefix-p "why?\n\n```text\n" m))
        (should (string-match-p "^symbol: bar-baz$" m))
        (should (string-suffix-p "\n```" m))))))

(ert-deftest neomoon-at-point-context-region-and-url ()
  (with-temp-buffer
    (insert "see https://example.org/x now")
    (goto-char 10)
    (should (eq (plist-get (neomoon-at-point-context) :type) 'url))
    (transient-mark-mode 1)
    (set-mark 1) (goto-char 4) (activate-mark)
    (let ((ctx (neomoon-at-point-context)))
      (should (eq (plist-get ctx :type) 'region))
      (should (equal (plist-get ctx :text) "see")))))

(ert-deftest neomoon-at-point-parse-safe-kinds ()
  (let ((as (neomoon-at-point-parse
             "Here:\n```json\n{\"actions\":[{\"label\":\"Doc\",\"kind\":\"describe-symbol\",\"arg\":\"car\"},
{\"label\":\"Bad\",\"kind\":\"eval\",\"arg\":\"(delete-file x)\"},
{\"label\":\"Run\",\"kind\":\"shell\",\"arg\":\"rm -rf /\"},
{\"kind\":\"copy\",\"arg\":\"x\"},
{\"label\":\"Hm\",\"kind\":\"explain\"}]}\n```")))
    (should (equal (mapcar (lambda (a) (plist-get a :kind)) as) '(describe-symbol shell explain)))
    (should (equal (plist-get (nth 2 as) :arg) "")))
  (should (equal (length (neomoon-at-point-parse "[{\"label\":\"C\",\"kind\":\"copy\",\"arg\":\"y\"}]")) 1))
  (should-not (neomoon-at-point-parse "no json here"))
  (should-not (neomoon-at-point-parse "{\"actions\": 3}")))

(ert-deftest neomoon-at-point-parse-embark-commands ()
  (let ((as (neomoon-at-point-parse
             "[{\"label\":\"Rename\",\"kind\":\"embark\",\"arg\":\"xref-find-references\"},
{\"label\":\"Gone\",\"kind\":\"embark\",\"arg\":\"delete-file\"}]"
             '(xref-find-references describe-symbol))))
    (should (equal as '((:label "Rename" :kind embark :arg xref-find-references))))))

;; What a suggestion says is never run: `shell' only shows its text, `explain' its
;; explanation, and no process is started for either
(ert-deftest neomoon-at-point-run-shows-a-shell-suggestion-and-runs-nothing ()
  (let (shown)
    (cl-letf (((symbol-function 'neomoon-at-point--popup)
               (lambda (name text) (push (cons name text) shown)))
              ((symbol-function 'call-process) (lambda (&rest _) (error "ran a process")))
              ((symbol-function 'call-process-shell-command) (lambda (&rest _) (error "ran a shell")))
              ((symbol-function 'make-process) (lambda (&rest _) (error "ran a process")))
              ((symbol-function 'start-process) (lambda (&rest _) (error "ran a process")))
              ((symbol-function 'shell-command) (lambda (&rest _) (error "ran a shell"))))
      (neomoon-at-point-run '(:label "Run" :kind shell :arg "rm -rf /") '(:text "foo"))
      (should (equal (caar shown) "*homun: command*"))
      (should (string-match-p "not run" (cdar shown)))
      (should (string-match-p "^rm -rf /$" (cdar shown)))
      (neomoon-at-point-run '(:label "Why" :kind explain :arg "It adds one.") '(:text "foo"))
      (should (equal (car shown) '("*homun: explain*" . "It adds one."))))))

(ert-deftest neomoon-at-point-run-uses-the-thing-when-the-arg-is-empty ()
  (let ((kill-ring nil) (interprogram-cut-function nil))
    (neomoon-at-point-run '(:label "Copy" :kind copy :arg "") '(:text "the-thing"))
    (should (equal (car kill-ring) "the-thing"))
    (neomoon-at-point-run '(:label "Copy" :kind copy :arg "other") '(:text "the-thing"))
    (should (equal (car kill-ring) "other")))
  (should-error (neomoon-at-point-run '(:label "Doc" :kind describe-symbol :arg "no-such-symbol-zz9")
                                    '(:text "x"))
                :type 'user-error))

;; Asking sends the question with the context through the compose box and puts the
;; draft that was in the box back; an empty question sends nothing
(ert-deftest neomoon-at-point-ask-sends-question-and-keeps-the-draft ()
  (with-temp-buffer
    (insert "my draft")
    (let ((box (current-buffer)) sent (answer "why?"))
      (cl-letf (((symbol-function 'claude-compose--buffer) (lambda () box))
                ((symbol-function 'claude-compose--input) #'buffer-string)
                ((symbol-function 'claude-compose--set-input)
                 (lambda (text) (erase-buffer) (insert text)))
                ((symbol-function 'claude-compose-send) (lambda () (push (buffer-string) sent)))
                ((symbol-function 'read-string) (lambda (&rest _) answer)))
        (with-temp-buffer
          (emacs-lisp-mode)
          (insert "(bar-baz 1)")
          (goto-char 3)
          (neomoon-ask-at-point)
          (should (equal (length sent) 1))
          (should (string-prefix-p "why?\n\n```text\n" (car sent)))
          (should (string-match-p "^symbol: bar-baz$" (car sent)))
          (should (equal (with-current-buffer box (buffer-string)) "my draft"))
          (setq answer "  ")
          (should-error (neomoon-ask-at-point) :type 'user-error)
          (should (equal (length sent) 1)))
        ;; A send that fails still leaves the draft
        (cl-letf (((symbol-function 'claude-compose-send) (lambda () (error "no route"))))
          (should-error (neomoon-at-point--send "x"))
          (should (equal (buffer-string) "my draft")))))))

;; The AI section: keys 1 to 9 in the order suggested, an embark suggestion is the
;; command itself, another kind a command that runs it on the context
(ert-deftest neomoon-at-point-fill-binds-the-actions-on-digits ()
  (let ((map (make-sparse-keymap "AI")) ran)
    (cl-letf (((symbol-function 'neomoon-at-point-run) (lambda (a c) (push (list a c) ran))))
      (neomoon-at-point--fill
       map (append '((:label "Refs" :kind embark :arg xref-find-references)
                     (:label "Copy it" :kind copy :arg "x"))
                   (cl-loop for i from 3 to 12
                            collect (list :label (format "L%d" i) :kind 'copy :arg "y")))
       'ctx)
      (should (eq (keymap-lookup map "1") 'xref-find-references))
      (let ((two (keymap-lookup map "2")))
        (should (commandp two))
        (should (string-match-p "Copy it" (symbol-name two))) ; what the menu shows
        (call-interactively two)
        (should (equal ran '(((:label "Copy it" :kind copy :arg "x") ctx)))))
      (should (keymap-lookup map "9"))
      (should-not (keymap-lookup map "0"))
      (should (= 9 (let ((n 0)) (map-keymap (lambda (&rest _) (setq n (1+ n))) map) n)))
      ;; No suggestion: one entry that says so and does nothing
      (neomoon-at-point--fill map nil 'ctx)
      (should (string-match-p "no suggestions" (symbol-name (keymap-lookup map "1"))))
      (should-not (keymap-lookup map "2"))
      (call-interactively (keymap-lookup map "1"))
      (should (= 1 (length ran))))))

(ert-deftest neomoon-at-point-suggest-parses-the-answer-and-passes-a-failure-on ()
  (let (got (reply "[{\"label\":\"C\",\"kind\":\"copy\",\"arg\":\"y\"},{\"label\":\"E\",\"kind\":\"eval\",\"arg\":\"z\"}]"))
    (cl-letf (((symbol-function 'neomoon-haiku-request)
               (lambda (_system _user _max callback &rest _)
                 (funcall callback reply (and (not reply) "down")) 'proc)))
      (should (eq 'proc (neomoon-at-point-suggest '(:buffer "b" :mode text-mode :around "")
                                                nil (lambda (as) (setq got (list as))))))
      (should (equal got '(((:label "C" :kind copy :arg "y")))))
      (setq reply nil)
      (neomoon-at-point-suggest '(:buffer "b" :mode text-mode :around "") nil
                              (lambda (as) (setq got (list as))))
      (should (equal got '(nil))))))

(ert-deftest neomoon-at-point-commands-walk-prefix-maps ()
  (let ((map (define-keymap "a" #'forward-char "b" (define-keymap "c" #'backward-char)
                           "d" 'not-a-command)))
    (should (equal (sort (neomoon-at-point--commands map) #'string<)
                   '(backward-char forward-char)))))

(ert-deftest neomoon-at-point-section-only-while-active ()
  (let ((base (define-keymap "x" #'ignore)))
    (should (eq (neomoon-at-point--add-section base) base))
    (let ((neomoon-at-point--ai-map (define-keymap "1" #'forward-char)))
      (should (eq (keymap-lookup (neomoon-at-point--add-section base) ", 1") #'forward-char))
      (should (eq (keymap-lookup (neomoon-at-point--add-section base) "x") #'ignore)))))

