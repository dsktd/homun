;;; claude-transcript-model-shape-test.el --- a model of an older struct shape  -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)
(require 'claude-transcript)
(require 'claude-transcript-model)

(ert-deftest claude-transcript-model-old-shape-recovers ()
  "A model made before a slot was added (a shorter record) is replaced, not an error."
  (let* ((fresh (claude-transcript-model-create))
         (old (apply #'record 'claude-transcript-model
                     (cl-loop repeat (- (length fresh) 2) collect nil))))
    (should (claude-transcript-model-stale-p old))
    (should-not (claude-transcript-model-stale-p fresh))
    (should (consp (claude-transcript-model-ingest old nil)))
    (should-not (claude-transcript-model-feed old nil 100))))

;;; claude-transcript-model-shape-test.el ends here
