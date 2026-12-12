;;; claude-transcript-eval-test.el --- ERT for the Eval button -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'claude-transcript)
(require 'claude-transcript-widgets)
(require 'neomoon-apps)
(require 'neomoon-app-blocks)
(require 'claude-transcript-eval)

(defconst claude-transcript-eval-test--text "Try:\n```elisp\n(+ 1 2)\n```\n")

(defun claude-transcript-eval-test--source (text own message)
  "The widget source TEXT draws, with OWN and MESSAGE as the context."
  (let* ((claude-transcript--own-message own)
         (claude-transcript--widget-message message)
         (claude-transcript--widget-blocks 0)
         (drawn (claude-transcript--fmt-markdown text))
         (pos (text-property-not-all 0 (length drawn)
                                     'claude-transcript-widget nil drawn)))
    (and pos (get-text-property pos 'claude-transcript-widget drawn))))

(ert-deftest claude-transcript-eval-assistant-block-gets-button ()
  (let ((source (claude-transcript-eval-test--source
                 claude-transcript-eval-test--text t "u1")))
    (should source)
    (let ((spec (nth 3 (plist-get source :items))))
      (should (eq (plist-get spec :type) 'copy))
      (should (equal (plist-get spec :label) "Eval"))
      (should (equal (plist-get spec :code) "(+ 1 2)")))))

(ert-deftest claude-transcript-eval-other-blocks-get-none ()
  ;; not an own message (user text, tool output)
  (should-not (seq-some
               (lambda (i) (equal (plist-get i :label) "Eval"))
               (plist-get (claude-transcript-eval-test--source
                           claude-transcript-eval-test--text nil "u1")
                          :items)))
  ;; no message uuid (outbox, subagent)
  (should-not (claude-transcript-eval-test--source
               claude-transcript-eval-test--text t nil))
  ;; not elisp: Copy only
  (let ((items (plist-get (claude-transcript-eval-test--source
                           "```text\nls\n```\n" t "u1")
                          :items)))
    (should (equal (mapcar (lambda (i) (plist-get i :type)) items)
                   '(nil copy nil)))
    (should (equal (plist-get (nth 1 items) :text) "ls"))))

(defun claude-transcript-eval-test--labels (text own)
  "The button labels the block of TEXT gets, in a message that is OWN or not."
  (delq nil (mapcar (lambda (i) (and (listp i) (plist-get i :label)))
                    (plist-get (claude-transcript-eval-test--source text own "u1") :items))))

(ert-deftest claude-transcript-eval-host-button-on-one-line-shell-blocks ()
  (should (equal (claude-transcript-eval-test--labels "```nu\nneom doctor\n```\n" t)
                 '("Copy" "Run on host")))
  (should (equal (claude-transcript-eval-test--labels "```sh\nls -l\n```\n" t)
                 '("Copy" "Run on host")))
  ;; more than one line would be joined by the host: no button
  (should (equal (claude-transcript-eval-test--labels "```nu\ncd x\nls\n```\n" t) '("Copy")))
  ;; too long for a proposal
  (should (equal (claude-transcript-eval-test--labels
                  (format "```nu\n%s\n```\n" (make-string 401 ?x)) t)
                 '("Copy")))
  ;; only in the agent's own message
  (should (equal (claude-transcript-eval-test--labels "```nu\nneom doctor\n```\n" nil)
                 '("Copy"))))

(defmacro claude-transcript-eval-test--press (code &rest body)
  "Press Run on host on a block of CODE in a temp buffer, then run BODY there.
`shown' is the text under the button."
  (declare (indent 1))
  `(with-temp-buffer
     (cl-letf (((symbol-function 'widget-get)
                (lambda (_w key) (and (eq key :claude-spec) (list :hash "abcd1234" :code ,code)))))
       (cl-flet ((shown () (mapconcat (lambda (o) (or (overlay-get o 'after-string) ""))
                                      (overlays-in (point-min) (1+ (point-max))) "")))
         (claude-transcript-eval-host-pressed (list 'x))
         ,@body))))

(ert-deftest claude-transcript-eval-host-press-proposes-and-never-sends ()
  (let (proposed sent (claude-transcript-phone nil))
    (cl-letf (((symbol-function 'neomoon-term-propose)
               (lambda (text why &rest _) (setq proposed (list text why)) "proposed: wait"))
              ((symbol-function 'claude-transcript--widget-send)
               (lambda (&rest _) (setq sent t))))
      (claude-transcript-eval-test--press " neom doctor\n"
        (should (equal proposed '("neom doctor" "Run on host button")))
        (should (string-match-p "proposed: wait" (shown)))
        (should-not sent)))
    ;; a refusal shows its reason
    (cl-letf (((symbol-function 'neomoon-term-propose)
               (lambda (&rest _) (user-error "No host terminal is open"))))
      (claude-transcript-eval-test--press "ls"
        (should (string-match-p "not proposed: No host terminal is open" (shown)))))))

(ert-deftest claude-transcript-eval-host-press-on-a-phone-asks-the-gateway ()
  (let ((claude-transcript-phone t) argv callback)
    (cl-letf (((symbol-function 'claude-remote-act)
               (lambda (kind _args words cb &rest _)
                 (should (equal kind "api"))
                 (setq argv words callback cb)))
              ((symbol-function 'claude-remote-home-api-body)
               (lambda (reply) (if (string-prefix-p "err" reply) (error "late") reply)))
              ((symbol-function 'neomoon-term-propose)
               (lambda (&rest _) (error "a phone has no spool"))))
      (claude-transcript-eval-test--press "df -h"
        (should (equal (seq-take argv 6)
                       '("term" "propose" "text" "df -h" "why" "Run on host button")))
        (should (equal (nth 6 argv) "asked"))
        (should (< (abs (- (float-time) (string-to-number (nth 7 argv)))) 5))
        (funcall callback '(:ok t :reply "proposed"))
        (should (string-match-p "proposed" (shown)))
        (funcall callback '(:ok t :reply "err late"))
        (should (string-match-p "not proposed: late" (shown)))
        (funcall callback '(:ok nil :error "not allowed for this device"))
        (should (string-match-p "not proposed: not allowed" (shown)))))))

(ert-deftest claude-transcript-eval-copy-button-copies ()
  (let ((kill-ring nil) (interprogram-cut-function nil))
    (with-temp-buffer
      (cl-letf (((symbol-function 'widget-get)
                 (lambda (_w key) (and (eq key :claude-spec)
                                       (list :text "ls -l")))))
        (claude-transcript-blocks-copy (list 'x))))
    (should (equal (car kill-ring) "ls -l"))))

(ert-deftest claude-transcript-eval-run-value-and-error ()
  (should (equal (claude-transcript-eval--run "(let ((x 2)) (* x 3))")
                 '(t . "6")))
  (let ((r (claude-transcript-eval--run "(error \"boom\")")))
    (should-not (car r))
    (should (equal (cdr r) "boom"))))

(ert-deftest claude-transcript-eval-press-sends-message ()
  (let (sent)
    (cl-letf (((symbol-function 'claude-transcript--widget-send)
               (lambda (text &rest _) (setq sent text))))
      (with-temp-buffer
        (let ((widget (list 'x)))
          (cl-letf (((symbol-function 'widget-get)
                     (lambda (_w key)
                       (and (eq key :claude-spec)
                            (list :hash "abcd1234" :code "(+ 1 2)")))))
            (claude-transcript-eval-pressed widget))
          (should (equal sent "[eval abcd1234 => 3]"))
          (cl-letf (((symbol-function 'widget-get)
                     (lambda (_w key)
                       (and (eq key :claude-spec)
                            (list :hash "abcd1234" :code "(error \"no\")")))))
            (claude-transcript-eval-pressed widget))
          (should (equal sent "[eval abcd1234 error: no]"))
          (should (overlays-in (point-min) (1+ (point-max)))))))))

(provide 'claude-transcript-eval-test)
;;; claude-transcript-eval-test.el ends here
