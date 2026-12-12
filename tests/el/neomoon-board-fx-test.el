;;; neomoon-board-fx-test.el --- ERT for the shader glyphs of the board and the feed -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -l tests/el/neomoon-board-fx-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'neomoon-apps)
(neomoon-apps-load)
(require 'neomoon-board-fx)
(require 'neomoon-activity)
(require 'claude-board)

(defvar neomoon-neomacs-fx)

(defmacro neomoon-board-fx-test--gpu (&rest body)
  "Run BODY with neomacs-surface stubs; `created' and `destroyed' list the ids."
  `(let ((neomoon-neomacs-fx t) (neomoon-board-fx--surfaces nil) (created nil) (destroyed nil) (n 0)
         (timers nil))
     (cl-letf (((symbol-function 'neomoon-board-fx--gpu-p) (lambda () t))
               ((symbol-function 'neomacs-surface-create)
                (lambda (&rest args) (push args created) (cl-incf n)))
               ((symbol-function 'neomacs-surface-destroy) (lambda (id) (push id destroyed)))
               ((symbol-function 'neomoon-sched-after-idle)
                (lambda (_s fn &rest _) (push fn timers) nil)))
       ,@body)))

(ert-deftest neomoon-board-fx-text-without-gpu ()
  "No surface on GNU Emacs or with the switch off: nil, and no timer made."
  (let ((neomoon-neomacs-fx nil) (timer-list nil))
    (should-not (neomoon-board-fx-glyph 'pulse 'default))
    (should-not timer-list)))

(ert-deftest neomoon-board-fx-glyph-is-cached-and-retired ()
  (neomoon-board-fx-test--gpu
   (let ((a (neomoon-board-fx-glyph 'bar 'default))
         (b (neomoon-board-fx-glyph 'bar 'default)))
     (should (eq (car (get-text-property 0 'display a)) 'surface))
     (should (equal a b))
     (should (= (length created) 1))
     (should (plist-get (car created) :animate)))
   ;; Another colour retires the old surface through one one-shot timer
   (cl-letf (((symbol-function 'face-foreground) (lambda (&rest _) "#112233")))
     (neomoon-board-fx-glyph 'bar 'default))
   (should (= (length created) 2))
   (should (= (length timers) 1))
   (funcall (car timers))
   (should (equal destroyed '(1)))))

(ert-deftest neomoon-board-fx-running-mark-and-settled-mark ()
  "A running entry gets the bar; a finished one the plain text mark."
  (neomoon-board-fx-test--gpu
   (let ((run (car (neomoon-activity--mark '(:status "running" :ts 1.0) t)))
         (done (car (neomoon-activity--mark '(:status "done" :dur 1.0) t))))
     (should (get-text-property 0 'display run))
     (should (equal (substring-no-properties done) "✓"))
     (should-not (get-text-property 0 'display done))))
  (let ((neomoon-neomacs-fx nil))
    (should (string-match-p "[⠀-⣿]" (car (neomoon-activity--mark '(:status "running" :ts 1.0) t))))))

(ert-deftest neomoon-board-fx-board-dot-only-while-running ()
  (neomoon-board-fx-test--gpu
   (cl-letf (((symbol-function 'claude-board--background-status) (lambda (_) nil)))
     (let ((live (claude-board--status-cell '(:kind subagent :type "impl")))
           (job (claude-board--status-cell '(:kind job))))
       (ignore live)
       (should (string-prefix-p "◌" job))))
   (cl-letf (((symbol-function 'claude-board--live-p) (lambda (_) t))
             ((symbol-function 'claude-board--background-status) (lambda (_) nil)))
     (should (get-text-property 0 'display (claude-board--status-cell '(:kind subagent)))))
   (cl-letf (((symbol-function 'claude-board--live-p) (lambda (_) nil))
             ((symbol-function 'claude-board--background-status) (lambda (_) nil)))
     (should (get-text-property 0 'display (claude-board--status-cell '(:kind subagent)))))
   (let ((neomoon-neomacs-fx nil))
     (cl-letf (((symbol-function 'neomoon-board-fx--gpu-p) (lambda () nil))
               ((symbol-function 'claude-board--live-p) (lambda (_) nil))
               ((symbol-function 'claude-board--background-status) (lambda (_) nil)))
       (should (string-prefix-p "●" (claude-board--status-cell '(:kind subagent))))))))

(ert-deftest neomoon-board-fx-led-states ()
  "Each state is an LED: running breathes, the rest are still, queued is unlit; no GPU, no LED."
  (neomoon-board-fx-test--gpu
   (cl-letf (((symbol-function 'face-foreground)
              (lambda (face &rest _) (format "#%06x" (logand #xffffff (sxhash-equal face))))))
     (dolist (state '(running done failed waiting queued))
       (should (eq (car (get-text-property 0 'display (neomoon-board-fx-led state))) 'surface))))
   (should-not (neomoon-board-fx-led 'nonsense))
   (should (= (length created) 5))
   (let ((by-shader (mapcar (lambda (args) (cons (plist-get args :animate) (plist-get args :shader)))
                            (reverse created))))
     (should (car (nth 0 by-shader)))
     (should (string-search "sin(u.iTime" (cdr (nth 0 by-shader))))
     (dolist (i '(1 2 3 4)) (should-not (car (nth i by-shader))))
     (should (string-search "0.12" (cdr (nth 4 by-shader))))
     (should (string-search "smoothstep(0.17" (cdr (nth 1 by-shader)))))
   (should-not destroyed))
  (cl-letf (((symbol-function 'neomoon-board-fx--gpu-p) (lambda () nil)))
    (should-not (neomoon-board-fx-led 'running))))

(ert-deftest neomoon-board-fx-failed-shader-is-an-error-warning ()
  "A glyph whose surface cannot be made is nil (text) and warns once at :error."
  (neomoon-board-fx-test--gpu
   (let ((neomoon-board-fx--failed nil) warnings)
     (cl-letf (((symbol-function 'neomacs-surface-create) (lambda (&rest _) (error "Bad WGSL")))
               ((symbol-function 'display-warning) (lambda (_type _msg &optional level _buf) (push level warnings))))
       (should-not (neomoon-board-fx-glyph 'pulse 'default))
       (should-not (neomoon-board-fx-glyph 'pulse 'default))
       (should (equal warnings '(:error)))))))

(ert-deftest neomoon-board-fx-gutter-bars-are-still-and-keep-each-other ()
  "The gutter's bars do not animate, and a second colour retires none."
  (neomoon-board-fx-test--gpu
   (let ((a (neomoon-board-fx-gutter "#ff0000" t))
         (b (neomoon-board-fx-gutter "#00ff00" nil)))
     (should (eq (car (car a)) 'margin))
     (should (eq (car (cadr b)) 'surface))
     (should (null (plist-get (car created) :animate)))
     (should (null (plist-get (cadr created) :animate)))
     (should-not destroyed)
     (should (= (length neomoon-board-fx--surfaces) 2))
     (should (string-search "1.0" (plist-get (cadr created) :shader)))
     (should (string-search "0.4" (plist-get (car created) :shader))))))

(ert-deftest neomoon-board-fx-changed-shader-replaces-its-surface ()
  "A live reload that changes a shader replaces the cached surface, even of a many-colour kind."
  (neomoon-board-fx-test--gpu
   (neomoon-board-fx-led 'running)
   (cl-letf* ((orig (symbol-function 'neomoon-board-fx--shader))
              ((symbol-function 'neomoon-board-fx--shader)
               (lambda (kind) (concat (funcall orig kind) "\n// changed"))))
     (neomoon-board-fx-led 'running))
   (should (= (length created) 2))
   (should (= (length neomoon-board-fx--surfaces) 1))
   (should (= (length timers) 1))))

(ert-deftest neomoon-board-fx-row-pulse-is-a-region-effect-per-window ()
  (require 'neomoon-region-fx)          ; before the stubs, or loading it replaces them
  (let (added)
    (cl-letf (((symbol-function 'neomoon-region-fx-rect) (lambda (_w beg end) (list 0 beg 50 (- end beg -1))))
              ((symbol-function 'neomoon-region-fx-add) (lambda (&rest a) (push a added) t))
              ((symbol-function 'get-buffer-window-list) (lambda (&rest _) '(w1 w2))))
      (with-temp-buffer
        (should (neomoon-board-fx-row-pulse 10 20))
        (should (= (length added) 2))
        (should (eq (car (car added)) 'pulse))
        (should (equal (cadr (car added)) '(0 10 50 10)))))))

;;; neomoon-board-fx-test.el ends here
