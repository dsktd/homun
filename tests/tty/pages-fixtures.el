;;; pages-fixtures.el --- fixture data and openers for tests/tty/pages.el -*- lexical-binding: t -*-

;; $NEOMOON_ROOT and HOME are a temp dir (tests/tty/pages.py).  Each opener fills it with what its
;; page reads, stubs only what would leave the sandbox (the host, the bus), and shows the page in
;; the selected window.

(require 'cl-lib)
(require 'json)

(defvar tty-pages-root (getenv "NEOMOON_ROOT"))

(defun tty-pages--write (file text)
  (make-directory (file-name-directory file) t)
  (write-region text nil file nil 'quiet))

(defun tty-pages--json-line (obj) (concat (json-serialize obj) "\n"))

;;; Transcript: a prompt, a reply with a widget, a tool call with long output, a table

(defun tty-pages--session-file ()
  (expand-file-name "manager/session.jsonl" (expand-file-name "~/.claude/projects/-tty-fixture/")))

(defun tty-pages--session ()
  (let ((file (tty-pages--session-file))
        (long (mapconcat (lambda (i) (format "line %02d of a build log that is wider than a phone screen can hold" i))
                         (number-sequence 1 12) "\n")))
    (tty-pages--write
     file
     (concat
      (tty-pages--json-line `(:type "user" :uuid "u1" :timestamp "2026-11-18T03:51:22.692Z"
                              :message (:role "user" :content "Fix the wrapper warning, then show me the table")))
      (tty-pages--json-line `(:type "assistant" :uuid "a1" :timestamp "2026-11-18T03:51:26.000Z"
                              :message (:id "m1" :content [(:type "text" :text "Looking at it. Pick one:\n\n[Yes](neomoon:click/tty-yes) [No](neomoon:click/tty-no)\n\n```widgetry\n(buttons (now \"Now\") (later \"Later\"))\n```\n\n| name | value |\n|------|-------|\n| alpha | 1 |\n| a much longer name here | 22222 |\n")])))
      (tty-pages--json-line `(:type "assistant" :uuid "a2" :timestamp "2026-11-18T03:51:27.000Z"
                              :message (:id "m2" :content [(:type "tool_use" :id "toolu_bash" :name "Bash"
                                                            :input (:command "make -C /tmp/example all" :description "Build"))])))
      (tty-pages--json-line `(:type "user" :uuid "r1" :timestamp "2026-11-18T03:51:28.000Z"
                              :message (:role "user" :content [(:type "tool_result" :tool_use_id "toolu_bash"
                                                                :content ,long :is_error :false)])
                              :toolUseResult (:stdout ,long)))
      (tty-pages--json-line `(:type "assistant" :uuid "a3" :timestamp "2026-11-18T03:51:29.000Z"
                              :message (:id "m3" :content [(:type "text" :text "Done.")])))))
    file))

(defun tty-pages--open-transcript ()
  (require 'claude-transcript)
  (let ((file (tty-pages--session)))
    (switch-to-buffer (claude-transcript-buffer file))
    (goto-char (point-min))))

;;; Compose: a transcript with the box under it

(defun tty-pages--open-compose ()
  (require 'claude-compose)
  (tty-pages--open-transcript)
  ;; The fixture session is not a role's main one, so the pairing timer would hide the box
  (advice-add 'claude-compose--pair :override #'ignore)
  (cl-letf (((symbol-function 'claude-compose--main-file) (lambda () (tty-pages--session-file))))
    (call-interactively #'claude-compose))
  (insert "A draft message"))

;;; Board: the main session with two subagents and a permission prompt, a job, a watch run

(defun tty-pages--board-session ()
  "The main session's transcript, two running subagents under it and a pending approval."
  (let* ((project (expand-file-name claude-board-main-dir))
         (now (float-time))
         (stamp (format-time-string "%FT%T.000Z" (- now 300) t))
         (session (expand-file-name "11111111-aaaa.jsonl" project))
         (subs (expand-file-name "11111111-aaaa/subagents/" project)))
    (tty-pages--write session
                      (concat (tty-pages--json-line
                               `(:type "user" :uuid "m1" :timestamp ,stamp
                                 :message (:role "user" :content "Look into the build and fix it")))
                              (tty-pages--json-line
                               `(:type "assistant" :uuid "m2" :timestamp ,stamp
                                 :message (:id "mm" :model "claude-opus-4"
                                           :content [(:type "text" :text "Started two agents.")])))))
    (pcase-dolist (`(,id ,type ,desc) '(("a1" "implementer" "Fix the flaky build")
                                         ("a2" "researcher" "Read the failing logs")))
      (tty-pages--write (expand-file-name (format "agent-%s.meta.json" id) subs)
                        (json-serialize `(:agentType ,type :description ,desc)))
      (tty-pages--write (expand-file-name (format "agent-%s.jsonl" id) subs)
                        (tty-pages--json-line
                         `(:type "user" :uuid ,id :timestamp ,stamp
                           :message (:role "user" :content ,desc)))))
    (tty-pages--write (expand-file-name ".services/approve/requests/1-1.json" tty-pages-root)
                      (json-serialize `(:id "1-1" :tool "Bash" :summary "make install" :since ,(- now 30)
                                        :tool_input (:command "make install"))))))

(defun tty-pages--open-board ()
  (require 'claude-board)
  (require 'claude-approve)
  (tty-pages--board-session)
  (let ((now (float-time)))
    (tty-pages--write (expand-file-name ".services/jobs/running/build.json" tty-pages-root)
                      (json-serialize `(:name "build-everything" :since ,(- now 120))))
    (tty-pages--write (expand-file-name ".services/watch/runs/w1.json" tty-pages-root)
                      (json-serialize `(:name "watch-ci" :state "running" :since ,(- now 600)))))
  (claude-board)
  (switch-to-buffer "*claude-board*"))

;;; For you: what the manager filed

(defun tty-pages--open-for-you ()
  (require 'neomoon-for-you)
  (tty-pages--write neomoon-for-you-file
                    (json-serialize `[(:id "f1" :kind "host" :title "Run the update on the host"
                                       :command "neom container restart" :since ,(float-time))
                                      (:id "f2" :kind "playtest" :title "Try the new build" :since ,(float-time))]))
  (neomoon-for-you)
  (switch-to-buffer neomoon-for-you-buffer))

;;; Updates: the page with no launcher checkout, a host action

(defun tty-pages--open-updates ()
  (require 'neomoon-updates)
  (setq neomoon-updates--cache nil)
  (neomoon-updates)
  (switch-to-buffer neomoon-updates-buffer))

(setq tty-pages-openers
      '(("transcript" . tty-pages--open-transcript)
        ("compose" . tty-pages--open-compose)
        ("board" . tty-pages--open-board)
        ("for-you" . tty-pages--open-for-you)
        ("updates" . tty-pages--open-updates)))
