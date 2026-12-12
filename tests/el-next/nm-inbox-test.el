;;; nm-inbox-test.el --- the one list of what waits on the user -*- lexical-binding: t -*-

(require 'ert)
(require 'nm-inbox)
(require 'nm-source)
(require 'nm-test-util)

(defconst nm-inbox-test--root
  (expand-file-name "fixtures/board/root" (file-name-directory (or load-file-name buffer-file-name))))

(defmacro nm-inbox-test--with (&rest body)
  "Run BODY with the fixture reviews and questions, one permission, and the inbox open.
`ran' lists the command lines run, `said' the (ROLE TEXT) of the say ops."
  (declare (indent 0))
  `(let ((nm-root nm-inbox-test--root) (nm-state--docs (make-hash-table :test #'equal))
         (nm-state--dirty nil) (nm-state--subs nil) (nm-view--live nil) (nm-board-roles '("m"))
         (nm-inbox--busy (make-hash-table :test #'equal)) ran said (code 0))
     (cl-letf (((symbol-function 'get-buffer-window) (lambda (&rest _) t))
               ((symbol-function 'get-buffer-window-list) (lambda (&rest _) nil))
               ((symbol-function 'nm-op-say) (lambda (role text) (push (list role text) said)))
               (nm-inbox-runner (lambda (argv cb) (push argv ran) (funcall cb code ""))))
       (nm-source-read "reviews")
       (nm-source-read "questions")
       (nm-state-load "session/m" (nm-shim--decode
                                   "{\"permissions\":[{\"id\":\"p1\",\"tool\":\"Bash\",\"input\":{\"command\":\"ls\"},\"state\":\"asked\"}]}"))
       (nm-state-flush)
       (let ((buf (nm-view-open 'inbox)))
         (unwind-protect (with-current-buffer buf ,@body) (kill-buffer buf))))))

(defun nm-inbox-test--press (label)
  "Press the button LABEL of the buffer."
  (goto-char (point-min))
  (search-forward label)
  (backward-char 1)
  (nm-widget-press))

(ert-deftest nm-inbox-lists-permissions-then-questions-then-unfinished-reviews ()
  (nm-inbox-test--with
    (should (equal (mapcar #'car (nm-inbox-items))
                   '("perm/m/p1" "question/792132dc" "question/f309f1f8" "review/r1")))
    (should (= (nm-inbox-count) 4))
    (should (string-match-p "4 for you" (nm-inbox-pill)))
    (let ((text (nm-test-visible (buffer-string))))
      (should (string-match-p "Permission · Bash" text))
      (should (string-match-p "Question · coach" text))
      (should (string-match-p "Dev VM scaffold" text))
      (should-not (string-match-p "Retry loop" text)))))

(ert-deftest nm-inbox-an-empty-inbox-has-no-pill ()
  (let ((nm-state--docs (make-hash-table :test #'equal)) (nm-board-roles nil))
    (should (equal (nm-inbox-pill) ""))))

(ert-deftest nm-inbox-a-review-decision-is-recorded-then-told-to-the-manager ()
  (nm-inbox-test--with
    (nm-inbox-test--press "yes")
    (should (equal (car (last (car ran) 4)) "decide"))
    (should (equal (last (car ran) 3) '("r1" "open-vm" "yes")))
    (should (equal said '(("manager" "[decided r1/open-vm=yes]"))))))

(ert-deftest nm-inbox-a-failed-decision-tells-nobody-and-says-so ()
  (nm-inbox-test--with
    (let (warned)
      (setq code 1)
      (cl-letf (((symbol-function 'display-warning) (lambda (_ text &rest _) (push text warned))))
        (nm-inbox-test--press "no"))
      (should-not said)
      (should (string-match-p "failed" (car warned))))))

(ert-deftest nm-inbox-a-second-press-while-the-cli-runs-does-nothing ()
  (nm-inbox-test--with
    (let ((nm-inbox-runner (lambda (argv _cb) (push argv ran))))
      (nm-inbox-decide "r1" "open-vm" "yes")
      (nm-inbox-decide "r1" "open-vm" "yes")
      (should (= (length ran) 1)))))

(ert-deftest nm-inbox-answering-a-question-and-marking-a-review-run-the-owners-cli ()
  (nm-inbox-test--with
    (nm-inbox-test--press "Discuss")
    (should (equal (last (car ran) 4) '("answer" "f309f1f8" "--choice" "Discuss")))
    (nm-inbox-test--press "Mark read")
    (should (equal (last (car ran) 3) '("set" "r1" "read")))))

(ert-deftest nm-inbox-on-a-device-the-served-items-are-the-list-and-a-decision-is-only-said ()
  (let ((nm-transport 'remote))
    (nm-inbox-test--with
      (nm-state-load "inbox" (nm-shim--decode
                              (concat "{\"items\":{\"r9\":{\"id\":\"r9\",\"source\":\"review\",\"status\":\"unread\","
                                      "\"kind\":\"fix\",\"title\":\"Served entry\",\"summary\":\"s\",\"decisions\":"
                                      "[{\"id\":\"go\",\"question\":\"Ship?\",\"options\":[\"ship\",\"hold\"]}]},"
                                      "\"q1\":{\"id\":\"q1\",\"source\":\"permission\",\"tool\":\"Bash\",\"summary\":\"make\"}}}")))
      (nm-state-flush)
      (nm-view-render)
      (should (equal (mapcar #'car (nm-inbox-items))
                     '("perm/m/p1" "asked/q1" "question/792132dc" "question/f309f1f8" "review/r9")))
      (let ((text (nm-test-visible (buffer-string))))
        (should (string-match-p "Served entry" text))
        (should (string-match-p "waits in the session's terminal" text))
        (should-not (string-match-p "Mark read\\|Dev VM scaffold" text)))
      (nm-inbox-test--press " ship ")
      (should-not ran)
      (should (equal said '(("manager" "[decided r9/go=ship]"))))
      ;; the choice shows, and cannot be made twice
      (nm-view-render)
      (should (equal (nm-get "ui/decided") '(("r9/go" . "ship"))))
      (goto-char (point-min))
      (search-forward "hold")
      (should-not (nm-widget-at (1- (point)))))))

(provide 'nm-inbox-test)
;;; nm-inbox-test.el ends here
