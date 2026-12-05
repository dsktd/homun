;;; extras.el --- goldens of the transcript's consumers -*- lexical-binding: t -*-
;; Loaded by golden.el after fixtures.el.  `golden--extra' runs one scenario in a transcript buffer;
;; its text is the golden transcript/extra-NAME.80.txt.

(require 'cl-lib)
(require 'claude-transcript-view)
(require 'neomoon-iface)

(defun golden--extra (name fixture fn)
  "Run FN (no arguments, in the buffer) on FIXTURE; its output is the golden extra-NAME."
  (golden--file "transcript" (concat "extra-" name) 80
                (golden--with-transcript fixture 80 (_r _f) (funcall fn))))

;;;; Keys: what n p ^ TAB S-TAB ]] [[ do

(defun golden--extra-keys ()
  (let (rows)
    (with-temp-buffer
      (claude-transcript-mode)
      (dolist (key '("n" "p" "^" "TAB" "<backtab>" "RET" "w" "g"))
        (push (format "%-16s %-9s %s" major-mode key (key-binding (kbd key))) rows)))
    (golden--file "transcript" "extra-keys" 80 (string-join (nreverse rows) "\n"))))

;;;; Evil normal-state keys

(defun golden--extra-evil-keys ()
  (require 'evil)
  (require 'neomoon-evil)
  (let ((keys '("]]" "[[" "^" "TAB" "<backtab>" "RET" "w" "gr" "q" "i" "a" "I" "A" "o" "O"
                "gs" "g/" "gb" "G" "?" "n" "C-c C-w"))
        rows)
    (with-temp-buffer
      (claude-transcript-mode)
      (evil-local-mode 1)
      (evil-normal-state)
      (dolist (key keys)
        (push (format "%-26s %-9s %s" major-mode key (key-binding (kbd key))) rows)))
    (golden--file "transcript" "extra-evil-keys" 80 (string-join (nreverse rows) "\n"))))

;;;; Interface entries: the same prompts, texts and tools at the same places

(defun golden--extra-iface ()
  (golden--extra
   "iface" "mixed"
   (lambda ()
     (mapconcat (lambda (e)
                  (format "%s %s" (nth 3 e)
                          (save-excursion (goto-char (car e)) (skip-chars-forward "\n")
                                          (buffer-substring-no-properties
                                           (point) (min (line-end-position) (+ (point) 40))))))
                (neomoon-iface-transcript-entries) "\n"))))

;;;; Name rows: the face runs through the newline and extends to the window edge
(defun golden--extra-row-extend ()
  (golden--extra
   "row-extend" "mixed"
   (lambda ()
     (let (rows)
       (save-excursion
         (goto-char (point-min))
         (while-let ((m (text-property-search-forward 'claude-transcript-author nil
                                                      (lambda (_ v) (and v (cdr v))))))
           (goto-char (prop-match-beginning m))
           (let* ((eol (line-end-position)) (face (get-text-property eol 'face)))
             (unless (and face (face-attribute (car (ensure-list face)) :extend nil t)
                          (eq t (face-attribute (car (ensure-list face)) :extend nil t)))
               (golden--fail "row-extend: the name row at %d does not extend over its newline" eol))
             (push (format "%d %S" (line-number-at-pos) face) rows))
           (end-of-line)))
       (mapconcat #'identity (nreverse rows) "\n")))))

;;;; Compose: the reference chip of each entry; search: a hit inside a folded body opens it

(defun golden--extra-compose-ref ()
  (require 'claude-compose)
  (golden--extra
   "compose-ref" "mixed"
   (lambda ()
     (mapconcat (lambda (e) (goto-char (car e)) (format "%S" (claude-compose--ref-here)))
                (neomoon-iface-transcript-entries) "\n"))))

(defun golden--extra-search ()
  (require 'claude-transcript-search)
  (golden--extra
   "search" "mixed"
   (lambda ()
     (let ((before (homun-golden-dump))
           (found (claude-transcript-search--locate nil 2 "beta")))
       (goto-char (car found))
       (format "found %S at line %s\nclosed before: %s\n%s" (buffer-substring-no-properties (car found) (cdr found))
               (buffer-substring-no-properties (line-beginning-position) (line-end-position))
               (if (string-match-p "beta" before) "no" "yes")
               (homun-golden-dump))))))

;;;; More: a ```more fold, closed, then opened by its key

(defun golden--extra-more ()
  (require 'claude-transcript-more)
  (golden--extra
   "more" "extras-more"
   (lambda ()
     (let ((closed (homun-golden-dump)))
       (goto-char (or (next-single-property-change (point-min) 'claude-transcript-more) (point-min)))
       (claude-transcript-more-toggle)
       (concat closed "\n--- opened\n" (homun-golden-dump))))))

;;;; Expand: the buttons of a list, then an answer attached under its item

(defun golden--extra-expand ()
  (golden--extra-expand-with "expand" "extras-expand.append.jsonl")
  ;; The item is not in the model: the answer is a plain message
  (golden--extra-expand-with "expand-orphan" "extras-expand-orphan.append.jsonl" t))

(defun golden--extra-expand-with (name append &optional plain)
  "PLAIN drops the node markers."
  (require 'claude-transcript-expand)
  (golden--extra
   name "extras-expand"
   (lambda ()
     (let* ((dump (lambda () (let ((text (homun-golden-dump)))
                               (if plain (replace-regexp-in-string "^⟦.*⟧\n" "" text) text))))
            (before (funcall dump)))
       (write-region (with-temp-buffer
                       (insert-file-contents (expand-file-name (concat "transcript/" append) golden--fixtures))
                       (buffer-string))
                     nil claude-transcript--file t 'silent)
       (claude-transcript--update (current-buffer))
       (concat before "\n--- answered\n" (funcall dump))))))

;;;; Diagram: a mermaid block without a renderer shows its source and a label

(defun golden--extra-diagram ()
  (require 'claude-transcript-diagram)
  (let ((claude-transcript-diagram-text-command nil)
        (claude-transcript-diagram-renderer 'mmdr))
    (cl-letf (((symbol-function 'claude-transcript-diagram--images-p) #'ignore))
      (golden--extra "diagram" "extras-diagram" #'homun-golden-dump)))
  ;; The native renderer: the idle job runs, an svg image stands on the label, the source folds
  (let ((claude-transcript-diagram-text-command nil)
        (claude-transcript-diagram-renderer 'elisp)
        (claude-transcript-diagram-command nil)
        (claude-transcript-diagram-directory (file-name-as-directory (make-temp-file "golden-diagrams" t))))
    (cl-letf (((symbol-function 'claude-transcript-diagram--images-p) (lambda () t))
              ((symbol-function 'claude-transcript-diagram--image)
               (lambda (hash) (list 'image :type 'svg :file (concat hash ".svg")))))
      (unwind-protect
          (golden--extra
           "diagram-native" "extras-diagram-native"
           (lambda ()
             (maphash (lambda (h job)
                        (when (functionp job)
                          (neomoon-sched-cancel (cons 'diagram h))
                          (funcall job)))
                      claude-transcript-diagram--jobs)
             (let* ((pos (text-property-any (point-min) (point-max) 'claude-transcript-diagram-state 'image))
                    (spec (and pos (get-text-property pos 'display)))
                    (src (text-property-any (point-min) (point-max) 'invisible
                                            (claude-transcript-diagram--symbol
                                             (get-text-property (or pos (point-min)) 'claude-transcript-diagram))))
                    (file (and spec (expand-file-name (plist-get (cdr spec) :file)
                                                      claude-transcript-diagram-directory))))
               (format "image: %s\nsvg: %s\nfolded source: %s"
                       (and spec (plist-get (cdr spec) :type))
                       (and file (with-temp-buffer (insert-file-contents file) (looking-at-p "<svg")))
                       (and src (string-search "A[Start]" (buffer-substring-no-properties src (point-max))) t)))))
        (delete-directory claude-transcript-diagram-directory t)))))

;;;; Diff: the bodies of the Edit calls opened

(defun golden--extra-open-tools ()
  "Open every tool call of the buffer."
  (dolist (key (golden--tools)) (claude-transcript-view-fold key t)))

(defun golden--extra-diff ()
  (golden--extra "diff" "edits" (lambda () (golden--extra-open-tools) (homun-golden-dump))))

(defun golden--extra-toolrows ()
  "Every generic tool's settled row, with its fold open."
  (golden--extra "toolrows" "toolrows" (lambda () (golden--extra-open-tools) (homun-golden-dump))))

;;;; Stage: a scene embedded in a reply follows its scene, and survives a full draw

(defun golden--extra-stage ()
  (require 'claude-transcript-stage)
  (golden--extra-stage-stale)
  (let ((body "▎ Demo\none"))
    (cl-letf (((symbol-function 'claude-transcript-stage--body) (lambda (_id) body)))
      (golden--extra
       "stage" "extras-stage"
       (lambda ()
         (setq body "▎ Demo\none")
         (claude-transcript-stage--update "demo" body nil)
         (let ((first (homun-golden-dump)))
           (setq body "▎ Demo\ntwo")
           (claude-transcript-stage--update "demo" body nil)
           (let ((live (homun-golden-dump)))
             (claude-transcript-refresh nil t)
             (concat first "\n--- followed\n" live "\n--- drawn again\n" (homun-golden-dump)))))))))

(defun golden--extra-stage-stale ()
  "The scene changed while no update reached the buffer: a forced refresh shows its live text."
  (let ((body "▎ Demo\none"))
    (cl-letf (((symbol-function 'claude-transcript-stage--body) (lambda (_id) body)))
      (golden--extra
       "stage-stale" "extras-stage"
       (lambda ()
         (setq body "▎ Demo\none")
         (claude-transcript-refresh nil t)
         (let ((first (homun-golden-dump)))
           (setq body "▎ Demo\nthree")
           (claude-transcript-refresh nil t)
           (concat first "\n--- refreshed\n" (homun-golden-dump))))))))

;;;; Rewind and source: the turn and the message at each entry, and the way back to it

(defun golden--extra-rewind-source ()
  (require 'claude-transcript-rewind)
  (require 'claude-transcript-focus)
  (golden--extra
   "rewind-source" "mixed"
   (lambda ()
     (mapconcat
      (lambda (e)
        (goto-char (car e))
        (let* ((uuid (claude-transcript-focus--source-uuid))
               (back (and uuid (progn (goto-char (point-max)) (claude-transcript-focus--source-goto uuid)))))
          (format "%s turn=%s source=%s goto=%s" (nth 3 e)
                  (claude-transcript-rewind--turn-uuid (claude-transcript--current)) uuid
                  (and back (= back (car e))))))
      (neomoon-iface-transcript-entries) "\n"))))

;;;; A setting of the retired `claude-transcript-engine' is harmless

(defun golden--extra-past ()
  (setopt claude-transcript-engine 'sections)
  (with-temp-buffer
    (claude-transcript-mode)
    (unless (eq major-mode 'claude-transcript-mode)
      (golden--fail "past: a buffer made in %s" major-mode))))

;;;; Phone: whether the window follows, and the jump pill, as `claude-remote-home' asks

(defun golden--extra-phone ()
  (require 'claude-remote-home)
  (golden--extra
   "phone" "mixed"
   (lambda ()
     (let ((window (selected-window)) out)
       (set-window-buffer window (current-buffer))
       (dolist (state '(nil (t . 10) (nil . 10)))
         (set-window-parameter window 'claude-transcript-follow state)
         (dolist (unseen '(0 2))
           (setq claude-transcript--unseen unseen)
           (push (format "state=%S unseen=%d following=%s pill=%S" state unseen
                         (claude-transcript-following-p window)
                         (substring-no-properties (string-trim (claude-transcript-jump-pill))))
                 out)))
       (set-window-parameter window 'claude-transcript-follow nil)
       (string-join (nreverse out) "\n")))))

(defun golden--extra-node-api ()
  "The node API on the node engine: motions, up, text and fold agree with the entries."
  (golden--with-transcript "mixed" 80 (_r _f)
    (let ((starts (mapcar #'car (neomoon-iface-transcript-entries))))
      (goto-char (point-min))
      (claude-transcript-view-node-next 3)
      (unless (= (point) (nth 2 starts)) (golden--fail "node-next 3: at %d, want %d" (point) (nth 2 starts)))
      (claude-transcript-view-node-prev)
      (unless (= (point) (nth 1 starts)) (golden--fail "node-prev: at %d, want %d" (point) (nth 1 starts)))
      (goto-char (nth 2 starts))
      (claude-transcript-view-node-up)
      (unless (= (point) (car starts)) (golden--fail "node-up: at %d, want %d" (point) (car starts)))
      (goto-char (nth 2 starts))
      (let ((node (claude-transcript-view-node-at)))
        (unless (eq (claude-transcript-node-kind node) 'tool) (golden--fail "node-at is %S" node))
        (unless (string-match-p "ls /tmp/example" (claude-transcript-view-node-text node))
          (golden--fail "node-text lacks the command: %S" (claude-transcript-view-node-text node)))
        (let ((open (claude-transcript-view--open-p node)))
          (claude-transcript-view-toggle)
          (when (eq open (claude-transcript-view--open-p node)) (golden--fail "toggle did not fold"))
          (when (neomoon-view-check) (golden--fail "node api: %S" (neomoon-view-check))))))))

(provide 'golden-extras)
