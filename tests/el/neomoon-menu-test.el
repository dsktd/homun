;;; neomoon-menu-test.el --- ERT for the ? menus -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -l tests/el/neomoon-menu-test.el -f ert-run-tests-batch-and-exit
(require 'ert)
;; As in the cockpit: with claude.el and (when it is on the `load-path') Evil loaded, the
;; views' Evil blocks have run, so the plain maps below are the ones the user gets.
(require 'claude)
(require 'evil nil t)
(require 'claude-transcript)
(require 'claude-board)
(require 'claude-compose)

(ert-deftest neomoon-menu-bound ()
  (should (eq 'neomoon-menu-transcript (lookup-key claude-transcript-mode-map "?")))
  (should (eq 'neomoon-menu-board (lookup-key claude-board-mode-map "?")))
  (should (eq 'neomoon-menu-compose (lookup-key claude-compose-mode-map (kbd "C-c ?")))))

(ert-deftest neomoon-menu-commands-exist ()
  (dolist (menu '(neomoon-menu-transcript neomoon-menu-board neomoon-menu-compose))
    (should (commandp menu))))

(require 'neomoon-stage-store)
(require 'claude-phone)
(require 'claude-questions)

(ert-deftest neomoon-menu-stage-phone-questions-bound ()
  (should (eq 'neomoon-menu-stage (lookup-key neomoon-stage-mode-map "?")))
  (should (eq 'claude-questions-menu (lookup-key claude-questions-map (kbd "C-c ?"))))
  (dolist (menu '(neomoon-menu-stage neomoon-menu-doctor claude-questions-menu))
    (should (commandp menu))))

(require 'claude-remote-home)
(require 'claude-remote-report)

(ert-deftest neomoon-menu-suffixes-are-commands ()
  "Every suffix of every menu is defined or autoloaded, so opening a menu cannot fail on one."
  (dolist (menu '(neomoon-menu-transcript neomoon-menu-board neomoon-menu-compose neomoon-menu-stage
                  neomoon-menu-doctor))
    (dolist (cmd (let (out)
                   (named-let walk ((x (get menu 'transient--layout)))
                     (cond ((vectorp x) (mapc #'walk x))
                           ((consp x) (when (keywordp (cadr x)) (ignore))
                                      (when (plist-get (and (proper-list-p x) (cdr x)) :command)
                                        (push (plist-get (cdr x) :command) out))
                                      (mapc #'walk (and (proper-list-p x) x)))))
                   out))
      (unless (memq cmd '(homun-update))
        (should (fboundp cmd))))))

(ert-deftest claude-remote-report-hitch-counts-slow-spans ()
  "Only a span over the limit is counted, by cause; a flush queues one entry."
  (let ((claude-remote-report--queue nil) (claude-remote-report--hitches (make-hash-table :test 'equal))
        (claude-remote-report-hitch-ms 100))
    (claude-remote-report--hitch "command" 'fast 10.0 10.05)
    (claude-remote-report--hitch "command" 'slow 10.0 10.3)
    (claude-remote-report--hitch "command" 'slow 10.0 10.2)
    (claude-remote-report--hitch-flush)
    (should (= 1 (length claude-remote-report--queue)))
    (let ((text (plist-get (car claude-remote-report--queue) :text)))
      (should (string-match-p "slow .*: 2 x, max 300 ms" text))
      (should-not (string-match-p "fast" text)))
    (should (= 0 (hash-table-count claude-remote-report--hitches)))))

(ert-deftest claude-remote-report-debugger-never-waits ()
  "With the report wrapper in, an error or a `debug' call is recorded and returns."
  (let ((claude-remote-report--queue nil) (claude-remote-report--sigs (make-hash-table :test 'equal))
        (claude-remote-report--debugger (lambda (&rest _) (error "old debugger reached"))))
    (should-not (claude-remote-report--debugger-fn 'error '(error "x")))
    (should-not (claude-remote-report--debugger-fn 'debug))
    (let ((claude-remote-report--inside t))
      (should-not (claude-remote-report--debugger-fn 'error '(error "y"))))))
