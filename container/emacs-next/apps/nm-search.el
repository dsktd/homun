;;; nm-search.el --- Search a session's blocks and go to the hit -*- lexical-binding: t -*-

;; s in a transcript (or `M-x nm-search') asks for a string and lists the
;; blocks of the session that hold it, oldest first: its time, who said it
;; (You, the role, the tool) and the words around the match.  Choosing one
;; shows it: the transcript draws as far back as the hit, a tool row that
;; holds it is opened, and point goes to the match.  The search reads the
;; session document of the replica and nothing else (P1), so it covers
;; what the owner publishes, folded bodies and undrawn nodes included, and
;; needs no process.  The old search ran ripgrep over the session file and
;; a second command searched past sessions; neither is ported: the editor
;; holds no session file (P1).

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'nm-state)
(require 'nm-view)
(require 'nm-apps)
(require 'nm-tools)
(require 'nm-transcript)

(defun nm-search--strings (value)
  "Every string inside VALUE, a decoded JSON value."
  (cond ((stringp value) (list value))
        ((consp value) (append (nm-search--strings (car value)) (nm-search--strings (cdr value))))))

(defun nm-search--snippet (text query)
  "The words of TEXT around its first match of QUERY, on one line; nil without one."
  (let ((at (string-search (downcase query) (downcase text))))
    (and at (replace-regexp-in-string
             "[ \t\n]+" " "
             (concat (and (> at 30) "…") (substring text (max 0 (- at 30)) at)
                     (propertize (substring text at (+ at (length query))) 'face 'nm-bold)
                     (substring text (+ at (length query)) (min (length text) (+ at (length query) 50))))))))

(defun nm-search-hits (role query)
  "The blocks of ROLE's session that hold QUERY, oldest first, one per node.
Each is a plist: :key (the node of the transcript), :fold (the tool row to
open, or nil), :who, :time, :snippet and :after (the blocks after it)."
  (let* ((key (concat "session/" role)) (blocks (nm-get key 'blocks))
         (started (mapcar (lambda (turn) (cons (alist-get 'id turn) (alist-get 'started turn)))
                          (nm-get key 'turns)))
         (owner (make-hash-table :test #'equal)) (after (length blocks)) hits)
    (maphash (lambda (tool result) (puthash (alist-get 'id result) tool owner))
             (nm-transcript--pairs blocks (nm-get key 'agents)))
    (dolist (b blocks)
      (cl-decf after)
      (let* ((type (alist-get 'type b)) (id (alist-get 'id b)) (tool (gethash id owner))
             (node (or tool id))
             (snippet (and (not (alist-get 'agent b)) (not (string-empty-p query))
                           (seq-some (lambda (s) (nm-search--snippet s query))
                                     (cons (or (alist-get 'text b) "")
                                           (nm-search--strings (alist-get 'input b)))))))
        (when (and snippet (not (equal node (plist-get (car hits) :key))))
          (push (list :key node :fold (and (or tool (equal type "tool_use")) node) :after after
                      :time (alist-get (alist-get 'turn b) started nil nil #'equal) :snippet snippet
                      :who (pcase type
                             ("user" "You") ("text" (capitalize role))
                             ("tool_use" (nm-tools-label (or (alist-get 'tool b) "tool")))
                             ("tool_result" (if tool "result" "note")) (_ "note")))
                hits))))
    (nreverse hits)))

(defun nm-search-show (role hit query)
  "Show HIT, of `nm-search-hits' for QUERY, in ROLE's transcript, point on it."
  (pop-to-buffer (nm-transcript-open role))
  (let ((fold (plist-get hit :fold)) (folds (nm-get "ui/folds")))
    (when (and fold (not (alist-get (intern fold) folds)))
      (nm-ui-set "folds" (cons (cons (intern fold) t) folds))))
  (setq nm-transcript--limit (max (or nm-transcript--limit nm-transcript-viewport)
                                  (1+ (plist-get hit :after))))
  (nm-view-render)
  (goto-char (or (nm-view-pos (plist-get hit :key)) (user-error "That block is not drawn")))
  (let ((case-fold-search t)
        (end (or (next-single-property-change (point) 'nm-node) (point-max))))
    (when (search-forward query end t) (goto-char (match-beginning 0)))))

(defun nm-search--line (hit n)
  "The line that offers HIT, the Nth, for choosing."
  (format "%3d  %s  %-10s %s" n
          (if (plist-get hit :time) (format-time-string "%H:%M" (plist-get hit :time)) "     ")
          (plist-get hit :who) (plist-get hit :snippet)))

(defun nm-search (query)
  "Search the session of this transcript (else the focused role) for QUERY.
One hit is shown at once; more are offered in order, oldest first."
  (interactive (list (read-string "Search the transcript: ")))
  (let* ((role (or (and (derived-mode-p 'nm-view-mode) (eq (nm-view--def-name nm-view--def) 'transcript)
                        nm-view--arg)
                   (nm-get "ui/focus" 'role) (car (nm-view-args 'transcript))
                   (user-error "No session to search")))
         (hits (nm-search-hits role query))
         (lines (let ((n 0)) (mapcar (lambda (h) (cons (nm-search--line h (cl-incf n)) h)) hits))))
    (cond ((null hits) (message "No match for %s" query))
          ((null (cdr hits)) (nm-search-show role (car hits) query))
          (t (let ((pick (completing-read
                          (format "%d matches: " (length hits))
                          (lambda (string pred action)
                            (if (eq action 'metadata) '(metadata (display-sort-function . identity))
                              (complete-with-action action lines string pred)))
                          nil t)))
               (nm-search-show role (cdr (assoc pick lines)) query))))))

(keymap-set (nm-view-keymap 'transcript) "s" #'nm-search)

(nm-app nm-search :commands ((nm-search "/" "view")))

(provide 'nm-search)
;;; nm-search.el ends here
