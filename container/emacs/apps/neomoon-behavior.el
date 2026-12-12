;;; neomoon-behavior.el --- SPC t v: the one place to steer the agents in the world -*- lexical-binding: t -*-
;; SPDX-License-Identifier: Unlicense

;; `neomoon-behavior' is a transient (SPC t v) with every switch of how the wisps and the ambient
;; mode behave: Vibe (and its timeout), wisps, the Haiku behaviour agent (and its rate), pointer
;; reaction, whimsy, reduced motion and "calm everyone".  Nothing else gives a user a direct say in
;; a wisp's behaviour: that changes from events, the reflex recipes and the behaviour agent.  Its
;; header shows the behaviour agent (on or off, last pick, next try, calls this hour, a short
;; history), and a board row under the manager says the same in one line.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'transient)
(require 'neomoon-wisp-persona)

(defvar neomoon-wisps)
(defvar neomoon-wisp--wisps)
(defvar neomoon-wisp-pointer-reaction)
(defvar neomoon-wisp-family)
(defvar neomoon-wisp-whimsy)
(defvar neomoon-neomacs-fx)
(defvar neomoon-vibe--on)
(defvar neomoon-vibe-timeout)
(declare-function neomoon-vibe-on "neomoon-vibe")
(declare-function neomoon-vibe-off "neomoon-vibe")
(declare-function neomoon-wisp-recipe-stop "neomoon-wisp-recipe")
(autoload 'neomoon-wisp-inspect-all "neomoon-wisp-inspect" "List every wisp and why it does what it does." t)
(declare-function claude-board--draw "claude-board")

(defun neomoon-behavior--set (symbol value)
  "Set the user option SYMBOL to VALUE through its setter."
  (funcall (or (get symbol 'custom-set) #'set) symbol value)
  (neomoon-behavior--redraw))

(defun neomoon-behavior--flip (symbol)
  (neomoon-behavior--set symbol (not (symbol-value symbol))))

(defun neomoon-behavior--mark (on) (if on "on" "off"))

(defun neomoon-behavior--when (time)
  "TIME (epoch) as a clock time, or \"-\"."
  (if time (format-time-string "%H:%M" time) "-"))

;;;; The agent's status

(defun neomoon-behavior-status-text ()
  "The behaviour agent in a few lines for the transient's header."
  (let* ((s (neomoon-wisp-persona-status)) (last (plist-get s :last)))
    (string-join
     (list (format "Behaviour agent: %s, %d of %d calls this hour"
                   (neomoon-behavior--mark (plist-get s :on)) (plist-get s :calls) (plist-get s :limit))
           (format "  last: %s" (if last (neomoon-wisp-persona-pick-line last) "none yet"))
           (format "  next try: %s" (if (plist-get s :on) (neomoon-behavior--when (plist-get s :next)) "off")))
     "\n")))

(defun neomoon-behavior-history ()
  "Show the last picks of the behaviour agent."
  (interactive)
  (let ((picks (plist-get (neomoon-wisp-persona-status) :history)))
    (with-current-buffer (get-buffer-create "*behaviour picks*")
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert "Behaviour agent, latest picks first (full log: "
                neomoon-wisp-persona-log-file ")\n\n")
        (if picks
            (dolist (p picks)
              (insert (neomoon-wisp-persona-pick-line p) "\n")
              (when-let* ((c (plist-get p :context)) ((not (string-empty-p c))))
                (insert "    seen: " c "\n")))
          (insert "No picks yet.\n"))
        (special-mode)
        (goto-char (point-min)))
      (pop-to-buffer (current-buffer)))))

;;;; Switches

(defun neomoon-behavior-vibe ()
  "Vibe on or off."
  (interactive)
  (require 'neomoon-vibe)
  (if neomoon-vibe--on (neomoon-vibe-off) (neomoon-vibe-on)))

(defun neomoon-behavior-vibe-timeout (minutes)
  "Switch Vibe off by itself after MINUTES (0: no limit)."
  (interactive (list (read-number "Vibe timeout in minutes (0 = none): " (or neomoon-vibe-timeout 0))))
  (require 'neomoon-vibe)
  (setq neomoon-vibe-timeout (and (> minutes 0) minutes)))

(defun neomoon-behavior-wisps () "Wisps on or off." (interactive) (neomoon-behavior--flip 'neomoon-wisps))
(defun neomoon-behavior-agent () "The behaviour agent on or off." (interactive)
       (neomoon-behavior--flip 'neomoon-wisp-persona-enabled))
(defun neomoon-behavior-rate (per-hour)
  "Ask the behaviour agent at most PER-HOUR times an hour."
  (interactive (list (read-number "Behaviour agent calls an hour: " neomoon-wisp-persona-per-hour)))
  (neomoon-behavior--set 'neomoon-wisp-persona-per-hour (max 1 (round per-hour))))
(defun neomoon-behavior-pointer () "Pointer reaction on or off." (interactive)
       (neomoon-behavior--flip 'neomoon-wisp-pointer-reaction))
(defun neomoon-behavior-family (link)
  "Turn LINK of `neomoon-wisp-family' (how a subagent shows its parent) on or off."
  (interactive (list (intern (completing-read "Family link: " '("tether" "hover" "orbit" "spark") nil t))))
  (require 'neomoon-wisp)
  (neomoon-behavior--set 'neomoon-wisp-family
                         (if (memq link neomoon-wisp-family) (remq link neomoon-wisp-family)
                           (cons link neomoon-wisp-family))))
(defun neomoon-behavior-whimsy () "Whimsy on or off." (interactive)
       (neomoon-behavior--flip 'neomoon-wisp-whimsy))
(defun neomoon-behavior-reduced-motion ()
  "Reduced motion on or off (it turns Neomoon's renderer effects off)."
  (interactive) (neomoon-behavior--flip 'neomoon-neomacs-fx))

(defun neomoon-behavior-calm ()
  "Stop every recipe a wisp runs, so each goes back to its usual ways."
  (interactive)
  (require 'neomoon-wisp-recipe)
  (dolist (w neomoon-wisp--wisps) (neomoon-wisp-recipe-stop w))
  (message "Everyone is calm"))

(defun neomoon-behavior--redraw ()
  (when (and (get-buffer "*claude-board*") (fboundp 'claude-board--draw))
    (with-current-buffer "*claude-board*" (ignore-errors (claude-board--draw)))))

(transient-define-prefix neomoon-behavior ()
  "How the agents in the world behave (SPC t v)."
  [:description (lambda () (neomoon-behavior-status-text))
   [("a" (lambda () (format "Behaviour agent: %s" (neomoon-behavior--mark neomoon-wisp-persona-enabled)))
     neomoon-behavior-agent :transient t)
    ("r" (lambda () (format "  rate: %d an hour" neomoon-wisp-persona-per-hour))
     neomoon-behavior-rate :transient t)
    ("h" "  history of picks" neomoon-behavior-history)
    ("i" "Inspect wisps" neomoon-wisp-inspect-all)]
   [("v" (lambda () (format "Vibe: %s" (neomoon-behavior--mark (bound-and-true-p neomoon-vibe--on))))
     neomoon-behavior-vibe :transient t)
    ("t" (lambda () (format "  timeout: %s" (if (bound-and-true-p neomoon-vibe-timeout)
                                                 (format "%s min" neomoon-vibe-timeout) "none")))
     neomoon-behavior-vibe-timeout :transient t)
    ("w" (lambda () (format "Wisps: %s" (neomoon-behavior--mark neomoon-wisps)))
     neomoon-behavior-wisps :transient t)]
   [("p" (lambda () (format "Pointer reaction: %s" (neomoon-behavior--mark neomoon-wisp-pointer-reaction)))
     neomoon-behavior-pointer :transient t)
    ("l" (lambda () (format "Family links: %s" (if (bound-and-true-p neomoon-wisp-family)
                                                   (mapconcat #'symbol-name neomoon-wisp-family " ") "off")))
     neomoon-behavior-family :transient t)
    ("y" (lambda () (format "Whimsy: %s" (neomoon-behavior--mark neomoon-wisp-whimsy)))
     neomoon-behavior-whimsy :transient t)
    ("m" (lambda () (format "Reduced motion: %s" (neomoon-behavior--mark (not neomoon-neomacs-fx))))
     neomoon-behavior-reduced-motion :transient t)
    ("c" "Calm everyone" neomoon-behavior-calm)]])

;;;; The board row, under the manager

(defun neomoon-behavior-board-rows ()
  "One row under the manager: the behaviour agent, its last pick and its calls.
It has no start time (no :started): an epoch 0 would show as a 56-year age."
  (let* ((s (neomoon-wisp-persona-status)) (last (plist-get s :last)) (on (plist-get s :on)))
    (list (list :kind 'cmd :id "behavior-agent" :heavy t :running t :role 'manager
                :container "claude-manager"
                :desc "Behaviour agent"
                :cmd (list :title "Behaviour agent" :state (if on "running" "cancelled")
                           :current (if on
                                        (format "%s, %d/%d an hour, next %s"
                                                (if last (format "%s %s" (plist-get last :wisp) (plist-get last :what)) "no pick yet")
                                                (plist-get s :calls) (plist-get s :limit)
                                                (neomoon-behavior--when (plist-get s :next)))
                                      "off")
                           :message "off")))))

(add-hook 'neomoon-wisp-persona-changed-hook #'neomoon-behavior--redraw)

(provide 'neomoon-behavior)
;;; neomoon-behavior.el ends here
