;;; neomoon-stage-point-test.el --- ERT for pulses, anchors, chips and the patch log -*- lexical-binding: t -*-

(require 'ert)
(require 'neomoon-api)
(require 'neomoon-stage-point)

(defmacro neomoon-stage-point-test--with (&rest body)
  `(let* ((neomoon-stage-dir (file-name-as-directory (make-temp-file "stage" t)))
          (neomoon-stage-scenes (make-hash-table :test #'equal))
          (neomoon-api-log-file (make-temp-file "api-log")))
     (unwind-protect (progn ,@body)
       (neomoon-stage--unmark)
       (dolist (b (buffer-list))
         (when (string-match-p "\\`\\*stage " (buffer-name b)) (kill-buffer b)))
       (delete-directory neomoon-stage-dir t))))

(defconst neomoon-stage-point-test--root
  "{\"type\":\"col\",\"id\":\"root\",\"children\":[{\"type\":\"text\",\"id\":\"t\",\"text\":\"Roll\"}]}")

(defun neomoon-stage-point-test--show ()
  (neomoon-api-call (list "stage" "show" "id" "roll" "title" "Roll" "root" neomoon-stage-point-test--root)))

(defun neomoon-stage-point-test--set (text)
  (neomoon-api-call (list "stage" "patch" "id" "roll"
                        "ops" (format "[{\"path\":\"/t/text\",\"set\":\"%s\"}]" text))))

(ert-deftest neomoon-stage-point-focus-file-keeps-point ()
  (neomoon-stage-point-test--with
   (let ((file (make-temp-file "pulse")))
     (with-temp-file file (insert "a\nb\nc\nd\n"))
     (with-current-buffer (find-file-noselect file)
       (goto-char 3)
       (let ((win (selected-window)) (cur (current-buffer)))
         (should (equal (neomoon-api-call (list "stage" "focus" "target" (concat "file:" file ":2-3")))
                        "ok\n{\"ok\":true,\"shown\":true}"))
         (should (= (point) 3))
         (should (eq (selected-window) win))
         (should (eq (current-buffer) cur))
         (should (= (length neomoon-stage--marks) 1))
         (should (equal (buffer-substring (overlay-start (car neomoon-stage--marks))
                                          (overlay-end (car neomoon-stage--marks)))
                        "b\nc\n")))
       (kill-buffer)))))

(ert-deftest neomoon-stage-point-hover-sync ()
  (neomoon-stage-point-test--with
   (neomoon-stage-point-test--show)
   (with-temp-buffer
     (insert (neomoon-stage-anchors-in "see [the text](homun:stage/roll/t) here"))
     (let ((sb (get-buffer "*stage roll*")))
       (should (get-text-property 5 'neomoon-stage-anchor))
       (with-current-buffer sb
         (should (equal (get-text-property (point-min) 'neomoon-node) "roll/t")))
       ;; node side hovered: the prose is highlighted
       (neomoon-stage-hover nil sb (with-current-buffer sb (point-min)))
       (should (cl-some (lambda (o) (eq (overlay-buffer o) (current-buffer))) neomoon-stage--marks))
       (should (cl-some (lambda (o) (eq (overlay-buffer o) sb)) neomoon-stage--marks))
       ;; prose side hovered: the node is highlighted
       (neomoon-stage--unmark)
       (neomoon-stage-hover nil (current-buffer) 5)
       (should (cl-some (lambda (o) (eq (overlay-buffer o) sb)) neomoon-stage--marks))))))

(ert-deftest neomoon-stage-point-closed-chip ()
  (neomoon-stage-point-test--with
   (neomoon-stage-point-test--show)
   (neomoon-api-call (list "stage" "close" "id" "roll"))
   (let ((s (neomoon-stage-anchors-in "[done](homun:stage/roll)")))
     (should (eq (get-text-property 0 'neomoon-button-role s) 'chip))
     (with-temp-buffer
       (insert s) (goto-char 1)
       (save-window-excursion (neomoon-stage-anchor-activate))
       (should (get-buffer "*stage snapshot roll*"))
       (kill-buffer "*stage snapshot roll*")))))

(ert-deftest neomoon-stage-point-patch-log-scrub ()
  (neomoon-stage-point-test--with
   (neomoon-stage-point-test--show)
   (neomoon-stage-point-test--set "one")
   (neomoon-stage-point-test--set "two")
   (with-current-buffer (get-buffer "*stage roll*")
     (should (string-match-p "two" (buffer-string)))
     (neomoon-stage-scrub-back)
     (should (string-match-p "one" (buffer-string)))
     (neomoon-stage-scrub-back)
     (should (string-match-p "Roll" (buffer-string)))
     (neomoon-stage-scrub-forward) (neomoon-stage-scrub-forward)
     (should-not neomoon-stage--scrub)
     (should (string-match-p "two" (buffer-string))))))

(ert-deftest neomoon-stage-point-log-trim-keeps-base ()
  (neomoon-stage-point-test--with
   (neomoon-stage-point-test--show)
   (let ((neomoon-stage-max-log 3))
     (dotimes (i 5) (neomoon-stage-patch "manager" "roll" (neomoon-stage-parse (format "[{\"path\":\"/t/text\",\"set\":\"n%d\"}]" i))))
     (let ((s (neomoon-stage-scene "roll")))
       (should (= (length (neomoon-stage-scene-patches s)) 3))
       (should (alist-get 'root (car (neomoon-stage-scene-patches s))))
       (should (equal (alist-get 'text (car (neomoon-stage--find (neomoon-stage-root-at s 4) "t"))) "n2"))))))
