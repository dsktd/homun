;;; claude-transcript-stage.el --- A stage scene embedded in the transcript -*- lexical-binding: t -*-

;; A ```stage <scene-id>``` fenced block, or a [label](homun:scene/<id>) link, in a reply draws
;; the scene's text in place.  It follows the scene live (every render of the scene rewrites the
;; region) and freezes at its final state when the scene closes: a frozen region is never
;; touched again, so old scrollback stays still and costs nothing.  A scene that is not open when
;; the message is drawn shows as ended.  The phone has the scenes mirrored, so it draws the same.

;;; Code:

(require 'claude-transcript-faces)
(require 'cl-lib)
(require 'subr-x)
(require 'neomoon-stage)
(require 'neomoon-stage-store)

(defconst claude-transcript-stage-id-regexp "\\`[A-Za-z0-9_.-]\\{1,64\\}\\'")

(defvar claude-transcript-stage--buffers nil "Transcript buffers holding a live embed.")

(defun claude-transcript-stage--body (id)
  "The drawn text of scene ID, a header line then the scene; nil when it is not
open."
  (when-let* ((s (gethash id neomoon-stage-scenes)))
    (concat (propertize (format "▎ %s" (neomoon-stage-scene-title s)) 'face 'shadow) "\n"
            (string-trim-right (neomoon-stage-text (neomoon-stage-scene-root s))))))

(defun claude-transcript-stage-embed (source id)
  "SOURCE (the block or link text, hidden) followed by the scene ID drawn in place."
  (when (string-match-p claude-transcript-stage-id-regexp id)
    (let* ((live (claude-transcript-stage--body id))
           (text (or live (propertize (format "▎ scene %s ended" id) 'face 'shadow))))
      (concat (propertize source 'invisible 'claude-transcript-markup
                          'display (and (bound-and-true-p claude-transcript-phone) ""))
              "\n"
              (apply #'propertize (concat text "\n") 'claude-transcript-stage id
                     (unless live '(claude-transcript-stage-frozen t)))))))

(defun claude-transcript-stage-live-texts (text)
  "The live bodies of the scenes TEXT embeds, for a node's signature."
  (let ((start 0) out)
    (while (string-match "```stage[ \t]*\n?[ \t]*\\([A-Za-z0-9_.-]+\\)\\|\\(?:neomoon\\|homun\\):scene/\\([A-Za-z0-9_.-]+\\)"
                         text start)
      (setq start (match-end 0))
      (push (claude-transcript-stage--body (or (match-string 1 text) (match-string 2 text))) out))
    (nreverse out)))

(defun claude-transcript-stage--regions (id)
  "The live (not frozen) regions of scene ID in the current buffer, as (BEG . END)."
  (let ((pos (point-min)) out)
    (while (< pos (point-max))
      (let ((end (next-single-property-change pos 'claude-transcript-stage nil (point-max))))
        (when (and (equal (get-text-property pos 'claude-transcript-stage) id)
                   (not (get-text-property pos 'claude-transcript-stage-frozen)))
          (push (cons pos end) out))
        (setq pos end)))
    out))

(defun claude-transcript-stage--rewrite (id text frozen)
  "Replace each live region of scene ID in the current buffer with TEXT; FROZEN
ends the following."
  (dolist (r (claude-transcript-stage--regions id))
    (unless (equal (buffer-substring-no-properties (car r) (cdr r)) (concat text "\n"))
      (let ((inhibit-read-only t) (inhibit-modification-hooks t) (buffer-undo-list t))
        (save-excursion
          (goto-char (car r))
          (delete-region (car r) (cdr r))
          (insert (apply #'propertize (concat text "\n") 'claude-transcript-stage id
                         (and frozen '(claude-transcript-stage-frozen t)))))))
    (when frozen
      (let ((inhibit-read-only t) (inhibit-modification-hooks t) (buffer-undo-list t))
        (put-text-property (car r) (min (point-max) (cdr r)) 'claude-transcript-stage-frozen t)))))

(defun claude-transcript-stage--candidates ()
  "The buffers that may hold an embed: the transcripts and those noted."
  (setq claude-transcript-stage--buffers (cl-delete-if-not #'buffer-live-p claude-transcript-stage--buffers))
  (delete-dups
   (append claude-transcript-stage--buffers
           (and (fboundp 'claude-transcript-mode)
                (seq-filter #'claude-transcript-buffer-p (buffer-list))))))

(defun claude-transcript-stage--update (id text frozen)
  (dolist (b (claude-transcript-stage--candidates))
    (with-current-buffer b (claude-transcript-stage--rewrite id text frozen))))

(defun claude-transcript-stage--rendered (s)
  "`neomoon-stage-render-functions': follow the scene S."
  (progn
    (when-let* ((text (claude-transcript-stage--body (neomoon-stage-scene-id s))))
      (claude-transcript-stage--update (neomoon-stage-scene-id s) text nil))))

(defun claude-transcript-stage--closed (s)
  "`neomoon-stage-closed-hook': the last state of S, then frozen."
  (let ((id (neomoon-stage-scene-id s)))
    (claude-transcript-stage--update
     id (concat (or (claude-transcript-stage--body id)
                    (concat (propertize (format "▎ %s" (neomoon-stage-scene-title s)) 'face 'shadow) "\n"
                            (string-trim-right (neomoon-stage-text (neomoon-stage-scene-root s)))))
                "\n" (propertize "▎ ended" 'face 'shadow))
     t)))

(defun claude-transcript-stage-note-buffer ()
  "Remember the current buffer as holding an embed (a buffer that is no
transcript)."
  (cl-pushnew (current-buffer) claude-transcript-stage--buffers))

(defun claude-transcript-stage--fence (language fence code raw _closing)
  "The embed of a ```stage block (the point `md-fence'), else nil."
  (and (equal language "stage")
       (claude-transcript-stage-embed
        raw (string-trim (concat (replace-regexp-in-string "\\`[ \t]*```stage" "" fence) code)))))

(add-hook 'neomoon-stage-render-functions #'claude-transcript-stage--rendered)
(add-hook 'neomoon-stage-closed-hook #'claude-transcript-stage--closed)

(provide 'claude-transcript-stage)
;;; claude-transcript-stage.el ends here
