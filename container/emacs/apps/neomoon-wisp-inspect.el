;;; neomoon-wisp-inspect.el --- Why each wisp does what it does -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: Unlicense

;; Every behaviour change of a wisp has a cause (`neomoon-wisp-cause', neomoon-wisp.el).  This shows
;; them as one foldable card per wisp (the `wisps' view): a swatch of its colour and shape, its name
;; and role, a state chip, its mood, why it does what it does in a sentence and its recent changes
;; with icons and relative times, a run of the same kind merged ("roam x4").  It redraws each second
;; while shown.  There is no hover popup: resting the pointer on a wisp only outlines it in the shader
;; (`layer_wisp', neomoon-wisp.el).  `neomoon-wisp-inspect-all' (SPC t v, i) lists every wisp in a
;; buffer; `neomoon-wisp-label.el' draws a shorter version of them on a right-click.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'neomoon-wisp)
(require 'neomoon-view)
(require 'neomoon-fold)

(declare-function neomoon-wisp-chat-persona "neomoon-wisp-chat")
(declare-function neomoon-wisp-recipe--end "neomoon-wisp-recipe")

(defgroup neomoon-wisp-inspect nil "Why a wisp does what it does." :group 'neomoon-wisp)

;;;; The cards

(defconst neomoon-wisp-inspect--icons
  '((ask . "?") (call . "☎") (exit . "⏻") (help . "✚") (patrol . "⟳") (play . "♪") (pointer . "➤")
    (read . "☰") (recipe . "✿") (repair . "⚒") (resize . "⇲") (rest . "☾") (roam . "~")
    (spark . "✦") (speak . "✎") (wander . "≈") (work . "⚙"))
  "A cause's kind as a glyph.")

(defconst neomoon-wisp-inspect--moods
  '((shy . "☁") (curious . "?") (playful . "♪") (calm . "☾") (neutral . "·"))
  "A mood as a glyph.")

(defvar-local neomoon-wisp-inspect--closed nil "Ids of the cards folded in this buffer.")

(defun neomoon-wisp-inspect--ago (time)
  "TIME (epoch) as \"4s ago\" or \"3m ago\"."
  (let ((s (max 0 (round (- (float-time) time)))))
    (cond ((< s 90) (format "%ds ago" s)) ((< s 5400) (format "%dm ago" (/ s 60)))
          (t (format "%dh ago" (/ s 3600))))))

(defun neomoon-wisp-inspect--name (w)
  "Wisp W as (NAME . ROLE): the agent's persona name, its type or part."
  (let* ((id (format "%s" (plist-get w :id)))
         (name (and (fboundp 'neomoon-wisp-chat-persona)
                    (ignore-errors (plist-get (neomoon-wisp-chat-persona id) :name))))
         (type (plist-get (cdr (assoc id neomoon-wisp--agents)) :type)))
    (cons (or name id)
          (cond ((equal id neomoon-wisp--manager-id) "manager")
                ((plist-get w :agent) (or (plist-get w :sub-name) type "agent"))
                ((equal id neomoon-wisp--patrol-id) "patrol")
                (t "fixer repair")))))

(defun neomoon-wisp-inspect--state (w)
  "The state of wisp W as (WORD . FACE) of a chip."
  (cond ((plist-get w :fade) '("fading" . shadow))
        ((plist-get w :ask) '("asking" . warning))
        ((plist-get w :resting) '("resting" . shadow))
        ((eql (plist-get w :mode) 3) '("working" . success))
        (t '("moving" . font-lock-type-face))))

(defun neomoon-wisp-inspect--mood (w)
  "The recipe wisp W runs with the time left, else its mood, as (GLYPH . WORDS)."
  (let* ((st (plist-get w :persona)) (name (plist-get (plist-get st :recipe) :name))
         (mood (neomoon-wisp--mood w)))
    (cons (alist-get mood neomoon-wisp-inspect--moods "·")
          (if name
              (format "%s, %ds left" name (max 0 (round (- (or (plist-get st :until) 0) (float-time)))))
            (symbol-name mood)))))

(defun neomoon-wisp-inspect--events (causes)
  "CAUSES (newest first) as at most five (SYM TEXT N TIME).
A run of one kind merges; it is named by its kind, a single change by its words."
  (let (out)
    (dolist (c causes)
      (if (eq (plist-get c :sym) (car (car out)))
          (let ((g (car out))) (setcar (nthcdr 2 g) (+ (nth 2 g) (or (plist-get c :n) 1))) (setcar (cdr g) nil))
        (push (list (plist-get c :sym) (plist-get c :text) (or (plist-get c :n) 1) (plist-get c :time)) out)))
    (mapcar (lambda (g) (list (nth 0 g) (or (nth 1 g) (symbol-name (nth 0 g))) (nth 2 g) (nth 3 g)))
            (seq-take (nreverse out) 5))))

(defun neomoon-wisp-inspect--card (w)
  "Wisp W as a plist of the words and colours its card shows."
  (let ((head (car (plist-get w :causes))) (who (neomoon-wisp-inspect--name w)))
    (list :id (format "%s" (plist-get w :id)) :rgb (plist-get w :rgb)
          :shape (cond ((plist-get w :small) "•") ((eql (neomoon-wisp--shape-flag w) 1) "●") (t "◉"))
          :name (car who) :role (cdr who) :state (neomoon-wisp-inspect--state w)
          :mood (neomoon-wisp-inspect--mood w)
          :why (if head (format "%s, %s." (replace-regexp-in-string "\\`." #'upcase (plist-get head :text))
                                (neomoon-wisp-inspect--ago (plist-get head :time)))
                 "Nothing noted yet.")
          :events (neomoon-wisp-inspect--events (plist-get w :causes)))))

(defun neomoon-wisp-inspect--toggle (id)
  "Fold or unfold the card of ID, redrawing it alone."
  (setq neomoon-wisp-inspect--closed (if (member id neomoon-wisp-inspect--closed)
                                         (remove id neomoon-wisp-inspect--closed)
                                       (cons id neomoon-wisp-inspect--closed)))
  (neomoon-view-render 'wisps (current-buffer)))

(defun neomoon-wisp-inspect-toggle ()
  "Fold or unfold the card at point."
  (interactive)
  (if-let* ((id (neomoon-view-key-at (point))) ((stringp id))) (neomoon-wisp-inspect--toggle id)
    (user-error "No card here")))

(defun neomoon-wisp-inspect--insert (c)
  "Insert card C: its header line, and unless folded its why and recent changes."
  (let* ((id (plist-get c :id)) (open (not (member id neomoon-wisp-inspect--closed)))
         (rgb (plist-get c :rgb)) (state (plist-get c :state)) (mood (plist-get c :mood))
         (colour (and rgb (apply #'format "#%02x%02x%02x" (mapcar (lambda (v) (round (* 255 v))) rgb)))))
    (insert "\n" (neomoon-fold-glyph open nil (lambda () (neomoon-wisp-inspect--toggle id))) " "
            (propertize (plist-get c :shape) 'face (if colour `(:foreground ,colour) 'default)) " "
            (propertize (plist-get c :name) 'face 'bold) " "
            (propertize (plist-get c :role) 'face 'shadow) "  "
            (propertize (format " %s " (car state)) 'face `(:inherit ,(cdr state) :inverse-video t)) "  "
            (car mood) " " (propertize (cdr mood) 'face 'shadow) "\n")
    (let ((start (point)))
      (insert "    " (plist-get c :why) "\n")
      (dolist (e (plist-get c :events))
        (insert (format "    %s %s%s  %s\n" (alist-get (nth 0 e) neomoon-wisp-inspect--icons "•") (nth 1 e)
                        (if (> (nth 2 e) 1) (format " x%d" (nth 2 e)) "")
                        (propertize (neomoon-wisp-inspect--ago (nth 3 e)) 'face 'shadow))))
      (unless open (put-text-property start (point) 'invisible t)))))

(defun neomoon-wisp-inspect--nodes (cards _viewport)
  "The nodes of CARDS; each signs its words, so a tick redraws what aged."
  (if (null cards)
      (list (list 'none nil "\nNo wisps out.\n"))
    (mapcar (lambda (c)
              (let ((closed (member (plist-get c :id) neomoon-wisp-inspect--closed)))
                (list (plist-get c :id) (list closed c) (lambda () (neomoon-wisp-inspect--insert c)))))
            cards)))

(neomoon-view-define 'wisps
                     :model (lambda () (sort (copy-sequence neomoon-wisp--wisps)
                                             (lambda (a b) (< (plist-get a :slot) (plist-get b :slot)))))
                     :layout (lambda (wisps _width) (mapcar #'neomoon-wisp-inspect--card wisps))
                     :text #'neomoon-wisp-inspect--nodes)

(define-derived-mode neomoon-wisp-inspect-mode special-mode "Wisps"
  "The wisps as cards, each with why it does what it does."
  (define-key neomoon-wisp-inspect-mode-map (kbd "TAB") #'neomoon-wisp-inspect-toggle))

(defun neomoon-wisp-inspect-all ()
  "Show every wisp as a card with why it does what it does; it updates while shown."
  (interactive)
  (with-current-buffer (get-buffer-create "*wisps*")
    (unless (derived-mode-p 'neomoon-wisp-inspect-mode)
      (neomoon-wisp-inspect-mode)
      (neomoon-view-tick-while-shown (lambda () (neomoon-view-render 'wisps (current-buffer)))))
    (neomoon-view-render 'wisps (current-buffer))
    (pop-to-buffer (current-buffer))))

(provide 'neomoon-wisp-inspect)
;;; neomoon-wisp-inspect.el ends here
