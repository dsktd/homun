;;; neomoon-stage-test.el --- ERT for neomoon-stage.el and neomoon-expr.el -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -l tests/el/neomoon-stage-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'json)
(require 'neomoon-stage)
(require 'widgetry-scene)

(defconst neomoon-stage-test--dir
  (expand-file-name "golden" (file-name-directory (or load-file-name buffer-file-name))))

(defconst neomoon-stage-test--scene
  "{\"type\":\"col\",\"id\":\"root\",\"children\":[
     {\"type\":\"text\",\"id\":\"t\",\"text\":\"Image build\"},
     {\"type\":\"row\",\"children\":[
        {\"type\":\"stepper\",\"id\":\"s\",\"steps\":[\"pull\",\"build\",\"roll manager\",\"roll others\"],
         \"current\":{\"bind\":\"state.update.phase\"}},
        {\"type\":\"col\",\"children\":[
           {\"type\":\"meter\",\"id\":\"m\",\"label\":\"build\",\"value\":{\"bind\":\"state.update.pct\"}},
           {\"type\":\"meter\",\"id\":\"e\",\"label\":\"expr\",\"value\":{\"expr\":[\"clamp\",[\"*\",\"t\",0.1],0,1]}},
           {\"type\":\"widget\",\"id\":\"w\",\"kind\":\"toggle\",\"label\":\"auto\",\"value\":true}]}]},
     {\"type\":\"md\",\"text\":\"**why**: the roll waits for the gate\"},
     {\"type\":\"table\",\"id\":\"tb\",\"header\":[\"role\",\"image\"],
      \"rows\":[[\"manager\",\"staged\"],[\"mechanic\",\"previous\"]]}]}")

(defun neomoon-stage-test--parse (s) (json-parse-string s :object-type 'alist :array-type 'list))

(defun neomoon-stage-test--golden (name)
  (with-temp-buffer
    (insert-file-contents (expand-file-name name neomoon-stage-test--dir))
    (string-trim-right (buffer-string))))

(ert-deftest neomoon-stage-text-matches-golden ()
  (let ((neomoon-stage-bindings (make-hash-table :test #'equal)))
    (puthash "state.update.phase" "build" neomoon-stage-bindings)
    (puthash "state.update.pct" 0.4 neomoon-stage-bindings)
    (let ((node (neomoon-stage-validate (neomoon-stage-test--parse neomoon-stage-test--scene))))
      (should (equal (neomoon-stage-text node '(("t" . 5)))
                     (neomoon-stage-test--golden "stage-build.txt"))))))

(ert-deftest neomoon-stage-text-unbound-golden ()
  (let ((neomoon-stage-bindings (make-hash-table :test #'equal)))
    (should (equal (neomoon-stage-text (neomoon-stage-test--parse neomoon-stage-test--scene) '(("t" . 20)))
                   (neomoon-stage-test--golden "stage-unbound.txt")))))

(defun neomoon-stage-test--field (json)
  (condition-case err (progn (neomoon-stage-validate (neomoon-stage-test--parse json)) nil)
    (neomoon-stage-invalid (cadr err))))

(ert-deftest neomoon-stage-invalid-names-field ()
  (should (equal (neomoon-stage-test--field "{\"type\":\"blob\"}") "/type"))
  (should (equal (neomoon-stage-test--field "{\"type\":\"col\",\"children\":[{\"type\":\"text\"}]}")
                 "/children/0/text"))
  (should (equal (neomoon-stage-test--field
                  "{\"type\":\"col\",\"children\":[{\"type\":\"text\",\"id\":\"a\",\"text\":\"x\"},{\"type\":\"meter\",\"id\":\"a\",\"value\":1}]}")
                 "/children/1/id"))
  (should (equal (neomoon-stage-test--field "{\"type\":\"meter\",\"value\":{\"expr\":[\"eval\",1]}}") "/value"))
  (should (equal (neomoon-stage-test--field "{\"type\":\"widget\",\"kind\":\"shell\"}") "/kind"))
  (should (equal (neomoon-stage-test--field "{\"type\":\"stepper\",\"steps\":[1]}") "/steps")))

(ert-deftest neomoon-stage-svg-renders ()
  (let ((svg (neomoon-stage-svg (neomoon-stage-test--parse neomoon-stage-test--scene) 400 '(("t" . 1)))))
    (should (eq (car svg) 'svg))
    (should (> (dom-attr svg 'height) 100))))

(ert-deftest neomoon-stage-steps-preset ()
  (let ((scene (neomoon-stage-validate
                (neomoon-stage-steps "Plan" '(("pull" "done") ("build" "now" "slow") ("ask" "you"))))))
    (should (equal (neomoon-stage-text scene) "Plan\n✓ pull\n▸ build\n    slow\n🔺 ask")))
  (should (equal (neomoon-stage-text (neomoon-stage-steps nil '(("a" "done") ("b" "failed")) t))
                 "✓ a  →  ✗ b"))
  (should (equal (neomoon-stage-test--field
                  "{\"type\":\"stepper\",\"steps\":[\"a\"],\"states\":[\"late\"]}")
                 "/states"))
  (should (equal (neomoon-stage-test--field "{\"type\":\"text\",\"text\":\"a\",\"face\":\"pink\"}")
                 "/face")))

(ert-deftest neomoon-stage-button-calls-its-action ()
  (let ((neomoon-stage-actions (make-hash-table :test #'equal)) (pressed nil))
    (puthash "go" (lambda () (setq pressed t)) neomoon-stage-actions)
    (funcall (neomoon-stage--press "go"))
    (should pressed)
    (with-temp-buffer
      (neomoon-stage-insert '((type . "row") (children ((type . "widget") (kind . "button") (id . "go")
                                                      (label . "Go")))) 400)
      (should (string-match-p "Go" (buffer-string))))))

(ert-deftest neomoon-expr-closed ()
  (should (= (neomoon-expr-eval '("lerp" 0 10 "x") '(("x" . 0.5))) 5.0))
  (should (= (neomoon-expr-eval '("ease" 1) nil) 1.0))
  (should (= (neomoon-expr-eval '("/" 1 0) nil) 0.0))
  (should-error (neomoon-expr-eval '("shell-command" "ls") nil))
  (should (neomoon-expr-check '("eval" 1)))
  (should (neomoon-expr-check (make-list 3000 1)))
  (should-not (neomoon-expr-check '("+" "t" ("sin" "i")))))

(ert-deftest neomoon-stage-event-command-carries-attributes ()
  (let ((neomoon-stage-event-program '("cal" "send")))
    (should (equal (neomoon-stage-event-command "s" "go" "click" "t")
                   '("cal" "send" "meta" "origin=stage" "scene=s" "node=go" "kind=click" "value=t")))))

(ert-deftest neomoon-stage-ask-answers-one-at-a-time ()
  (let* ((sent nil)
         (scene (neomoon-stage-ask '(("q1" "A?" "choice" ("x" "y")) ("q2" "B?" "many" ("p" "q"))
                                   ("q3" "C?" "text" nil)))))
    (should (= 6 (length (alist-get 'children scene))))
    (cl-letf (((symbol-function 'neomoon-stage-event)
               (lambda (scene node kind _v &optional text) (push (list scene node kind text) sent))))
      (funcall (gethash "ask:q1:2" neomoon-stage-actions))
      (should (= 1 (length sent)))
      (should (equal (cl-subseq (car sent) 1 3) '("q1" "answer")))
      (should (equal (alist-get 'choices (json-parse-string (nth 3 (car sent)) :object-type 'alist))
                     ["y"])))))

(ert-deftest neomoon-stage-ask-press-sends-one-event ()
  (let ((sent nil) (scene (neomoon-stage-ask '(("q1" "A?" "choice" ("x"))))))
    (should scene)
    (cl-letf (((symbol-function 'neomoon-stage-event) (lambda (&rest a) (push a sent))))
      (funcall (neomoon-stage--press "ask:q1:1"))
      (should (= 1 (length sent))))))

(ert-deftest neomoon-stage-diffview-colours-its-lines ()
  (let ((text (neomoon-stage-text '((type . "diffview") (diff . "f\n-old\n+new")))))
    (should (equal (substring-no-properties text) "f\n-old\n+new"))
    (should (eq (get-text-property 3 'face text) 'diff-removed))
    (should (eq (get-text-property 8 'face text) 'diff-added))
    (should-error (neomoon-stage-validate '((type . "diffview"))))))

(ert-deftest neomoon-stage-tall-svg-is-sliced-and-clicks-resolve ()
  "A tall SVG goes in as several one-line slices; every slice carries its node."
  (let* ((rows (cl-loop for i below 30
                        collect `((type . "text") (id . ,(format "r%d" i)) (text . ,(format "row %d" i)))))
         (node `((type . "box") (id . "tall") (children . ,rows))))
    (cl-letf (((symbol-function 'widgetry-graphic-p) (lambda () t))
              ((symbol-function 'neomoon-stage--text-only-p) (lambda (_) nil))
              ((symbol-function 'frame-char-height) (lambda (&rest _) 20))
              ((symbol-function 'neomoon-stage-svg) (lambda (&rest _) (svg-create 300 200)))
              ((symbol-function 'svg-image) (lambda (&rest _) (list 'image :type 'svg))))
      (with-temp-buffer
        (neomoon-stage-insert node 300 nil)
        (let (slices)
          (save-excursion
            (goto-char (point-min))
            (while (not (eobp))
              (when-let* ((d (get-text-property (point) 'display))) (push d slices))
              (forward-char)))
          (should (> (length slices) 5))
          (goto-char (- (point-max) 3))
          (should (equal (get-text-property (point) 'neomoon-stage-node) "tall")))))))

(ert-deftest neomoon-stage-no-tall-lines ()
  "No line of a rendered scene holds an unsliced image, a tall space or a line-height."
  (let ((node `((type . "box") (id . "tall")
                (children . ,(cl-loop for i below 12
                                      collect `((type . "text") (id . ,(format "r%d" i)) (text . "x")))))))
    (cl-letf (((symbol-function 'widgetry-graphic-p) (lambda () t))
              ((symbol-function 'neomoon-stage--text-only-p) (lambda (_) nil))
              ((symbol-function 'frame-char-height) (lambda (&rest _) 20))
              ((symbol-function 'neomoon-stage-svg) (lambda (&rest _) (svg-create 300 200)))
              ((symbol-function 'svg-image) (lambda (&rest _) (list 'image :type 'svg))))
      (with-temp-buffer
        (neomoon-stage-insert node 300 nil)
        (dotimes (i (buffer-size))
          (let ((d (get-text-property (1+ i) 'display)))
            (when (and (consp d) (symbolp (car d)))
              (should-not (eq (car d) 'image))
              (should-not (and (eq (car d) 'space) (plist-get (cdr d) :height))))
            (should-not (numberp (get-text-property (1+ i) 'line-height)))))))))

(ert-deftest neomoon-stage-validates-every-kit-scene ()
  "Every scene the kit can produce validates, and a session that loaded only
`neomoon-stage' (the phone's) knows the kit's node types."
  (require 'neomoon-stage-project)
  (require 'neomoon-app-stage-kit)
  (dolist (scene neomoon-stage-project-scenes)
    (let ((spec (neomoon-stage-project-spec (car scene))))
      (should (equal spec (neomoon-stage-validate spec)))))
  (with-temp-buffer
    (let ((status (call-process (expand-file-name invocation-name invocation-directory) nil t nil
                                "--batch" "-L" "container/emacs" "-L" "container/emacs/widgetry"
                                "-L" "container/emacs/apps" "-l" "neomoon-stage" "-l" "neomoon-app-stage-kit" "--eval"
                                "(neomoon-stage-validate '((type . \"col\") (children ((type . \"layout\") (rows . 7)))))")))
      (should (zerop status)))))

(ert-deftest neomoon-stage-test-stepper-gpu-chips ()
  "Where scenes are shader surfaces a stepper is text lines after chips, no SVG."
  (let ((widgetry-scene-backend 'gpu) chips)
    (cl-letf (((symbol-function 'widgetry-scene-chip-string)
               (lambda (colour &optional state _) (push (list colour state) chips) "* "))
              ((symbol-function 'neomoon-stage-svg) (lambda (&rest _) (error "SVG drawn"))))
      (with-temp-buffer
        (neomoon-stage-insert '((type . "stepper") (steps "a" "b" "c") (current . 1)
                                (notes "" "why" ""))
                              300)
        (should (equal (buffer-string) "* a\n* b\n    why\n* c\n"))))
    (should (equal (reverse chips) '((ok nil) (accent doing) (dim nil))))))

(ert-deftest neomoon-stage-test-graph-gpu-cards ()
  "Where scenes are shader surfaces a graph is a grid of cards, a layer a column."
  (let ((node '((type . "graph") (nodes ((id . "a") (state . "done")) ((id . "b")) ((id . "c")))
                (edges ("a" "b") ("a" "c")))))
    (should (equal (car (neomoon-stage-graph-boxes node nil 40))
                   '(("a" 0 0 18 4 ok "→ b, c") ("b" 20 0 18 4 dim nil) ("c" 20 4 18 4 dim nil))))
    (let ((widgetry-scene-backend 'gpu))
      (cl-letf (((symbol-function 'widgetry-scene-chip-string) (lambda (&rest _) ""))
                ((symbol-function 'frame-char-width) (lambda (&rest _) 10))
                ((symbol-function 'neomoon-stage-svg) (lambda (&rest _) (error "SVG drawn"))))
        (with-temp-buffer
          (neomoon-stage-insert node 400)
          (should (string-match-p " a .*\n.*→ b, c" (buffer-string)))
          (should (= 8 (count-lines (point-min) (point-max)))))))))

(ert-deftest neomoon-stage-test-timeline-gpu-surface ()
  "Where scenes are shader surfaces a timeline is an axis surface over its
events as text; a redraw that deletes the surface's text, or the buffer's
end, destroys it."
  (let ((node '((type . "timeline") (events ((at . 4) (label . "b")) ((at . 0) (label . "a")))))
        (widgetry-scene-backend 'gpu) (next 0) made destroyed)
    (should (equal (neomoon-stage-timeline-shares node nil) '((0.0 . "a") (1.0 . "b"))))
    (cl-letf (((symbol-function 'neomacs-surface-create)
               (lambda (&rest props) (push props made) (cl-incf next)))
              ((symbol-function 'neomacs-surface-destroy) (lambda (s) (push s destroyed)))
              ((symbol-function 'neomoon-stage-svg) (lambda (&rest _) (error "SVG drawn"))))
      ;; a buffer whose kill runs its hooks, unlike `with-temp-buffer'
      (with-current-buffer (generate-new-buffer " *stage-timeline-test*")
        (neomoon-stage-insert node 400)
        (should (eq 'surface (car-safe (get-text-property (point-min) 'display))))
        (should (string-match-p "0 ● a\n4 ● b\n\\'" (buffer-string)))
        (should (equal (seq-take (alist-get 'd0 (plist-get (car made) :uniforms)) 2) [0.0 1.0]))
        (erase-buffer)
        (neomoon-stage-insert node 400)
        (neomoon-stage-surfaces-sweep)
        (should (equal destroyed '(1)))
        (kill-buffer))
      (should (equal destroyed '(2 1))))))

(ert-deftest neomoon-stage-test-timeline-gpu-redraw-frees-old ()
  "A buffer redrawn with no sweep of its own (a snapshot) destroys the surface
of the deleted text when it inserts the new one."
  (let ((node '((type . "timeline") (events ((at . 0) (label . "a")))))
        (widgetry-scene-backend 'gpu) (next 0) destroyed)
    (cl-letf (((symbol-function 'neomacs-surface-create) (lambda (&rest _) (cl-incf next)))
              ((symbol-function 'neomacs-surface-destroy) (lambda (s) (push s destroyed)))
              ((symbol-function 'neomoon-stage-svg) (lambda (&rest _) (error "SVG drawn"))))
      (with-temp-buffer
        (neomoon-stage-insert node 400)
        (erase-buffer)
        (neomoon-stage-insert node 400)
        (should (equal destroyed '(1)))
        (should (= 1 (length neomoon-stage--surfaces)))))))

(ert-deftest neomoon-stage-test-row-gpu-children-in-turn ()
  "Where scenes are shader surfaces a row of GPU-drawn nodes is each in turn;
a row holding a shape stays one SVG."
  (let ((widgetry-scene-backend 'gpu) (svgs 0))
    (cl-letf (((symbol-function 'widgetry-scene-chip-string) (lambda (&rest _) ""))
              ((symbol-function 'neomoon-stage--insert-svg) (lambda (_) (cl-incf svgs)))
              ((symbol-function 'widgetry-graphic-p) #'always)
              ((symbol-function 'neomoon-stage-svg) #'ignore))
      (with-temp-buffer
        (neomoon-stage-insert '((type . "row") (children ((type . "stepper") (steps "a"))
                                                        ((type . "stepper") (steps "b"))))
                              300)
        (should (equal (buffer-string) "a\nb\n"))
        (neomoon-stage-insert '((type . "row") (children ((type . "stepper") (steps "a"))
                                                        ((type . "shape") (kind . "circle"))))
                              300)
        (should (= svgs 1))))))
