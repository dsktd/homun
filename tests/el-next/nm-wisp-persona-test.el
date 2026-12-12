;;; nm-wisp-persona-test.el --- recipes, replies and the shape of a resting wisp -*- lexical-binding: t -*-

(require 'ert)
(require 'nm-wisp-persona)

(ert-deftest nm-wisp-persona-every-preset-is-valid ()
  (dolist (r nm-wisp-recipe-presets)
    (should (nm-wisp-recipe-check r))))

(ert-deftest nm-wisp-persona-recipe-check-refuses-the-odd ()
  (should-not (nm-wisp-recipe-check '(:name "x" :mood 5)))
  (should-not (nm-wisp-recipe-check '(:name "x" :mood 0 :spot nowhere)))
  (should-not (nm-wisp-recipe-check '(:name "x" :mood 0 :eval t)))
  (should (nm-wisp-recipe-check '(:name "x" :mood 1 :spot tl))))

(ert-deftest nm-wisp-persona-validate-reads-only-a-checked-object ()
  (let ((v (nm-wisp-persona-validate "```json\n{\"preset\":\"sleepy\",\"seconds\":60,\"reason\":\"night\"}\n```")))
    (should (equal "sleepy" (plist-get (nth 0 v) :name)))
    (should (equal '(60 "night") (cdr v))))
  (should (nm-wisp-persona-validate "{\"recipe\":{\"mood\":2,\"spot\":\"tr\"}}"))
  (should-not (nm-wisp-persona-validate "{\"preset\":\"nope\"}"))
  (should-not (nm-wisp-persona-validate "{\"preset\":\"calm\",\"seconds\":5}"))
  (should-not (nm-wisp-persona-validate "{\"preset\":\"calm\",\"x\":1}"))
  (should-not (nm-wisp-persona-validate "(delete-file \"x\")")))

(ert-deftest nm-wisp-persona-text-joins-the-deltas ()
  (should (equal "ab" (nm-wisp-persona--text
                       (concat "data: {\"type\":\"content_block_delta\",\"delta\":{\"text\":\"a\"}}\n"
                               "data: {\"type\":\"ping\"}\n"
                               "data: {\"type\":\"content_block_delta\",\"delta\":{\"text\":\"b\"}}\n")))))

(ert-deftest nm-wisp-persona-shapes-only-a-resting-wisp-until-it-lapses ()
  (let ((nm-wisp-persona--active nil) (nm-wisp-persona--history nil)
        (nm-sched--pending (make-hash-table :test #'equal)))
    (cl-letf (((symbol-function 'nm-wisp-refresh) #'ignore))
      (nm-wisp-persona-run "a" (nm-wisp-recipe-get "busy") 30 "t")
      (should (equal '(1 . (1 . 2)) (nm-wisp-persona--shape "a" 0 '(1 . 2))))
      (should-not (nm-wisp-persona--shape "a" 2 '(1 . 2)))
      (should-not (nm-wisp-persona--shape "b" 0 '(1 . 2)))
      (setf (cdr (cdr (assoc "a" nm-wisp-persona--active))) (- (float-time) 1))
      (should-not (nm-wisp-persona--shape "a" 0 '(1 . 2)))
      (nm-sched-cancel (list 'nm-wisp-persona "a")))))

(ert-deftest nm-wisp-persona-ask-needs-the-service-and-a-budget ()
  (let ((nm-wisp-persona--calls nil) (nm-wisp--wisps nil))
    (should-not (nm-wisp-persona-ask))
    (setq nm-wisp-persona--calls (make-list 6 (float-time)))
    (should-not (nm-wisp-persona--budget-ok))))

;;; nm-wisp-persona-test.el ends here
