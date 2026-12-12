;;; golden.el --- golden renders of the board and the transcript -*- lexical-binding: t -*-
;; Run by bin/neomoon-golden: emacs -Q --batch -L container/emacs -L container/emacs/widgetry -l tests/golden/golden.el
;; with GOLDEN_OUT naming the file to write.  Checks that need no snapshot fail on their own ("FAIL: ...");
;; the text written is compared to tests/golden/render.txt by the script.  No network, no daemon.

(require 'cl-lib)
(require 'subr-x)
(require 'neomoon-apps)
(neomoon-apps-load)
(require 'claude-board)
(require 'claude-transcript)
(require 'claude-transcript-view)
(require 'neomoon-trains)
(require 'widgetry-chips)

(set-time-zone-rule "UTC")
;; The renders pin every tool row, finished ones too
(setq neomoon-transcript-tools 'all)
(setq claude-agent-name "Manager") ; goldens do not depend on the host's roles

(defvar golden--here(file-name-directory (or load-file-name buffer-file-name)))
(defvar golden--failures nil)
(defvar golden--out "")

(defun golden--fail (fmt &rest args)
  (push (apply #'format fmt args) golden--failures))

(defun golden--emit (title text)
  (setq golden--out (concat golden--out "=== " title " ===\n" (string-trim-right text) "\n\n")))

(defun golden--dump ()
  "The visible text of the buffer, then per line a compact list of its face, line-prefix and
wrap-prefix runs: `@FROM-TO face=F lp=P wp=W' (columns, lp and wp only when set)."
  (let ((text "") (marks "") (line 1))
    (save-excursion
      (goto-char (point-min))
      (while (not (eobp))
        (let* ((bol (point)) (eol (line-end-position)) (shown "") (runs nil) (col 0) (pos bol))
          (while (< pos eol)
            (let* ((hidden (invisible-p pos))
                   (next (min eol (next-single-char-property-change pos 'face nil eol)
                              (next-single-char-property-change pos 'invisible nil eol)))
                   (str (buffer-substring-no-properties pos next)))
              (unless hidden
                (let ((face (get-text-property pos 'face)))
                  (when face (push (format "@%d-%d face=%S" col (+ col (length str)) face) runs)))
                (setq shown (concat shown str) col (+ col (length str))))
              (setq pos next)))
          ;; a line hidden with its newline is not there at all
          (unless (and (string-empty-p shown) (< eol (point-max)) (invisible-p eol) (> eol bol))
            (setq text (concat text shown "\n"))
            (let ((lp (get-text-property bol 'line-prefix)) (wp (get-text-property bol 'wrap-prefix)))
              (when (or runs lp wp)
                (setq marks (concat marks (format "%d:%s%s%s\n" line
                                                  (if lp (format " lp=%S" (substring-no-properties lp)) "")
                                                  (if wp (format " wp=%S" (substring-no-properties wp)) "")
                                                  (if runs (concat " " (string-join (nreverse runs) " ")) ""))))))
            (setq line (1+ line)))
          (forward-line 1))))
    (concat text "--- faces and prefixes\n" marks)))

;;;; Board: drawn twice, and a draw requested during a draw, give one table

(defun golden--board ()
  (let ((tasks (list (list :kind 'agent :desc "Fix the gate" :running t :transcript "/x/a.jsonl" :started 1000.0 :id "a1")
                     (list :kind 'agent :desc "Write docs" :running t :transcript "/x/b.jsonl" :started 2000.0 :id "b1")))
        (claude-board-visible-columns '(task)))
    (cl-letf (((symbol-function 'claude-board--mains) #'ignore)
              ((symbol-function 'claude-board--tasks) (lambda () tasks))
              ((symbol-function 'claude-board--meters) #'ignore)
              ((symbol-function 'claude-touch) #'ignore))
      (with-temp-buffer
        (claude-board-mode)
        (set-window-buffer (selected-window) (current-buffer))
        (claude-board--draw t)
        (claude-board--draw t)
        ;; a draw asked for while one runs, as a hook of a state change does
        (let ((again 0))
          (cl-letf (((symbol-function 'claude-board--watch)
                     (lambda (&rest _) (when (< again 2) (cl-incf again) (claude-board--draw t)))))
            (claude-board--draw t)))
        (let ((tables (how-many "^Status  Task" (point-min) (point-max))))
          (unless (= tables 1) (golden--fail "board: %d tables after three draws, want 1" tables)))
        (golden--emit "board" (golden--dump))
        (neomoon-sched-cancel (cons 'board-resize (current-buffer)))))))

;;;; Transcript: identical consecutive tool rows fold and unfold to the collapsed original

(defun golden--tools ()
  "The keys of the tool nodes of the buffer, in order."
  (cl-loop for n in (claude-transcript-model-node-list claude-transcript-view--model)
           when (eq (claude-transcript-node-kind n) 'tool)
           collect (claude-transcript-node-key n)))

(defun golden--transcript ()
  (let* ((root (make-temp-file "golden" t))
         (dir (expand-file-name "project" root))
         (file (expand-file-name "session.jsonl" dir))
         (claude-transcript-projects-directory root))
    (make-directory dir)
    (copy-file (expand-file-name "transcript.jsonl" golden--here) file)
    (unwind-protect
        (cl-letf (((symbol-function 'claude-transcript-diff-file) #'file-name-nondirectory))
          (with-temp-buffer
            (claude-transcript-mode)
            (setq claude-transcript--file file)
            (claude-transcript--render claude-transcript-tail-turns)
            (let ((base (golden--dump)))
              (unless (= 4 (how-many "✎ run.nu  \\+1 −1" (point-min) (point-max)))
                (golden--fail "transcript: want 4 rows `✎ run.nu  +1 −1'"))
              (golden--emit "transcript" base)
              ;; each order: the rows expanded one by one, then collapsed one by one
              (dolist (order '(((0 1 2 3) (0 1 2 3)) ((3 2 1 0) (0 1 2 3)) ((1 3 0 2) (3 1 2 0))
                               ((2 0 3 1) (2 3 0 1))))
                (dolist (i (car order)) (claude-transcript-view-fold (nth i (golden--tools)) t))
                (dolist (i (cadr order)) (claude-transcript-view-fold (nth i (golden--tools)) nil))
                (unless (equal base (golden--dump))
                  (when (getenv "GOLDEN_DEBUG") (golden--emit "after" (golden--dump)))
                  (golden--fail "transcript: expand/collapse order %S does not restore the collapsed rows" order))))))
      (delete-directory root t))))

;;;; A lit state chip has a foreground that differs from its background

(defun golden--lit-chip ()
  (with-temp-buffer
    (let ((widget (widget-create 'widgetry-chips :tag "" :choices '(task landed) :value '(landed) :read-only t
                                 :faces '((task . neomoon-trains-kind) (landed . neomoon-trains-landed)))))
      (let* ((parts (widgetry-chips--parts widget))
             (lit (nth 1 parts))
             (paint (widgetry--paint (nth 1 lit) (widgetry--frame (current-buffer)))))
        (golden--emit "lit chip" (format "label %S\nbackground %s\nforeground %s" (nth 0 lit) (nth 0 paint) (nth 1 paint)))
        (when (equal (nth 0 paint) (nth 1 paint))
          (golden--fail "chip: lit state chip has foreground = background (%s)" (nth 0 paint)))))))

(load (expand-file-name "fixtures.el" golden--here) nil t)
(load (expand-file-name "tail.el" golden--here) nil t)
(load (expand-file-name "extras.el" golden--here) nil t)

(let ((inhibit-message t))
  (dolist (check '(golden--board golden--transcript golden--lit-chip golden--transcript-fixtures
                                 golden--model golden--dupuuid golden--view-folds golden--tail golden--extra-keys golden--extra-evil-keys golden--extra-iface golden--extra-row-extend golden--extra-compose-ref golden--extra-search golden--extra-more golden--extra-expand golden--extra-diagram
                                 golden--extra-diff golden--extra-stage golden--extra-rewind-source golden--extra-past golden--extra-phone
                                 golden--extra-node-api golden--extra-toolrows
                                 golden--board-files golden--compose-header golden--compose-model
                                 golden--chip-contrast))
    (condition-case err (if (getenv "GOLDEN_RAISE")
                            (handler-bind ((error (lambda (_) (backtrace)))) (funcall check))
                          (funcall check))
      (error (golden--fail "%s: %S" check err)))))
(write-region golden--out nil (getenv "GOLDEN_OUT") nil 'silent)
(golden--write-files (getenv "GOLDEN_DIR"))
(when golden--failures
  (dolist (f (reverse golden--failures)) (princ (concat "FAIL: " f "\n")))
  (kill-emacs 1))
