;;; claude-board-waiting.el --- "Waiting on you": the board's list of what needs an answer -*- coding: utf-8; lexical-binding: t -*-

;; SPDX-License-Identifier: Unlicense

;;; Commentary:

;; One row per pending permission prompt (`approve/requests/') and per open question of the
;; Manager (a message of its transcript with homun:click buttons that no click answered, and no
;; prompt of yours after it), oldest first, each with its age.  The heading line names the
;; approval modes in force (auto-deny, cooldown and the agents cooling down).  A prompt has
;; Deny only (the card says how to allow: the terminal, or the mode that has one), a question jumps to its message, a prompt whose agent is gone
;; is dimmed and only dismissed.  An item waiting over `claude-waiting-alert-after' seconds
;; raises one desk alert.  The board draws it as one keyed node (`neomoon-view-draw'), whose
;; signature holds the ages in minutes, so a tick that changes nothing redraws nothing.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'seq)
(require 'subr-x)
(require 'transient)
(require 'neomoon-dir)
(require 'neomoon-data)
(require 'neomoon-store)
(require 'claude-transcript-read)
(require 'claude-approve)

(defvar claude-approve-dir)
(defvar claude-transcript--widget-states)
(defvar claude-transcript--widget-log-time)
(defvar claude-attn-dir)
(declare-function claude-approve-answer "claude-approve")
(declare-function claude-approve-armed-p "claude-approve")
(declare-function claude-approve--find "claude-approve")
(declare-function claude-approve--agent "claude-approve")
(declare-function claude-approve--oneline "claude-approve")
(declare-function claude-approve-auto-deny-on-p "claude-approve")
(declare-function claude-approve-auto-deny-reason-text "claude-approve")
(declare-function claude-attn-notify "claude-attn")
(declare-function neomoon-button "neomoon-button")
(declare-function claude-transcript--widget-log-read "claude-transcript-widgets")
(declare-function claude-transcript-open "claude-transcript")

(defvar claude-waiting-alert-after 300 "Seconds an item waits before it raises a desk alert.")
(defvar claude-waiting--alerted (make-hash-table :test #'equal) "Item ids that raised their alert.")
(defvar claude-waiting--questions nil "Cache: (KEY . QUESTIONS) of the Manager's transcript.")
(defvar claude-waiting--item nil "The item the menu acts on.")

(defface claude-waiting-heading '((t :inherit bold)) "The heading of the section." :group 'claude)

(defun claude-waiting--read-json (file)
  "FILE's JSON as an alist, or nil; the store reads it again only when it changed."
  (let ((store (neomoon-store-open 'json file)))
    (neomoon-store-poll store)
    (prog1 (neomoon-store-value store)
      ;; A cooldown file that went away leaves no store behind
      (unless (file-exists-p file) (neomoon-store-drop store)))))

;;;; Questions

(defun claude-waiting--buttons (text)
  "The click buttons TEXT draws, as (ID . LABEL): links and buttons blocks."
  (let (ids)
    (let ((start 0))
      (while (string-match "\\[\\([^]\n]*\\)\\](\\(?:neomoon\\|homun\\):click/\\([A-Za-z0-9_.-]+\\)\\([?][^) \n]*\\)?)" text start)
        (setq start (match-end 0))
        (unless (string-match-p "state=done" (or (match-string 3 text) ""))
          (push (cons (match-string 2 text) (match-string 1 text)) ids))))
    (let ((start 0))
      (while (string-match "```widgetry\n\\(\\(?:.\\|\n\\)*?\\)```" text start)
        (setq start (match-end 0))
        (let ((block (match-string 1 text)) (pos 0))
          (when (string-match-p "(buttons" block)
            (while (string-match "(\\([A-Za-z0-9_.-]+\\) \"\\([^\"]*\\)\"\\([^)]*\\))" block pos)
              (setq pos (match-end 0))
              (unless (string-match-p ":done" (match-string 3 block))
                (push (cons (match-string 1 block) (match-string 2 block)) ids)))))))
    (nreverse ids)))

(defun claude-waiting--questions-read (file)
  "The open questions of the Manager's transcript FILE, oldest first."
  (require 'claude-transcript-widgets)
  (claude-transcript--widget-log-read)
  (let (questions)
    (dolist (entry (car (claude-transcript--tail-read file 3)))
      (pcase (claude-transcript--kind-of entry)
        ('prompt (setq questions nil))
        ('assistant
         (when-let* ((uuid (alist-get 'uuid entry))
                     (text (claude-transcript--text-of (claude-transcript--content-of entry)))
                     (buttons (claude-waiting--buttons text)))
           (push (list :kind 'question :id uuid :buttons buttons
                       :since (neomoon-data-iso-time (alist-get 'timestamp entry))
                       :text (string-join (mapcar #'cdr buttons) " / "))
                 questions)))))
    (nreverse questions)))

(defun claude-waiting--questions (file)
  "The open questions of FILE, read again when it or the answers changed."
  (when (and file (file-readable-p file))
    (let ((key (list file (file-attribute-size (file-attributes file))
                     (bound-and-true-p claude-transcript--widget-log-time))))
      (unless (equal (car claude-waiting--questions) key)
        (setq claude-waiting--questions (cons key (claude-waiting--questions-read file))))
      ;; An answer lands in the shared state: drop the questions it answered
      (seq-filter (lambda (q)
                    (cl-notany (lambda (b) (gethash (cons (plist-get q :id) (car b))
                                                    claude-transcript--widget-states))
                               (plist-get q :buttons)))
                  (cdr claude-waiting--questions)))))

;;;; Items

(defun claude-waiting-items (requests tasks file now)
  "The waiting items, oldest first: prompts of REQUESTS, questions of FILE.
TASKS are the board's rows, to tell a prompt whose agent is gone."
  (let ((live (delq nil (mapcar (lambda (task) (and (plist-get task :running) (plist-get task :id)))
                                tasks))))
    (sort (append
           (mapcar (lambda (request)
                     (let ((agent (alist-get 'agent request)))
                       (list :kind 'prompt :id (alist-get 'id request) :request request
                             :since (let ((s (alist-get 'since request))) (and (numberp s) s))
                             :text (format "%s: %s" (claude-approve--agent request)
                                           (claude-approve--oneline request))
                             :gone (and (listp agent) (alist-get 'id agent)
                                        (not (member (alist-get 'id agent) live))))))
                   requests)
           (claude-waiting--questions file))
          (lambda (a b) (< (or (plist-get a :since) now) (or (plist-get b :since) now))))))

(defun claude-waiting--age (item now)
  (let ((s (floor (- now (or (plist-get item :since) now)))))
    (cond ((< s 60) "<1m") ((< s 3600) (format "%dm" (/ s 60)))
          (t (format "%dh%02dm" (/ s 3600) (/ (% s 3600) 60))))))

(defun claude-waiting--alert (items now)
  "One desk alert per item that waited over `claude-waiting-alert-after'."
  (dolist (item items)
    (let ((id (plist-get item :id)))
      (when (and (not (plist-get item :gone)) (plist-get item :since)
                 (> (- now (plist-get item :since)) claude-waiting-alert-after)
                 (not (gethash id claude-waiting--alerted)))
        (puthash id t claude-waiting--alerted)
        (when (fboundp 'claude-attn-notify)
          (ignore-errors
            (claude-attn-notify (format "Waiting on you for %s: %s"
                                        (claude-waiting--age item now) (plist-get item :text)))))))))

;;;; Modes

(defun claude-waiting-modes (now)
  "The approval modes in force, as a list of strings."
  (let* ((dir (expand-file-name "answers/" claude-approve-dir))
         (settings (claude-waiting--read-json (expand-file-name "cooldown.json" dir)))
         (cool (not (eq (alist-get 'enabled settings t) :false)))
         cooled)
    (when cool
      (dolist (file (ignore-errors (directory-files (expand-file-name "cooldown/" claude-approve-dir)
                                                    t "\\.json\\'")))
        (let ((until (alist-get 'until (claude-waiting--read-json file))))
          (when (and (numberp until) (> until now))
            (push (format "%s %dm" (substring (file-name-base file) 0 (min 8 (length (file-name-base file))))
                          (ceiling (- until now) 60))
                  cooled)))))
    (delq nil (list (and (fboundp 'claude-approve-auto-deny-on-p) (claude-approve-auto-deny-on-p)
                         (if-let* ((why (claude-approve-auto-deny-reason-text)))
                             (format "auto-deny on: %s" why)
                           "auto-deny"))
                    (format "cooldown %s" (if cool "on" "off"))
                    (and cooled (concat "cooled: " (string-join (nreverse cooled) ", ")))))))

;;;; Acting

(defun claude-waiting--answer (item verdict)
  (let ((id (plist-get item :id)))
    (cond ((not (claude-approve--find id)) (message "No longer pending"))
          ((and (not (plist-get item :gone)) (not (claude-approve-armed-p id)))
           (message "Press ignored: the prompt just appeared"))
          (t (claude-approve-answer id verdict)))))

(defun claude-waiting--jump (item)
  "Show the message of the question ITEM in the Manager's transcript."
  (let ((file (plist-get (claude-waiting--main) :transcript)))
    (unless file (user-error "No Manager transcript"))
    (claude-transcript-open file)
    (goto-char (point-max))
    (when-let* ((label (cdr (car (plist-get item :buttons)))))
      (search-backward label nil t))))

(defun claude-waiting--main ()
  (and (fboundp 'claude-board--main) (claude-board--main)))

(transient-define-prefix claude-waiting-menu ()
  "Answer the waiting prompt."
  [("d" "Deny" (lambda () (interactive) (claude-waiting--answer claude-waiting--item "deny")))])

(defun claude-waiting-act ()
  "Act on the waiting item at point: Deny a prompt, show a question."
  (interactive)
  (let ((item (get-text-property (point) 'claude-waiting)))
    (unless item (user-error "No waiting item here"))
    (setq claude-waiting--item item)
    (cond ((eq (plist-get item :kind) 'question) (claude-waiting--jump item))
          ((plist-get item :gone) (claude-waiting--answer item "deny"))
          (t (call-interactively #'claude-waiting-menu)))))

(defvar claude-waiting-map
  (let ((map (make-sparse-keymap))) (define-key map (kbd "RET") #'claude-waiting-act) map))

;;;; Drawing

(defun claude-waiting-signature (items modes now)
  "What the section shows, as data: it changes when the text does."
  (list modes (mapcar (lambda (item) (list (plist-get item :id) (plist-get item :gone)
                                           (claude-waiting--age item now)))
                      items)))

(defun claude-waiting-insert (items modes now)
  "Insert the section for ITEMS and MODES at point."
  (insert (propertize (format "Waiting on you (%d)" (length items)) 'face 'claude-waiting-heading)
          (propertize (concat "  " (string-join modes " · ")) 'face 'shadow) "\n")
  (require 'neomoon-button)
  (dolist (item items)
    (let* ((start (point)) (gone (plist-get item :gone)) (question (eq (plist-get item :kind) 'question))
           ;; Under 70 columns the text takes a line, its buttons the one below
           (narrow (when-let* ((w (get-buffer-window (current-buffer) t))) (< (window-width w) 70)))) ; `claude-board-narrow-chars'
      (insert (format "%6s  " (claude-waiting--age item now))
              (truncate-string-to-width
               (propertize (concat (if question "? " "") (plist-get item :text)
                                   (if gone " (agent gone)" ""))
                           'face (and gone 'shadow))
               (if narrow 40 90) nil nil t)
              (if narrow "\n        " "  "))
      (cond (question (insert (neomoon-button "Jump" 'secondary (lambda () (claude-waiting--jump item)))))
            (gone (insert (neomoon-button "Dismiss" 'secondary
                                        (lambda () (claude-waiting--answer item "deny")))))
            (t (insert (propertize (neomoon-approve-allow-text (plist-get item :request)) 'face 'shadow) " "
                       (neomoon-button "Deny" 'secondary
                                     (lambda () (claude-waiting--answer item "deny"))))))
      (insert "\n")
      (add-text-properties start (point) (list 'claude-waiting item 'keymap claude-waiting-map)))))

(provide 'claude-board-waiting)
;;; claude-board-waiting.el ends here
