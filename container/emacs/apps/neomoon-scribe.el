;;; neomoon-scribe.el --- The Scribe: a wisp-chat persona that tidies words into notes -*- lexical-binding: t -*-
;; SPDX-License-Identifier: Unlicense

;; The Scribe is one more persona of the wisp chat (the warm Haiku service, session id `scribe').
;; Open it with SPC n s, or press C-c s in any wisp chat box to switch to it and back.  What the
;; user says it turns into a tidy note for `neomoon-notes-file' or an idea for the tracker.  It
;; may ask one clarifying question.  It can write only through one validated, data-only action,
;; the last line of its answer:
;;   [[ACT]] {"note":{"title":"...","body":"..."}}
;;   [[ACT]] {"idea":{"title":"...","repo":"..."}}
;; Anything else (other keys, wrong types, over-long text, a repo that is not a plain name) is
;; dropped and nothing is written.  The idea becomes a tracker entry tagged `idea'.  Nothing goes
;; to the manager unless the user presses the box's existing forward button (the model ends a
;; message meant for the manager with [[WORK]]).

;;; Code:

(require 'json)
(require 'subr-x)
(require 'neomoon-paths)
(require 'neomoon-notes)
(require 'neomoon-wisp-chat)

(defconst neomoon-scribe--instructions
  "You are a scribe. Turn what the user says into one tidy note or one tracker idea. Answer in at most two short sentences. If something essential is missing, ask exactly one short clarifying question and write nothing yet. When you are ready, say in a few words what you filed and end your answer with one line starting [[ACT]] followed by a single JSON object, either {\"note\":{\"title\":\"one line\",\"body\":\"optional text\"}} for a note, or {\"idea\":{\"title\":\"one line\",\"repo\":\"repository name\"}} for a tracker idea (use an idea only when the user names a project or repository; otherwise write a note). No other keys, no markdown fences. You cannot run tools. Never contact the manager yourself: if the user wants something passed to the manager, say so briefly and end with the line [[WORK]] instead of [[ACT]]."
  "What the Scribe is told, in place of the generic read-only line.")

(defun neomoon-scribe--text (v max &optional required)
  "V when it is a string of at most MAX characters (and non-blank when REQUIRED)."
  (and (stringp v) (<= (length v) max) (or (not required) (not (string-blank-p v))) v))

(defun neomoon-scribe-validate (answer)
  "ANSWER's [[ACT]] line as (note TITLE BODY) or (idea TITLE REPO), or nil.
Strict: one object, one known key, known fields only, plain text in limits."
  (when-let* (((string-match "^\\[\\[ACT\\]\\][ \t]*\\(.*\\)[ \t]*\\'" (string-trim-right answer)))
              (obj (ignore-errors (json-parse-string (match-string 1 (string-trim-right answer))
                                                      :object-type 'alist :null-object nil)))
              ((and (listp obj) (= (length obj) 1)))
              (kind (caar obj)) (fields (cdar obj))
              ((and (listp fields) (consp fields) (consp (car fields)))))
    (let ((title (neomoon-scribe--text (alist-get 'title fields) 200 t))
          (keys (mapcar #'car fields)))
      (pcase kind
        ('note (let ((body (alist-get 'body fields)))
                 (and title (null (seq-difference keys '(title body)))
                      (or (null body) (neomoon-scribe--text body 4000))
                      (list 'note title (or body "")))))
        ('idea (let ((repo (alist-get 'repo fields)))
                 (and title (equal (sort (copy-sequence keys) #'string<) '(repo title))
                      (stringp repo) (string-match-p "\\`[A-Za-z0-9_.-]\\{1,60\\}\\'" repo)
                      (list 'idea title repo))))))))

(declare-function claude-tracker-add "claude-tracker")

(defun neomoon-scribe-apply (action)
  "Do the validated ACTION; return a line saying what was filed."
  (pcase action
    (`(note ,title ,body) (format "Filed note: %s" (string-remove-prefix "* " (neomoon-notes-add title body))))
    (`(idea ,title ,repo)
     (require 'claude-tracker)
     (format "Added idea #%s to %s" (claude-tracker-add (neomoon-root-file "context/tracker.org")
                                                        repo title nil nil ["idea"])
             repo))))

(defun neomoon-scribe-after (answer)
  "Run the valid action in the Scribe's ANSWER; a line for the box, or nil."
  (condition-case err
      (when-let* ((action (neomoon-scribe-validate answer)))
        (neomoon-scribe-apply action))
    (error (format "Could not file it: %s" (error-message-string err)))))

(setf (alist-get "scribe" neomoon-wisp-chat-personas nil nil #'equal)
      (list :name "the Scribe" :warm "scribe" :instructions neomoon-scribe--instructions
            :after #'neomoon-scribe-after))

;;;###autoload
(defun neomoon-scribe-open ()
  "Open the Scribe's chat box."
  (interactive)
  (neomoon-wisp-chat-open "scribe"))

(provide 'neomoon-scribe)
;;; neomoon-scribe.el ends here
