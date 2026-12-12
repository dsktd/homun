;;; neomoon-view-point-test.el --- a redraw keeps point and window start on their rows  -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)
(require 'neomoon-view)
(require 'claude-board)

(defun neomoon-view-point-test--rows (ids)
  "Nodes for a table of rows IDS, one line each, tagged like the board's rows."
  (list (list 'table ids
              (lambda ()
                (dolist (id ids)
                  (insert (propertize (format "%s: some text here\n" id) 'neomoon-row-id id)))))))

(defun neomoon-view-point-test--draw (ids)
  (neomoon-view-draw (neomoon-view-point-test--rows ids) #'funcall))

(defun neomoon-view-point-test--row-at (pos)
  (get-text-property pos 'neomoon-row-id))

(defmacro neomoon-view-point-test--in-window (&rest body)
  `(save-window-excursion
     (with-temp-buffer
       (set-window-buffer (selected-window) (current-buffer))
       ,@body)))

(defun neomoon-view-point-test--goto (id col)
  (goto-char (point-min))
  (search-forward (format "%s:" id))
  (goto-char (+ (line-beginning-position) col))
  (set-window-point (selected-window) (point)))

(ert-deftest neomoon-view-point-survives-rows-inserted-above ()
  (neomoon-view-point-test--in-window
   (neomoon-view-point-test--draw '(a b c d e))
   (neomoon-view-point-test--goto 'c 7)
   (neomoon-view-point-test--draw '(n1 n2 n3 a b c d e))
   (should (eq 'c (neomoon-view-point-test--row-at (point))))
   (should (= 7 (- (point) (line-beginning-position))))
   (should (= (point) (window-point)))))

(ert-deftest neomoon-view-window-start-stays-on-its-row ()
  (neomoon-view-point-test--in-window
   (neomoon-view-point-test--draw '(a b c d e f g))
   (neomoon-view-point-test--goto 'd 3)
   (set-window-start (selected-window) (save-excursion (goto-char (point-min)) (search-forward "c:")
                                                       (line-beginning-position)))
   (neomoon-view-point-test--draw '(n1 n2 a b c d e f g))
   (should (eq 'c (neomoon-view-point-test--row-at (window-start))))
   (should (eq 'd (neomoon-view-point-test--row-at (point))))))

(ert-deftest neomoon-view-window-other-than-selected-keeps-its-place ()
  (neomoon-view-point-test--in-window
   (neomoon-view-point-test--draw '(a b c d e))
   (let ((other (split-window)))
     (set-window-buffer other (current-buffer))
     (set-window-point other (save-excursion (goto-char (point-min)) (search-forward "d:") (+ 2 (point))))
     (neomoon-view-point-test--draw '(n1 n2 a b c d e))
     (should (eq 'd (neomoon-view-point-test--row-at (window-point other)))))))

(ert-deftest neomoon-view-removed-row-moves-point-to-its-neighbour ()
  (neomoon-view-point-test--in-window
   (neomoon-view-point-test--draw '(a b c d e))
   (neomoon-view-point-test--goto 'c 4)
   (neomoon-view-point-test--draw '(a b d e))
   (should (eq 'd (neomoon-view-point-test--row-at (point))))
   (neomoon-view-point-test--goto 'e 2)
   (neomoon-view-point-test--draw '(a b d))
   (should (eq 'd (neomoon-view-point-test--row-at (window-point))))
   (should (> (point) (point-min)))))

(ert-deftest neomoon-view-changed-row-text-keeps-point-on-the-row ()
  (neomoon-view-point-test--in-window
   (neomoon-view-draw (list (list 'n 1 (lambda () (insert "top\n")))
                            (list 'm 1 (lambda () (insert "line one\nline two\nline three\n"))))
                      #'funcall)
   (goto-char (point-min)) (search-forward "two") (set-window-point (selected-window) (point))
   (neomoon-view-draw (list (list 'n 2 (lambda () (insert "top\nnew top\nmore\n")))
                            (list 'm 2 (lambda () (insert "line one\nline two\nline three\nfour\n"))))
                      #'funcall)
   (should (equal "line two" (buffer-substring (line-beginning-position) (line-end-position))))
   (should (= (point) (window-point)))))

(ert-deftest neomoon-view-update-of-a-work-node-keeps-point ()
  (neomoon-view-point-test--in-window
   (neomoon-view-draw (list (list 'a 1 '("alpha\n")) (list 'b 1 '("beta one\nbeta two\n")))
                      (lambda (d) (insert (apply #'concat d))))
   (goto-char (point-min)) (search-forward "two") (set-window-point (selected-window) (point))
   ;; a node is the row: point stays in it, at its line offset
   (neomoon-view-update (list 'b 2 '("beta one\nbeta two\nbeta three\n")))
   (should (looking-back "beta two" (line-beginning-position)))
   (neomoon-view-update (list 'a 2 '("alpha\nalpha 2\nalpha 3\n")))
   (should (looking-back "beta two" (line-beginning-position)))
   (should (= (point) (window-point)))))

(ert-deftest neomoon-view-board-refresh-keeps-point-on-its-row ()
  (let ((tasks (list (list :transcript "/t/a" :desc "a") (list :transcript "/t/b" :desc "b")
                     (list :transcript "/t/c" :desc "c"))))
    (cl-letf (((symbol-function 'claude-board--mains) #'ignore)
              ((symbol-function 'claude-board--tasks) (lambda () tasks))
              ((symbol-function 'claude-board--meters) #'ignore)
              ;; The board's rows are a tree now: the test's flat tasks stand for its rows
              ((symbol-function 'claude-board--tree) #'identity)
              ((symbol-function 'claude-board--table)
               (lambda (ts _)
                 (dolist (task ts)
                   (insert (propertize (format "%s some long text\n" (plist-get task :desc))
                                       'claude-board-task task)))))
              ((symbol-function 'claude-board--row) (lambda (task) (plist-get task :desc)))
              ((symbol-function 'claude-board--last-line) #'ignore)
              ((symbol-function 'claude-board--attention) (lambda (_) 'input))
              ((symbol-function 'claude-touch) #'ignore))
      (save-window-excursion
        (with-temp-buffer
          (claude-board-mode)
          (set-window-buffer (selected-window) (current-buffer))
          (claude-board--draw)
          (goto-char (point-min)) (search-forward "b some")
          (goto-char (+ (line-beginning-position) 7))
          (set-window-point (selected-window) (point))
          (setq tasks (cons (list :transcript "/t/n" :desc "n") tasks))
          (claude-board--draw)
          (should (equal "/t/b" (plist-get (get-text-property (point) 'claude-board-task) :transcript)))
          (should (= 7 (- (point) (line-beginning-position))))
          (should (= (point) (window-point))))))))

(ert-deftest neomoon-view-erase-and-insert-page-keeps-point-by-line-text ()
  "A page rebuilt by erase and insert (Updates, For you, agenda) keeps point by what the row says."
  (neomoon-view-point-test--in-window
   (let ((neomoon-view-id-function #'neomoon-view-line-text-id)
         (page (lambda (lines) (erase-buffer) (insert (mapconcat #'identity lines "\n") "\n"))))
     (funcall page '("alpha" "" "beta text" "gamma"))
     (goto-char (point-min)) (search-forward "beta t") (set-window-point (selected-window) (point))
     (neomoon-view-call-keeping-point (lambda () (funcall page '("new" "alpha" "" "beta text" "gamma"))))
     (should (looking-back "beta t" (line-beginning-position)))
     (should (= (point) (window-point)))
     (neomoon-view-call-keeping-point (lambda () (funcall page '("new" "alpha" "" "gamma"))))
     (should (equal "gamma" (buffer-substring (line-beginning-position) (line-end-position)))))))

(provide 'neomoon-view-point-test)
