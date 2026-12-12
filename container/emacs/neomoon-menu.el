;;; neomoon-menu.el --- the ? menu of the transcript, board, compose, Stage, doctor, phone and questions -*- lexical-binding: t -*-
;; Each view lists its keys in a transient; every entry is a plain command, so the keys and the
;; menu cannot disagree.  `describe-mode' stays one key away (h).
(require 'transient)
(require 'neomoon-apps)

(autoload 'claude-transcript-visit "claude-transcript" nil t)
(autoload 'claude-transcript-view-source "claude-transcript-source" nil t)
(autoload 'claude-transcript-copy-block "claude-transcript" nil t)
(autoload 'claude-transcript-refresh "claude-transcript" nil t)
(autoload 'claude-transcript-toggle-follow "claude-transcript" nil t)
(autoload 'claude-transcript-goto-end "claude-transcript" nil t)
(autoload 'neomoon-transcript-goto-unread "claude-transcript-view" nil t)
(dolist (command '(neomoon-iface-next neomoon-iface-previous neomoon-iface-next-turn
                   neomoon-iface-previous-turn neomoon-iface-next-item neomoon-iface-toggle-fold neomoon-iface-copy
                   neomoon-iface-open neomoon-iface-to-normal))
  (autoload command "neomoon-iface" nil t))
(autoload 'claude-board-open "claude-board" nil t)
(autoload 'claude-board-open-todo "claude-board" nil t)
(autoload 'claude-board-stop "claude-board" nil t)
(autoload 'claude-board-toggle-peek "claude-board" nil t)
(autoload 'claude-board-toggles-menu "claude-board" nil t)
(autoload 'claude-board-toggle-activity-detail "claude-board" nil t)
(autoload 'claude-board-toggle-column "claude-board" nil t)
(autoload 'claude-board-work "claude-board" nil t)
(autoload 'claude-compose-send "claude-compose" nil t)
(autoload 'claude-compose-cancel "claude-compose" nil t)
(autoload 'claude-compose-previous "claude-compose" nil t)
(autoload 'claude-compose-next "claude-compose" nil t)
(autoload 'claude-compose-retry "claude-compose" nil t)
(autoload 'claude-compose-drop "claude-compose" nil t)
(autoload 'neomoon-stage-close-this "neomoon-stage-store" nil t)
(autoload 'neomoon-stage-pin-this "neomoon-stage-store" nil t)
(autoload 'neomoon-stage-scrub-back "neomoon-stage-store" nil t)
(autoload 'neomoon-stage-scrub-forward "neomoon-stage-store" nil t)
(autoload 'claude-doctor "claude-doctor" nil t)
(autoload 'claude-doctor-refresh "claude-doctor" nil t)
(declare-function homun-update "init")
(autoload 'neomoon-layout-phone-cycle "neomoon-layout" nil t)
(autoload 'claude-phone-talk "claude-phone" nil t)
(autoload 'claude-phone-board "claude-phone" nil t)
(autoload 'claude-phone-status "claude-phone" nil t)
(autoload 'neomoon-ask "neomoon-ask" nil t)
(autoload 'claude-signin "claude-signin" nil t)
(autoload 'neomoon-ask-phone "neomoon-ask" nil t)
(autoload 'neomoon-ask-copy "neomoon-ask" nil t)
(autoload 'neomoon-ask-back "neomoon-ask" nil t)
(autoload 'neomoon-updates "neomoon-updates" nil t)
(autoload 'claude-phone-updates "claude-phone" nil t)
(autoload 'claude-phone-for-you "claude-phone" nil t)
(autoload 'neomoon-for-you "neomoon-for-you" nil t)
(autoload 'neomoon-review "neomoon-review" nil t)
(autoload 'neomoon-activity "neomoon-activity" nil t)
(autoload 'neomoon-switch-role "neomoon-role" nil t)
(autoload 'neomoon-switch-role-previous "neomoon-role" nil t)
(autoload 'neomoon-role-tab-detach "neomoon-role-tabs" nil t)
(autoload 'neomoon-activity-board "neomoon-activity" nil t)

;;;###autoload (autoload 'neomoon-menu-transcript "neomoon-menu" nil t)
(transient-define-prefix neomoon-menu-transcript ()
  "Keys of the transcript."
  [["Act"
    ("RET" "visit at point" claude-transcript-visit)
    ("C-c C-w" "copy code block" claude-transcript-copy-block)
    ("C-c C-r" "retry failed send" claude-compose-retry)
    ("C-c C-d" "drop failed send" claude-compose-drop)
    ("gS" "view raw source" claude-transcript-view-source)]
   ["View"
    ("gr" "refresh" claude-transcript-refresh)
    ("f" "toggle follow" claude-transcript-toggle-follow)
    ("M->" "end" claude-transcript-goto-end)
    ("gu" "first unread" neomoon-transcript-goto-unread)
    ("h" "describe mode" describe-mode)
    ("q" "quit" bury-buffer)]
   ["Entries" :if (lambda () (and (fboundp 'evil-neomoon-interface-state-p)
                                  (evil-neomoon-interface-state-p)))
    ("gt" "next role" neomoon-switch-role)
    ("gT" "previous role" neomoon-switch-role-previous)
    ("gd" "role in its own frame" neomoon-role-tab-detach)
    ("M-j" "next message of yours" neomoon-iface-next-prompt)
    ("M-k" "previous message of yours" neomoon-iface-previous-prompt)
    ("]]" "next turn of yours" neomoon-iface-next-turn)
    ("[[" "previous turn of yours" neomoon-iface-previous-turn)
    ("TAB" "fold or unfold at point" neomoon-iface-toggle-fold)
    ("]i" "next item in entry" neomoon-iface-next-item)
    ("y" "copy entry or block" neomoon-iface-copy)
    ("gb" "quick question" neomoon-ask)
    ("o" "open link" neomoon-iface-open)
    ("i" "text: normal state" neomoon-iface-to-normal)]
   ["Screen" :if (lambda () (bound-and-true-p claude-transcript-phone))
    ("N" "Next role" neomoon-switch-role)
    ("T" "Talk" claude-phone-talk)
    ("B" "Board" claude-phone-board)
    ("V" "Activity" neomoon-activity)
    ("S" "Status" claude-phone-status)
    ("L" "Layout: auto, one column, two panes" neomoon-layout-phone-cycle)
    ("A" "Ask a quick question" neomoon-ask-phone)]
   ["Neomoon" :if (lambda () (bound-and-true-p claude-transcript-phone))
    ("U" "Update the Elisp" homun-update)
    ("u" "Updates" claude-phone-updates)
    ("W" "For you" claude-phone-for-you)
    ("I" "Sign in" claude-signin)]])

;; Apps add entries to the Act group after "C-c C-d" (point `menu-transcript-act')
(neomoon-apps-transient 'neomoon-menu-transcript 'menu-transcript-act "C-c C-d")

;; Apps add entries to the View group after "f" (point `menu-transcript-focus')
(neomoon-apps-transient 'neomoon-menu-transcript 'menu-transcript-focus "f")

;; Apps add entries to the View group after "g" (points `menu-transcript-past' then `-view': each
;; call inserts right after "g")
(neomoon-apps-transient 'neomoon-menu-transcript 'menu-transcript-past "g")
(neomoon-apps-transient 'neomoon-menu-transcript 'menu-transcript-view "g")

;;;###autoload (autoload 'neomoon-menu-ask "neomoon-menu" nil t)
(transient-define-prefix neomoon-menu-ask ()
  "Keys of the quick-question buffer."
  [["Ask"
    ("a" "ask another" neomoon-ask)
    ("c" "copy the newest answer" neomoon-ask-copy)
    ("b" "back (phone)" neomoon-ask-back)
    ("q" "quit" quit-window)]])

;;;###autoload (autoload 'neomoon-menu-board "neomoon-menu" nil t)
(transient-define-prefix neomoon-menu-board ()
  "Keys of the board."
  [["Agent at point"
    ("RET" "open" claude-board-open)
    ("i" "detail" claude-board-detail)
    ("TAB" "peek (fold)" claude-board-toggle-peek)
    ("a" "activity" neomoon-activity-board)
    ("t" "todo" claude-board-open-todo)
    ("x" "stop" claude-board-stop)]
   ["View"
    ("g" "refresh" revert-buffer)
    ("d" "latest column" claude-board-toggle-activity-detail)
    ("c" "columns" claude-board-toggle-column)
    ("s" "toggles" claude-board-toggles-menu)
    ("w" "Work page" claude-board-work)
    ("h" "describe mode" describe-mode)
    ("q" "quit" quit-window)]
   ["Elsewhere"
    ("U" "Updates" neomoon-updates)
    ("W" "For you" neomoon-for-you)
    ("R" "Reviews" neomoon-review)]])

;;;###autoload (autoload 'neomoon-menu-work "neomoon-menu" nil t)
(transient-define-prefix neomoon-menu-work ()
  "Keys of the Work page; SPC m opens it too."
  [["At point"
    ("RET" "open agent or milestone notes" neomoon-work-open)
    ("TAB" "fold" neomoon-work-toggle)
    ("i" "detail" claude-board-detail)
    ("t" "todo" claude-board-open-todo)
    ("x" "stop agent" claude-board-stop)]
   ["Page"
    ("S-TAB" "fold all" neomoon-work-expand-all)
    ("a" "activity buffer" neomoon-activity)
    ("f" "finished today" neomoon-work-toggle-finished)
    ("w" "error warnings" neomoon-work-toggle-warnings)
    ("r" "resolved errors" neomoon-work-toggle-resolved)
    ("g" "refresh" neomoon-work-refresh)
    ("h" "describe mode" describe-mode)
    ("q" "quit" quit-window)]])

(defun neomoon-menu--plug-apps ()
  "Add the Work menu entries apps declare (point `work-menu'), after `i'."
  (neomoon-apps-transient 'neomoon-menu-work 'work-menu "i"))
(neomoon-menu--plug-apps)

;;;###autoload (autoload 'neomoon-menu-agenda "neomoon-menu" nil t)
(transient-define-prefix neomoon-menu-agenda ()
  "Keys of the Agenda page."
  [["At point"
    ("RET" "jump to the entry" org-agenda-switch-to)
    ("t" "set state" org-agenda-todo)]
   ["Page"
    ("g" "refresh" neomoon-agenda-refresh)
    ("h" "describe mode" describe-mode)
    ("q" "quit" quit-window)]])

;;;###autoload (autoload 'neomoon-menu-compose "neomoon-menu" nil t)
(transient-define-prefix neomoon-menu-compose ()
  "Keys of the compose buffer."
  [["Message"
    ("C-c C-c" "send" claude-compose-send)
    ("C-c C-k" "close, keep draft" claude-compose-cancel)
    ("C-c a" "quick question" neomoon-ask)]
   ["History"
    ("M-p" "previous" claude-compose-previous)
    ("M-n" "next" claude-compose-next)
    ("C-c C-r" "retry failed" claude-compose-retry)
    ("C-c C-d" "drop failed" claude-compose-drop)
    ("M-j" "next agent" neomoon-switch-role)
    ("M-k" "previous agent" neomoon-switch-role-previous)]])

;;;###autoload (autoload 'neomoon-menu-doctor "neomoon-menu" nil t)
(transient-define-prefix neomoon-menu-doctor ()
  "Keys of the doctor scene."
  [["Doctor"
    ("r" "run the checks again" claude-doctor-refresh)
    ("d" "show the doctor scene" claude-doctor)]])

;;;###autoload (autoload 'neomoon-menu-stage "neomoon-menu" nil t)
(transient-define-prefix neomoon-menu-stage ()
  "Keys of a Stage scene."
  [["Scene"
    ("k" "close" neomoon-stage-close-this)
    ("p" "pin or unpin" neomoon-stage-pin-this)
    ("[" "back in the patch log" neomoon-stage-scrub-back)
    ("]" "forward in the patch log" neomoon-stage-scrub-forward)]
   ["View"
    ("D" "doctor" neomoon-menu-doctor)
    ("h" "describe mode" describe-mode)
    ("q" "quit" quit-window)]])

;; Apps add entries to the Scene group after "]" (point `menu-stage-scene': each call inserts
;; right after "]", so the list is in reverse)
(neomoon-apps-transient 'neomoon-menu-stage 'menu-stage-scene "]")

(provide 'neomoon-menu)
;;; neomoon-menu.el ends here
