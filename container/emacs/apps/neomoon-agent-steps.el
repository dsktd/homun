;;; neomoon-agent-steps.el --- What one subagent is doing now, from the gateway's summary -*- lexical-binding: t -*-

;; The phone's agent detail asks the gateway (`GET /agent?id=ID&rev=REV') for a compact summary:
;; title, type, model, start and last-activity times, the start of the brief, the current step,
;; the last steps (newest first) and the report when it is done.  The model functions turn that
;; JSON into lines and are pure; `neomoon-agent-steps-insert' draws them.  The phone never
;; reads the raw transcript.

;;; Code:

(require 'subr-x)
(require 'seq)
(require 'json)
(require 'neomoon-button)
(require 'neomoon-clock)

(defconst neomoon-agent-steps-brief-folded 3 "Lines of the brief shown before it is expanded.")

(defun neomoon-agent-steps-parse (json)
  "The summary plist of the gateway's JSON string, lists for arrays."
  (json-parse-string json :object-type 'plist :array-type 'list :null-object nil))

(defun neomoon-agent-steps-same-p (summary)
  "Non-nil when SUMMARY is the gateway's answer that nothing changed."
  (eq (plist-get summary :same) t))

(defun neomoon-agent-steps-done-p (summary)
  "Non-nil when SUMMARY says the agent finished (JSON false parses to :false)."
  (eq (plist-get summary :done) t))

(defun neomoon-agent-steps-header (summary now)
  "The lines under SUMMARY's title: type and model, elapsed, last activity.
NOW is epoch seconds."
  (let ((start (plist-get summary :start)) (last (plist-get summary :last)))
    (delq nil
          (list (let ((kind (string-join (delq nil (list (plist-get summary :type)
                                                         (plist-get summary :model)))
                                         " · ")))
                  (and (not (string-empty-p kind)) kind))
                (and start (format "%s %s" (if (neomoon-agent-steps-done-p summary) "took" "running")
                                   (neomoon-stage-age (- (if (and (neomoon-agent-steps-done-p summary) last)
                                                                   last now)
                                                               start))))
                (and last (not (neomoon-agent-steps-done-p summary))
                     (format "active %s ago" (neomoon-stage-age (- now last))))))))

(defun neomoon-agent-steps-brief (summary expanded)
  "The brief lines of SUMMARY to show: all when EXPANDED, else the first few.
The cdr is the number of lines hidden."
  (let ((all (append (plist-get summary :brief) nil)))
    (if expanded
        (cons all 0)
      (cons (seq-take all neomoon-agent-steps-brief-folded)
            (max 0 (- (length all) neomoon-agent-steps-brief-folded))))))

(defun neomoon-agent-steps-step-line (step)
  "One step as a line: \"Tool: arg\", or what the agent said."
  (if-let* ((tool (plist-get step :tool)))
      (if-let* ((arg (plist-get step :arg))) (format "%s: %s" tool arg) tool)
    (format "“%s”" (or (plist-get step :text) ""))))

(defun neomoon-agent-steps-lines (summary)
  "The step lines of SUMMARY, newest first."
  (mapcar #'neomoon-agent-steps-step-line (plist-get summary :steps)))

;;; Drawing

(defun neomoon-agent-steps--label (text)
  (insert "\n" (propertize text 'face '(shadow bold)) "\n"))

(defun neomoon-agent-steps-insert (summary expanded toggle &optional phone now)
  "Insert the detail of SUMMARY at point.
EXPANDED shows the whole brief; TOGGLE (no arguments) flips it.  PHONE pads
buttons to thumb height; NOW is epoch seconds."
  (let ((now (or now (floor (float-time)))))
    (dolist (line (neomoon-agent-steps-header summary now))
      (insert (propertize line 'face 'shadow) "\n"))
    (when-let* ((current (plist-get summary :current)))
      (neomoon-agent-steps--label (if (neomoon-agent-steps-done-p summary) "Last step" "Now"))
      (insert current "\n"))
    (when-let* ((brief (plist-get summary :brief)))
      (let ((shown (neomoon-agent-steps-brief summary expanded)))
        (neomoon-agent-steps--label "Brief")
        (dolist (line (car shown)) (insert line "\n"))
        (when (or expanded (> (cdr shown) 0))
          (insert (neomoon-button (if expanded "Less" (format "%d more" (cdr shown)))
                                  'secondary toggle phone)
                  "\n"))
        brief))
    (when-let* ((lines (neomoon-agent-steps-lines summary)))
      (neomoon-agent-steps--label "Steps")
      (dolist (line lines)
        (insert (propertize (truncate-string-to-width line 200 nil nil "…") 'face 'default) "\n")))
    (when-let* ((report (plist-get summary :report)))
      (neomoon-agent-steps--label "Final report")
      (insert report "\n"))))

(provide 'neomoon-agent-steps)
;;; neomoon-agent-steps.el ends here
