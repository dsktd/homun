;;; claude-transcript-blocks-test.el --- ERT for the message components -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -l tests/el/claude-transcript-blocks-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'claude-transcript)
(require 'widgetry-scene)
(require 'neomoon-stage-bind)

(defun claude-blocks-test--items (language code)
  "Items of the block LANGUAGE holding CODE."
  (let ((claude-transcript--widget-message "u1")
        (claude-transcript--widget-blocks 0))
    (when-let* ((src (claude-transcript-blocks-format "src" language code)))
      (plist-get (get-text-property 0 'claude-transcript-widget src) :items))))

(defun claude-blocks-test--text (language code)
  "The strings of the block LANGUAGE holding CODE, joined."
  (apply #'concat (seq-filter #'stringp (claude-blocks-test--items language code))))

(ert-deftest claude-blocks-status-marks ()
  (let ((text (claude-blocks-test--text
               "status" "(done \"Build\" \"12 s\") (run \"Tests\") (queued \"Ship\") (failed \"Lint\") (cal \"Approve\")")))
    (dolist (line '("✓ Build — 12 s" "▸ Tests" "· Ship" "✗ Lint" "🔺 Approve"))
      (should (string-match-p (regexp-quote line) text)))
    (should (eq 'widgetry-status-failed (get-text-property (string-search "✗" text) 'face text)))))

(ert-deftest claude-blocks-status-bad-state-is-nothing ()
  (should-not (claude-blocks-test--items "status" "(oops \"x\")")))

(ert-deftest claude-blocks-result-facts ()
  (let ((text (claude-blocks-test--text
               "result" "(result \"Landed\" (commit \"ab12\") (tests \"41 pass\") (live \"yes\"))")))
    (should (string-match-p "Landed\n +commit +ab12\n +tests +41 pass\n +live +yes" text)))
  (should-not (claude-blocks-test--items "result" "(result \"Only a headline\")")))

(ert-deftest claude-blocks-choice-pick-and-answer ()
  (let* ((code "(choice \"Which?\" (a \"A\") (b \"B\") :pick b :why \"cheaper\")")
         (items (claude-blocks-test--items "choice" code))
         (spec (seq-find #'consp items)))
    (should (equal (mapcar (lambda (b) (plist-get b :label)) (plist-get spec :buttons))
                   '("A" "◆ B")))
    (should (string-match-p "my pick: B — cheaper" (apply #'concat (seq-filter #'stringp items))))
    (should (equal (claude-transcript-blocks-answer "choice" (list (read code)) "a")
                   "```choice\n(choice \"Which?\" (a \"A\") (b \"B\") :chosen a :pick b :why \"cheaper\")\n```\n"))))

(ert-deftest claude-blocks-choice-chosen-is-done ()
  (let ((spec (seq-find #'consp (claude-blocks-test--items
                                 "choice" "(choice \"Q\" (a \"A\") (b \"B\") :chosen b)"))))
    (should (equal (mapcar (lambda (b) (plist-get b :done)) (plist-get spec :buttons))
                   '(nil t)))))

(ert-deftest claude-blocks-steps-copy-buttons ()
  (let* ((items (claude-blocks-test--items
                 "steps" "(steps (\"nu -c 'ls'\" \"lists files\") (\"nu up\"))"))
         (copies (seq-filter #'consp items)))
    (should (equal (mapcar (lambda (c) (plist-get c :text)) copies) '("nu -c 'ls'\nnu up")))
    (should (string-match-p " 1 nu -c 'ls'\n +→ lists files\n 2 nu up\n"
                            (substring-no-properties (apply #'concat (seq-filter #'stringp items)))))
    (with-temp-buffer
      (claude-transcript-blocks-copy (list 'widgetry-button :claude-spec (car copies)))
      (should (equal (car kill-ring) "nu -c 'ls'\nnu up")))))

(defun claude-blocks-test--has-box (val)
  (cond ((consp val) (or (eq (car val) :box) (cl-some #'claude-blocks-test--has-box val)))
        ((and val (symbolp val) (facep val))
         (not (memq (face-attribute val :box nil t) '(nil unspecified))))))

(ert-deftest claude-blocks-steps-rows-no-box-on-phone ()
  (let ((widgetry-touch-scale 1) (claude-transcript-phone t))
    (dolist (item (claude-blocks-test--items "steps" "(steps (\"nu -c 'ls'\" \"lists\") (\"nu up\"))"))
      (when (stringp item)
        (dotimes (i (length item))
          (should-not (claude-blocks-test--has-box (get-text-property i 'face item))))))))

(ert-deftest claude-blocks-compare-highlight-and-narrow ()
  (let ((code "(compare (\"Plan\" \"Cost\") (\"A\" \"low\") (\"B\" \"high\") :hl 2)"))
    (cl-letf (((symbol-function 'claude-transcript--row-width) (lambda () 80)))
      (let ((text (claude-blocks-test--text "compare" code)))
        (should (string-match-p "▸ B +high" text))
        (should (eq 'bold (car (get-text-property (string-search "B  " text) 'face text))))))
    (cl-letf (((symbol-function 'claude-transcript--row-width) (lambda () 10)))
      (should (string-match-p "▸ B\n +Cost: high" (claude-blocks-test--text "compare" code)))))
  (should-not (claude-blocks-test--items "compare" "(compare (\"only\") (\"x\"))")))

(ert-deftest claude-blocks-fmt-markdown-draws-them ()
  (let* ((claude-transcript--widget-message "u1")
         (claude-transcript--widget-blocks 0)
         (out (claude-transcript--fmt-markdown "x\n```status\n(done \"Hi\")\n```\ny\n")))
    (should (get-text-property (string-search "(done" out) 'claude-transcript-widget out))))

(ert-deftest claude-blocks-bare-forms-draw-like-wrapped ()
  (let ((same (lambda (language bare wrapped)
                (should (equal (substring-no-properties (claude-blocks-test--text language bare))
                               (substring-no-properties (claude-blocks-test--text language wrapped)))))))
    (funcall same "steps" "(\"a b\" \"ok\")" "(steps (\"a b\" \"ok\"))")
    (funcall same "steps" "(\"a\") (\"b\")" "(steps (\"a\") (\"b\"))")
    (funcall same "result" "(\"H\" (k \"v\"))" "(result \"H\" (k \"v\"))")
    (funcall same "choice" "(\"Q\" (a \"A\") :pick a :why \"w\")"
             "(choice \"Q\" (a \"A\") :pick a :why \"w\")")
    (funcall same "compare" "(\"P\" \"C\") (\"A\" \"1\") :hl 1"
             "(compare (\"P\" \"C\") (\"A\" \"1\") :hl 1)")))

(ert-deftest claude-blocks-bare-choice-answer-wraps ()
  (should (equal (claude-transcript-blocks-answer "choice" (list "Q" '(a "A")) "a")
                 "```choice\n(choice \"Q\" (a \"A\") :chosen a)\n```\n")))

(ert-deftest claude-blocks-take-a-paragraphs-spacing ()
  "A block adds no blank line before or after it."
  (let ((claude-transcript--widget-message "u1"))
    (dolist (code '("```steps\n(steps (\"a\" \"b\") (\"c\"))\n```" "```status\n(done \"Hi\")\n```"
                    "```result\n(result \"H\" (a \"b\"))\n```"))
      (let* ((claude-transcript--widget-blocks 0)
             (out (claude-transcript--fmt-markdown (concat "x\n" code "\ny\n")))
             (items (plist-get (get-text-property (string-search "(" out) 'claude-transcript-widget out) :items))
             (drawn (apply #'concat (seq-filter #'stringp items))))
        (should (string-prefix-p "x\n" out))
        (should-not (string-match-p "\\`\n" drawn))
        (should-not (string-suffix-p "\n\n" (substring-no-properties drawn)))
        (should (string-suffix-p "y\n" out))
        (should-not (string-match-p "\n\n" (substring-no-properties out)))))))

(ert-deftest claude-blocks-steps-wrap-and-spacing ()
  (cl-letf (((symbol-function 'claude-transcript--row-width) (lambda () 24)))
    (let ((text (claude-blocks-test--text
                 "steps" "(\"aaaa bbbb cccc dddd eeee ffff\") (\"x\")")))
      ;; wrapped at spaces within the room, the number only on the first line
      (should (string-match-p " 1 aaaa bbbb cccc\n   dddd eeee ffff\n 2 x\n" text)))))

(require 'neomoon-trains)
(require 'neomoon-app-trains)

(defun claude-blocks-test--trains (state)
  (format "{\"trains\":[{\"id\":\"Now\",\"name\":\"Today\",\"state\":\"open\",\"eta\":\"x\",\"items\":[
 {\"t\":\"A\",\"kind\":\"bug\",\"state\":\"landed\",\"must\":true},
 {\"t\":\"B\",\"kind\":\"bug\",\"state\":\"%s\",\"must\":true},
 {\"t\":\"C\",\"kind\":\"bug\",\"state\":\"queued\",\"must\":false},
 {\"t\":\"D\",\"kind\":\"bug\",\"state\":\"failed\",\"must\":false}]}]}" state))

(ert-deftest claude-blocks-live-trains-render-and-redraw ()
  (let* ((file (make-temp-file "trains" nil ".json"))
         (neomoon-trains-file file))
    (unwind-protect
        (progn
          (write-region (claude-blocks-test--trains "working") nil file nil 'quiet)
          (let ((text (claude-blocks-test--text "live" "(live trains \"Now\")")))
            (should (member "live" claude-transcript-blocks-languages))
            (should (string-match-p "Today.* 1/2" text))
            (dolist (l '("✓ A" "▸ B" "· C" "✗ D"))
              (should (string-match-p (regexp-quote l) text))))
          (with-temp-buffer
            (insert "before\n")
            (insert (car (claude-blocks-test--items "live" "(live trains \"Now\")")))
            (insert "after\n")
            (write-region (claude-blocks-test--trains "landed") nil file nil 'quiet)
            (claude-transcript-blocks-live-redraw)
            (should (string-match-p "Today.* 2/2" (buffer-string)))
            (should (string-match-p "● live · updated [0-9][0-9]:[0-9][0-9]" (buffer-string)))
            (should (memq 'widgetry-status-done
                          (ensure-list (get-text-property (string-search "●" (buffer-string))
                                                          'face (buffer-string)))))
            (let ((claude-transcript-phone t))
              (should (string-match-p "(live, updated [0-9:]+)"
                                      (claude-blocks-test--text "live" "(live trains \"Now\")"))))
            (should (string-match-p "✓ B" (buffer-string)))
            (should (string-prefix-p "before\n" (buffer-string)))
            (should (string-suffix-p "after\n" (buffer-string)))))
      (delete-file file))))

(ert-deftest claude-blocks-live-trains-unreadable-is-one-line ()
  (let ((neomoon-trains-file "/nonexistent/trains.json"))
    (should (equal (string-trim (claude-blocks-test--text "live" "(live trains \"Now\")"))
                   "live: trains Now (not available here)"))))

(ert-deftest claude-blocks-keys-caps-and-text ()
  (let* ((code "(keys \"SPC o\" (\"b\" \"board\") (\"i\" \"activity\")) (keys \"Other\" (\"q\" \"quit\"))")
         (text (claude-blocks-test--text "keys" code)))
    (should (member "keys" claude-transcript-blocks-languages))
    (should (string-match-p "SPC o\n +\\[b\\] +board\n +\\[i\\] +activity\n +Other\n +\\[q\\] +quit" text))
    (should-not (claude-blocks-test--items "keys" "(keys \"G\")"))
    (when (image-type-available-p 'svg)
      (should (consp (get-text-property (string-search "[b]" text) 'display text))))))

(ert-deftest claude-blocks-keys-cards-in-neomacs ()
  (let ((widgetry-scene-backend 'gpu) (made 0))
    (clrhash widgetry-scene--chips)
    (cl-letf (((symbol-function 'neomacs-surface-create) (lambda (&rest _) (cl-incf made))))
      (let* ((text (claude-blocks-test--text "keys" "(keys \"G\" (\"b\" \"board\") (\"q\" \"quit\"))"))
             (d (get-text-property (string-search "[b]" text) 'display text)))
        (should (equal " b " d))
        (should (plist-get (plist-get (get-text-property 0 'face d) :box) :corner-radius))
        (should (eq 'surface (car-safe (get-text-property (- (string-search "G\n" text) 2) 'display text))))
        (should (= made 1))))
    (clrhash widgetry-scene--chips)))

(ert-deftest claude-blocks-rows-draw-real-tool-rows ()
  (let ((text (claude-blocks-test--text
               "rows" "(rows (Bash :command \"git status\" :description \"Show status\" :result \"3 lines\") (Read :file_path \"x.el\" :offset 10 :limit 5 :result \"a\\nb\") (Grep :pattern \"foo\" :error t :result \"boom\"))")))
    (should (member "rows" claude-transcript-blocks-languages))
    (should (string-match-p "\\$ git status +# Show status" text))
    (should (string-match-p "x\\.el" text))
    (should (string-match-p "✓ 2 lines" text))
    (should (string-match-p "✗ error" text))))

(ert-deftest claude-blocks-rows-before-after ()
  (let ((text (claude-blocks-test--text
               "rows" "(rows (Read :file_path \"x.el\" :before (:offset 1) :after (:offset 10)))")))
    (should (string-match-p "before .*x\\.el" text))
    (should (string-match-p "after .*x\\.el" text))
    (should-not (claude-blocks-test--items "rows" "(rows)"))))

(defconst claude-blocks-test--layout
  "(layout (row (panel \"board\" 0.19) (col (panel \"transcript\" 0.49 :h 0.85) (panel \"compose\" :h 0.15)) (panel \"activity\" 0.32)))")

(ert-deftest claude-blocks-layout-sketch-and-svg ()
  (should (member "layout" claude-transcript-blocks-languages))
  (let* ((claude-transcript-phone t)
         (text (claude-blocks-test--text "layout" claude-blocks-test--layout))
         (lines (split-string text "\n" t)))
    (dolist (n '("board" "transcript" "compose" "activity"))
      (should (string-match-p (concat " " n " ") text)))
    ;; board left of transcript, activity right of it, compose under transcript
    (should (string-match-p "┌ board .*┬ transcript .*┬ activity " (car lines)))
    (should (< (string-search " transcript " text) (string-search " compose " text))))
  (should-not (claude-blocks-test--items "layout" "(layout (row))"))
  (when (image-type-available-p 'svg)
    (let* ((claude-transcript-phone nil)
           (text (claude-blocks-test--text "layout" claude-blocks-test--layout)))
      (should (consp (get-text-property 5 'display text))))))

(ert-deftest claude-blocks-layout-cards-in-neomacs ()
  (let ((widgetry-scene-backend 'gpu) (claude-transcript-phone nil))
    (clrhash widgetry-scene--chips)
    (cl-letf (((symbol-function 'neomacs-surface-create) (lambda (&rest _) 1))
              ((symbol-function 'claude-transcript--row-width) (lambda (&rest _) 80)))
      (let* ((text (claude-blocks-test--text "layout" claude-blocks-test--layout))
             (lines (split-string text "\n" t)))
        (should (= 14 (length lines)))
        ;; real text: each panel's name and width, no image
        (dolist (n '("board" "transcript" "compose" "activity" "19%" "32%"))
          (should (string-search n text)))
        (should-not (cl-loop for i below (length text) for d = (get-text-property i 'display text)
                             thereis (and d (not (eq 'surface (car-safe d))))))
        (should (plist-get (cadr (get-text-property (string-search "board" text) 'face text)) :box))))
    (clrhash widgetry-scene--chips)))

(ert-deftest claude-transcript-widget-id-nil-is-no-id ()
  "A missing id stays nil, never the string \"nil\"."
  (should-not (claude-transcript--widget-id nil))
  (should (equal "a-1" (claude-transcript--widget-id 'a-1)))
  (should-not (plist-get (claude-transcript--link-parse "homun:click/go" "Go") :link)))

(ert-deftest claude-blocks-scene-specs-and-refusals ()
  (let ((specs (seq-filter #'consp (claude-blocks-test--items
                                    "scene" "(scene (bar :label \"Build\" :value 0.5) (pulse :label \"a\"))"))))
    (should (equal (mapcar (lambda (s) (plist-get s :type)) specs) '(scene scene)))
    (should (equal (mapcar (lambda (s) (plist-get s :index)) specs) '(0 1)))
    (should (= 5 (plist-get (car specs) :label-width))))
  ;; bare nodes are a scene too
  (should (claude-blocks-test--items "scene" "(bar :value 1) (ring :value 0)"))
  ;; anything outside the catalog stays its source
  (dolist (code '("(scene (bar :shader \"fn mainImage() { loop {} }\"))"
                  "(scene (canvas))" "(scene (bar :value (eval x)))" "(scene)"))
    (should-not (claude-blocks-test--items "scene" code))))

(ert-deftest claude-blocks-scene-draws-text-and-follows-a-topic ()
  (with-temp-buffer
    (let* ((widgetry-scene-backend 'text)
           (widgetry-scene--bound (make-hash-table :test #'equal))
           (widgetry-scene--last (make-hash-table :test #'equal))
           (claude-transcript-phone nil)
           (neomoon-stage-publish-functions nil)
           (spec (seq-find #'consp (claude-blocks-test--items
                                    "scene" "(scene (bar :label \"Build\" :value 0.25 :width 4 :bind \"stage.t.p\"))"))))
      (claude-transcript--widget-make spec "u1" nil)
      (should (equal (buffer-string) "Build ▰▱▱▱  25%"))
      (should (memq #'widgetry-scene-publish neomoon-stage-publish-functions))
      (neomoon-stage-publish "stage.t.p" 0.75)
      (should (equal (buffer-string) "Build ▰▰▰▱  75%")))))
