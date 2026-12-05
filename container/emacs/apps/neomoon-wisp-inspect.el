;;; neomoon-wisp-inspect.el --- Why each wisp does what it does -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: Unlicense

;; Every behaviour change of a wisp has a cause (`neomoon-wisp-cause', neomoon-wisp.el).  This shows
;; them in words: who the wisp is, what it does now, why, its mood or recipe and its last five
;; changes.  There is no hover popup: resting the pointer on a wisp only outlines it in the shader
;; (`layer_wisp', neomoon-wisp.el).  `neomoon-wisp-inspect-all' (SPC t v, i) lists every wisp in a
;; buffer; `neomoon-wisp-label.el' draws a shorter version of them on a right-click.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'neomoon-wisp)

(declare-function neomoon-wisp-chat-persona "neomoon-wisp-chat")
(declare-function neomoon-wisp-recipe--end "neomoon-wisp-recipe")

(defgroup neomoon-wisp-inspect nil "Why a wisp does what it does." :group 'neomoon-wisp)

(defconst neomoon-wisp-inspect--movements
  '((0 . "hopping") (1 . "meandering") (2 . "flying a mission") (3 . "working along lines")
    (4 . "working in circles") (5 . "playing") (6 . "meandering") (7 . "springing"))
  "The shader's movement numbers in words.")

;;;; The words

(defun neomoon-wisp-inspect--ago (time)
  "TIME (epoch) as \"4s ago\" or \"3m ago\"."
  (let ((s (max 0 (round (- (float-time) time)))))
    (cond ((< s 90) (format "%ds ago" s)) ((< s 5400) (format "%dm ago" (/ s 60)))
          (t (format "%dh ago" (/ s 3600))))))

(defun neomoon-wisp-inspect--who (w)
  "Who wisp W is: the agent's name, its type and its id."
  (let* ((id (format "%s" (plist-get w :id)))
         (name (and (fboundp 'neomoon-wisp-chat-persona)
                    (ignore-errors (plist-get (neomoon-wisp-chat-persona id) :name))))
         (type (plist-get (cdr (assoc id neomoon-wisp--agents)) :type)))
    (cond ((equal id neomoon-wisp--manager-id) (format "%s (the manager)" (or name "manager")))
          ((plist-get w :agent) (format "%s%s, agent %s" (or name "an agent")
                                        (if type (format " (%s)" type) "") id))
          (t (format "%s, %s" (or name id) (if (equal id neomoon-wisp--patrol-id) "patrol" "fixer repair"))))))

(defun neomoon-wisp-inspect--now-doing (w)
  "What wisp W does now: its movement and where it is headed."
  (let ((to (plist-get w :to)))
    (format "%s%s%s"
            (cond ((plist-get w :fade) "fading out")
                  ((plist-get w :ask) "waiting at the cursor")
                  (t (or (cdr (assq (or (plist-get w :mv) 0) neomoon-wisp-inspect--movements)) "moving")))
            (if to (format ", target %d,%d" (car to) (cdr to)) "")
            (if (plist-get w :resting) " (resting)" ""))))

(defun neomoon-wisp-inspect--mood (w)
  "The recipe wisp W runs with the time left, else its mood."
  (let* ((st (plist-get w :persona)) (name (plist-get (plist-get st :recipe) :name)))
    (if name
        (format "%s, %ds left" name (max 0 (round (- (or (plist-get st :until) 0) (float-time)))))
      (format "%s%s" (neomoon-wisp--mood w)
              (if (plist-get w :last-recipe) (format " (after %s)" (plist-get w :last-recipe)) "")))))

(defun neomoon-wisp-inspect--cause-line (entry)
  "One cause ENTRY as \"12:01:05 pointer: push away (x3)\"."
  (format "%s %s: %s%s" (format-time-string "%H:%M:%S" (plist-get entry :time))
          (plist-get entry :sym) (plist-get entry :text)
          (if (> (or (plist-get entry :n) 1) 1) (format " (x%d)" (plist-get entry :n)) "")))

(defun neomoon-wisp-inspect-lines (w)
  "Wisp W explained as a list of lines: who, doing, why, mood, recent."
  (let* ((causes (plist-get w :causes)) (head (car causes)))
    (append
     (list (format "who: %s" (neomoon-wisp-inspect--who w))
           (format "doing: %s" (neomoon-wisp-inspect--now-doing w))
           (format "why: %s" (if head (format "%s: %s (%s)" (plist-get head :sym) (plist-get head :text)
                                              (neomoon-wisp-inspect--ago (plist-get head :time)))
                               "nothing noted yet"))
           (format "mood: %s" (neomoon-wisp-inspect--mood w))
           "recent:")
     (if causes
         (mapcar (lambda (e) (concat "  " (neomoon-wisp-inspect--cause-line e))) (seq-take causes 5))
       (list "  none")))))

(defun neomoon-wisp-inspect-text (w)
  "Wisp W explained as one string."
  (string-join (neomoon-wisp-inspect-lines w) "\n"))

;;;; All wisps

(defun neomoon-wisp-inspect-all ()
  "List every wisp, with why it does what it does."
  (interactive)
  (with-current-buffer (get-buffer-create "*wisps*")
    (let ((inhibit-read-only t))
      (erase-buffer)
      (insert "Wisps, and why they do what they do (full log: " (or neomoon-wisp-cause-log-file "off") ")\n")
      (if (null neomoon-wisp--wisps)
          (insert "\nNo wisps out.\n")
        (dolist (w (sort (copy-sequence neomoon-wisp--wisps)
                         (lambda (a b) (< (plist-get a :slot) (plist-get b :slot)))))
          (insert "\n" (string-join (neomoon-wisp-inspect-lines w) "\n") "\n")))
      (special-mode)
      (goto-char (point-min)))
    (pop-to-buffer (current-buffer))))

(provide 'neomoon-wisp-inspect)
;;; neomoon-wisp-inspect.el ends here
