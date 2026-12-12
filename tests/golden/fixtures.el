;;; fixtures.el --- golden dumps of the fixtures in tests/el/golden -*- lexical-binding: t -*-
;; Loaded by golden.el (which defines golden--fail, golden--tools and golden--here).  Every fixture is
;; dumped at both widths into GOLDEN_DIR/<kind>/<name>.<width>.txt; bin/neomoon-golden compares them
;; with tests/el/golden.

(require 'cl-lib)
(require 'subr-x)
(require 'claude-transcript-model)
(require 'neomoon-golden-dump (expand-file-name "dump.el" golden--here))

(defvar golden--files nil "Alist (RELATIVE-PATH . TEXT) of the files to compare with tests/el/golden.")
(defvar golden--fixtures (expand-file-name "../el/golden/" golden--here))
(defconst golden--widths '(80 53))

(defun golden--file (kind name width text)
  (push (cons (format "%s/%s.%d.txt" kind name width) (concat text "\n")) golden--files))

(defmacro golden--at-width (width &rest body)
  "Run BODY as a window WIDTH columns wide shows it; 53 is the phone."
  (declare (indent 1))
  `(let ((neomoon-layout-phone (= ,width 53)))
     (cl-letf (((symbol-function 'window-body-width) (lambda (&rest _) ,width))
               ((symbol-function 'window-width) (lambda (&rest _) ,width)))
       ,@body)))

(defun golden--transcript-file (name)
  "Copy of the fixture NAME into a fresh projects directory; return (ROOT . FILE)."
  (let* ((root (make-temp-file "golden" t))
         (dir (expand-file-name "project" root))
         (file (expand-file-name "session.jsonl" dir)))
    (make-directory dir)
    (copy-file (expand-file-name (format "transcript/%s.jsonl" name) golden--fixtures) file)
    (cons root file)))

(defmacro golden--with-transcript (name width vars &rest body)
  "Render fixture NAME at WIDTH in a transcript buffer; VARS is (ROOT FILE)."
  (declare (indent 3))
  `(let* ((made (golden--transcript-file ,name))
          (,(car vars) (car made)) (,(cadr vars) (cdr made))
          (claude-transcript-projects-directory ,(car vars))
          (neomoon-golden-markers-function #'claude-transcript-view-markers))
     (unwind-protect
         (cl-letf (((symbol-function 'claude-transcript-diff-file) #'file-name-nondirectory))
           (golden--at-width ,width
             (with-temp-buffer
               (claude-transcript-mode)
               (setq claude-transcript--file ,(cadr vars))
               (claude-transcript--render claude-transcript-tail-turns)
               ,@body)))
       (delete-directory ,(car vars) t))))

(defun golden--transcript-fixtures ()
  (dolist (name '("edits" "mixed" "tools-identical" "toolrows"))
    (dolist (width golden--widths)
      (golden--with-transcript name width (_root _file)
        (when (neomoon-view-check) (golden--fail "view %s %d: %S" name width (neomoon-view-check)))
        (golden--file "transcript" name width (neomoon-golden-dump))))))

;;;; The model: one listing per fixture (key, kind, parent)

(defun golden--model ()
  (dolist (name '("edits" "mixed" "tools-identical" "toolrows"))
    (golden--with-transcript name 80 (_root file)
      (let* ((model (claude-transcript-model-create))
             (read (claude-transcript--tail-read file claude-transcript-tail-turns))
             (ingested (claude-transcript-model-ingest model (car read)))
             (nodes (claude-transcript-model-node-list model))
             (keys (mapcar #'claude-transcript-node-key nodes)))
        (unless (equal keys (delete-dups (copy-sequence keys)))
          (golden--fail "model %s: duplicate keys" name))
        (unless (equal (length (car ingested)) (length nodes))
          (golden--fail "model %s: ingest returned %d new nodes of %d" name (length (car ingested)) (length nodes)))
        (push (cons (format "transcript/%s.model.txt" name)
                    (concat (claude-transcript-model-listing model) "\n"))
              golden--files)))))

;;;; A resumed or forked session replays lines (same uuids, same tool use ids): the model drops and
;;;; counts them and the transcript draws each once.

(defun golden--dupuuid ()
  (dolist (width golden--widths)
    (golden--with-transcript "dupuuid" width (_root file)
      (let* ((model (claude-transcript-model-create))
             (read (claude-transcript--tail-read file claude-transcript-tail-turns))
             (_ (claude-transcript-model-ingest model (car read)))
             (keys (mapcar #'claude-transcript-node-key (claude-transcript-model-node-list model)))
             (dump (neomoon-golden-dump)))
        (unless (equal keys (delete-dups (copy-sequence keys)))
          (golden--fail "dupuuid: duplicate keys %S" keys))
        (unless (= (claude-transcript-model-duplicates model) 5)
          (golden--fail "dupuuid: %d duplicates counted, want 5" (claude-transcript-model-duplicates model)))
        (when (neomoon-view-check)
          (golden--fail "dupuuid %d: %S" width (neomoon-view-check)))
        (when (/= (with-temp-buffer (insert dump) (how-many "Check the disk" (point-min)))
                  1)
          (golden--fail "dupuuid %d: the replayed prompt is drawn more than once" width))
        (when (= width 80)
          (push (cons "transcript/dupuuid.model.txt"
                      (concat (claude-transcript-model-listing model) "\n"))
                golden--files))
        (golden--file "transcript" "dupuuid" width dump)))))

;;;; The fold sequence: three identical Bash calls, twice; only the 2nd of the first turn is open

(defun golden--view-open-tools ()
  (cl-loop for n in (claude-transcript-model-node-list claude-transcript-view--model)
           when (and (eq (claude-transcript-node-kind n) 'tool)
                     (string-match-p "toolu_1" (cadr (claude-transcript-node-key n)))
                     (claude-transcript-view--open-p n))
           collect (cadr (claude-transcript-node-key n))))

(defun golden--view-folds ()
  (dolist (width golden--widths)
    (golden--with-transcript "tools-identical" width (_root file)
      (let (steps (want '("toolu_12")))
        (cl-flet ((step (title &optional check)
                    (push (concat "--- " title "\n" (neomoon-golden-dump)) steps)
                    (when (and check (not (equal want (golden--view-open-tools))))
                      (golden--fail "view folds %d: after `%s' open first-turn tools are %S, want %S"
                                    width title (golden--view-open-tools) want))))
          (step "initial")
          (claude-transcript-view-fold '(tool "toolu_12") t)
          (step "open the 2nd" t)
          (write-region (with-temp-buffer
                          (insert-file-contents (expand-file-name "transcript/tools-identical.append.jsonl" golden--fixtures))
                          (buffer-string))
                        nil file t 'silent)
          (claude-transcript--update (current-buffer))
          (step "append a result and entries" t)
          (setq claude-transcript--turns 2)
          (claude-transcript-view--trim)
          (step "trim")
          (claude-transcript--button-load-earlier)
          (step "load earlier" t)
          (claude-transcript--render claude-transcript--turns t)
          (step "full re-render" t)
          (when (neomoon-view-check) (golden--fail "folds %d: %S" width (neomoon-view-check)))
          (golden--file "transcript" "tools-identical-folds" width
                        (string-join (nreverse steps) "\n")))))))

;;;; Board

(defun golden--board-files ()
  (dolist (width golden--widths)
    (golden--at-width width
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
            (golden--file "board" "basic" width (neomoon-golden-dump))
            (neomoon-sched-cancel (cons 'board-resize (current-buffer)))))))))

;;;; Compose header states

(defun golden--compose-header ()
  (require 'claude-compose)
  (dolist (width golden--widths)
    (golden--at-width width
      (let (out)
        ;; The desktop's header: a terminal frame adds a Send button
        (cl-letf (((symbol-function 'neomoon-usage-header) #'ignore)
                  ((symbol-function 'claude-compose--send-button)
                   (let ((send (symbol-function 'claude-compose--send-button)))
                     (lambda () (when (bound-and-true-p neomoon-layout-phone) (funcall send)))))
                  ((symbol-function 'neomoon-tools-role-style) (lambda (_) (list :color "#33aa33"))))
          (dolist (state '(("unknown")
                           ("listening" :role "manager" :name "Tally" :emoji "🐙")
                           ("offline" :role "manager" :name "Tally" :error "x")
                           ("nobody" :error "nobody listening")))
            (let ((claude-compose--who (cdr state)))
              (push (format "%s: %s" (car state) (substring-no-properties (claude-compose--header))) out))))
        (golden--file "compose" "header" width (string-join (nreverse out) "\n"))))))

;;;; Compose model: the label per state, the status while a turn runs

(defvar claude-compose--outbox)

(defun golden--compose-model ()
  (require 'claude-compose)
  (let (label status (calls 0))
    (cl-letf (((symbol-function 'claude-compose--bus-read)
               (lambda (_) (setq calls (1+ calls)) nil)))
      (let ((claude-compose--outbox nil) (claude-compose--bus-cache nil) (claude-compose--memos nil))
        ;; the label per model state
        (dolist (state `(("no bus" nil nil nil)
                         ("reader, idle" reader (:queued 0 :sending 0 :failed 0) nil)
                         ("queued and sending" reader (:queued 2 :sending 1 :failed 0) nil)
                         ("no reader, paused" no-reader (:queued 0 :sending 0 :failed 0 :paused t) nil)
                         ("bus failed" reader (:queued 0 :sending 0 :failed 3) nil)
                         ("message failed" nil nil "no channel")))
          (setq claude-compose--bus-cache (list (float-time) claude-compose--epoch 'manager
                                                (nth 1 state) (nth 2 state))
                claude-compose--outbox (and (nth 3 state)
                                            (list (list :id "1" :text "x" :state 'failed
                                                        :error (nth 3 state) :time 0.0))))
          (push (format "%s: %s" (car state) (substring-no-properties (claude-compose--state))) label))
        ;; the same model draws once: a second call is the same string object
        (let ((a (claude-compose--state)) (b (claude-compose--state)))
          (unless (eq a b) (golden--fail "compose label drawn again for the same model")))
        (setq claude-compose--bus-cache nil)
        (claude-compose-model) (claude-compose-model)
        (unless (= calls 1) (golden--fail "compose model read the bus %d times, want 1" calls))))
    (golden--file "compose" "label" 80 (string-join (nreverse label) "\n"))
    ;; the status line while a turn runs, from the transcript model
    (let ((file (make-temp-file "turn" nil ".jsonl")) (claude-compose--session nil))
      (with-temp-file file
        (insert "{\"type\":\"user\",\"uuid\":\"u1\",\"timestamp\":\"2026-01-01T00:00:00Z\",\"message\":{\"content\":\"go\"}}\n"
                "{\"type\":\"assistant\",\"uuid\":\"a1\",\"message\":{\"content\":[{\"type\":\"tool_use\",\"id\":\"t1\",\"name\":\"Bash\",\"input\":{\"description\":\"build it\"}}]}}\n"))
      (cl-letf (((symbol-function 'claude-compose--main-file) (lambda () file)))
        (let ((info (claude-compose--info-read)))
          (push (concat "working: " (substring-no-properties
                                     (claude-compose--status-string (plist-put info :start (- (float-time) 65)))))
                status))
        (append-to-file "{\"type\":\"assistant\",\"uuid\":\"a2\",\"message\":{\"stop_reason\":\"end_turn\",\"content\":[{\"type\":\"text\",\"text\":\"done\"}]}}\n" nil file)
        (push (format "ended: %S" (claude-compose--info-read)) status))
      (delete-file file))
    (golden--file "compose" "status" 80 (string-join (nreverse status) "\n"))))

;;;; Chip contrast: foreground, background and ratio of a chip per state and theme

(defun golden--luminance (hex)
  (let ((c (mapcar (lambda (v) (if (<= v 0.03928) (/ v 12.92) (expt (/ (+ v 0.055) 1.055) 2.4)))
                   (color-name-to-rgb hex))))
    (+ (* 0.2126 (nth 0 c)) (* 0.7152 (nth 1 c)) (* 0.0722 (nth 2 c)))))

(defun golden--ratio (a b)
  (let ((la (golden--luminance a)) (lb (golden--luminance b)))
    (/ (+ (max la lb) 0.05) (+ (min la lb) 0.05))))

(defconst golden--themes
  '((light "#ffffff" "#202020" "#d8d8d8" "#1a7f37" "#0550ae" "#6e7781" "#cf222e" "#9a6700")
    (dark "#101010" "#e0e0e0" "#2c2c2c" "#3fb950" "#79c0ff" "#8b949e" "#ff7b72" "#d29922"))
  "Fixed test themes: name, background, foreground, highlight, success, function, shadow, error, warning.")

(defun golden--theme (theme)
  (pcase-let ((`(,_ ,bg ,fg ,hl ,ok ,fn ,sh ,er ,wa) (assq theme golden--themes)))
    (dolist (spec `((default :background ,bg :foreground ,fg) (highlight :background ,hl :foreground ,fg)
                    (success :foreground ,ok) (font-lock-function-name-face :foreground ,fn)
                    (shadow :foreground ,sh) (error :foreground ,er) (warning :foreground ,wa)))
      (apply #'set-face-attribute (car spec) nil (cdr spec)))
    ;; the chip faces take their colours from the theme only
    (dolist (face '(widgetry-value widgetry-value-on))
      (set-face-attribute face nil :inherit (if (eq face 'widgetry-value) 'highlight '(success widgetry-value))
                          :inverse-video nil :background 'unspecified :foreground 'unspecified))))

(defvar golden--contrast-strict (getenv "GOLDEN_STRICT")
  "Non-nil (env GOLDEN_STRICT): a lit chip under 3.0 fails the check, not only its golden row.")

(defun golden--chip-contrast ()
  (let (rows)
    (dolist (theme '(light dark))
      (golden--theme theme)
      (dolist (state '(landed working queued failed blocked kind))
        (dolist (on '(nil t))
          (with-temp-buffer
            (let* ((face (intern (format "neomoon-trains-%s" state)))
                   (widget (widget-create 'widgetry-chips :tag "" :choices (list state) :value (and on (list state))
                                          :read-only t :faces (list (cons state face))))
                   (chip (nth 1 (widgetry-chips--parts widget)))
                   (frame (widgetry--frame (current-buffer)))
                   (attr (lambda (a) (widgetry--face-attribute (nth 1 chip) a frame)))
                   ;; the hex of the face, not a terminal's nearest of 8 colours
                   (bg (or (funcall attr :background) (face-attribute 'default :background)))
                   (fg (or (funcall attr :foreground) (face-attribute 'default :foreground)))
                   (ratio (golden--ratio fg bg)))
              (push (format "%-5s %-8s %-3s fg %s bg %s ratio %.2f%s" theme state (if on "lit" "off") fg bg ratio
                            (cond ((< ratio 3.0) " FAIL") ((< ratio 4.5) " dim") (t "")))
                    rows)
              ;; The FAIL rows are in the golden; they fail the check once the lit-chip fix
              ;; (0b7ec4e9, branch fix/pill-contrast) is on main and `golden--contrast-strict' is t.
              (when (and golden--contrast-strict on (< ratio 3.0))
                (golden--fail "chip contrast: %s lit %s has ratio %.2f (< 3.0)" theme state ratio)))))))
    (push (cons "chips-contrast.txt" (concat (string-join (nreverse rows) "\n") "\n")) golden--files)))

(defun golden--write-files (dir)
  "Write the collected files under DIR."
  (dolist (f golden--files)
    (let ((path (expand-file-name (car f) dir)))
      (make-directory (file-name-directory path) t)
      (write-region (cdr f) nil path nil 'silent))))

(provide 'golden-fixtures)
