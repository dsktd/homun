;;; claude-transcript-stage-test.el --- ERT for scenes embedded in the transcript -*- lexical-binding: t -*-

(require 'ert)
(require 'neomoon-apps)
(neomoon-apps-load)
(require 'claude-transcript)
(require 'claude-transcript-stage)

(defmacro claude-transcript-stage-test--with (&rest body)
  `(let* ((neomoon-stage-dir (file-name-as-directory (make-temp-file "stage" t)))
          (neomoon-stage-scenes (make-hash-table :test #'equal))
          (neomoon-stage-bind--no-timer t) (neomoon-clock--clients nil)
          (claude-transcript-stage--buffers nil))
     (cl-letf (((symbol-function 'neomoon-clock-dirty) #'ignore))
       (unwind-protect (progn ,@body)
         (dolist (b (buffer-list))
           (when (string-prefix-p "*stage " (buffer-name b)) (kill-buffer b)))
         (delete-directory neomoon-stage-dir t)))))

(defun claude-transcript-stage-test--scene (text)
  (neomoon-stage-show "manager" "job" "Job" `((type . "text") (id . "t") (text . ,text)) "turn"))

(ert-deftest claude-transcript-stage-fence-draws-the-scene ()
  (claude-transcript-stage-test--with
   (claude-transcript-stage-test--scene "alpha")
   (let ((out (claude-transcript--fmt-markdown "before\n```stage job\n```\nafter\n")))
     (should (string-match-p "alpha" out))
     (should (string-match-p "Job" out))
     (should (string-match-p "before" out)) (should (string-match-p "after" out)))))

(ert-deftest claude-transcript-stage-link-draws-the-scene ()
  (claude-transcript-stage-test--with
   (claude-transcript-stage-test--scene "alpha")
   (let ((claude-transcript--widget-message "m") (claude-transcript--widget-lines 0)
         (claude-transcript--widget-refs nil))
     (should (string-match-p "alpha" (claude-transcript--fmt-neomoon-links "see [it](homun:scene/job) now"))))))

(ert-deftest claude-transcript-stage-follows-then-freezes-at-the-end ()
  (claude-transcript-stage-test--with
   (claude-transcript-stage-test--scene "alpha")
   (with-temp-buffer
     (insert "x\n" (claude-transcript-stage-embed "```stage job\n```" "job") "y\n")
     (claude-transcript-stage-note-buffer)
     (should (string-match-p "alpha" (buffer-string)))
     (neomoon-stage-patch "manager" "job" '(((path . "/t/text") (set . "beta"))))
     (neomoon-stage-render (neomoon-stage-scene "job"))
     (should-not (string-match-p "alpha" (buffer-string)))
     (neomoon-stage-close "cal" "job")
     (should (string-match-p "ended" (buffer-string)))
     (should (string-match-p "beta" (buffer-string)))
     (should (null (claude-transcript-stage--regions "job")))
     (should (string-match-p "^y" (buffer-string))))))

(ert-deftest claude-transcript-stage-missing-scene-shows-ended ()
  (claude-transcript-stage-test--with
   (should (string-match-p "scene gone ended" (claude-transcript-stage-embed "src" "gone")))
   (should-not (claude-transcript-stage-embed "src" "bad id!"))))
