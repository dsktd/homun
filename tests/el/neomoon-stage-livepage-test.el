;;; neomoon-stage-livepage-test.el --- ERT for the Live page -*- lexical-binding: t -*-

(require 'ert)
(require 'neomoon-app-stage-livepage)
(require 'neomoon-stage-livepage)
(require 'claude-phone)

(defmacro neomoon-stage-livepage-test--with (&rest body)
  `(let* ((neomoon-stage-dir (file-name-as-directory (make-temp-file "stage" t)))
          (neomoon-stage-scenes (make-hash-table :test #'equal))
          (neomoon-stage-bind--no-timer t) (neomoon-clock--clients nil))
     (cl-letf (((symbol-function 'neomoon-clock-dirty) #'ignore))
       (unwind-protect (progn ,@body)
         (dolist (b (buffer-list))
           (when (or (string-prefix-p "*stage " (buffer-name b))) (kill-buffer b)))
         (delete-directory neomoon-stage-dir t)))))

(ert-deftest neomoon-stage-livepage-lists-pinned-scenes-only ()
  (neomoon-stage-livepage-test--with
   (neomoon-stage-show "manager" "a" "Alpha" '((type . "text") (id . "t") (text . "x")) "pinned")
   (neomoon-stage-show "manager" "b" "Beta" '((type . "text") (id . "t") (text . "x")) "turn")
   (with-current-buffer (neomoon-stage-livepage)
     (should (string-match-p "Alpha" (buffer-string)))
     (should-not (string-match-p "Beta" (buffer-string)))
     (goto-char (point-min))
     (should (equal "a" (get-text-property (point) 'neomoon-live-scene))))))

(ert-deftest neomoon-stage-livepage-follows-show-and-close ()
  (neomoon-stage-livepage-test--with
   (neomoon-stage-livepage)
   (should (string-match-p "No pinned" (with-current-buffer neomoon-stage-livepage-buffer (buffer-string))))
   (neomoon-stage-show "manager" "a" "Alpha" '((type . "text") (id . "t") (text . "x")) "pinned")
   (should (string-match-p "Alpha" (with-current-buffer neomoon-stage-livepage-buffer (buffer-string))))
   (neomoon-stage-close "cal" "a")
   (should (string-match-p "No pinned" (with-current-buffer neomoon-stage-livepage-buffer (buffer-string))))))

(ert-deftest neomoon-stage-livepage-ret-opens-the-scene ()
  (neomoon-stage-livepage-test--with
   (neomoon-stage-show "manager" "a" "Alpha" '((type . "text") (id . "t") (text . "x")) "pinned")
   (let (shown)
     (cl-letf (((symbol-function 'neomoon-stage--tab-show) (lambda (b) (setq shown b))))
       (with-current-buffer (neomoon-stage-livepage)
         (goto-char (point-min))
         (call-interactively #'neomoon-stage-livepage-open)))
     (should (equal "*stage a*" (buffer-name shown))))))

(ert-deftest neomoon-stage-livepage-is-a-phone-view ()
  (neomoon-stage-livepage-test--with
   (neomoon-stage-show "manager" "a" "Alpha" '((type . "text") (id . "t") (text . "x")) "pinned")
   (with-current-buffer (claude-phone-show " *phone-live-test*" 'live nil)
     (should (string-match-p "Alpha" (buffer-string)))
     (kill-buffer))))

(ert-deftest neomoon-stage-livepage-is-a-stage-tool-tab ()
  (should (assq 'live (neomoon-stage-tool-specs)))
  (should (memq 'live neomoon-stage-tools)))
