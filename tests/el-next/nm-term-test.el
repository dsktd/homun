;;; nm-term-test.el --- the host terminal's documents, view, API and button -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)
(require 'nm-term)
(require 'nm-test-util)

(defconst nm-term-test--waiting
  "{\"seq\":3,\"private\":false,\"pending\":{\"why\":\"free space\",\"text\":\"df -h\",\"state\":\"waiting\"},\"exit_code\":null}")
(defconst nm-term-test--idle
  "{\"seq\":7,\"private\":false,\"pending\":null,\"last_proposal\":\"ran\",\"exit_code\":2}")

(defmacro nm-term-test--with (&rest body)
  "Run BODY on a fresh replica with an empty mirror and a spool with requests/.
`term' writes a terminal's mirror, `requests' reads the spool's requests,
`view' is the visible text of the term view."
  (declare (indent 0))
  `(let* ((nm-root (make-temp-file "nm-term" t)) (nm-term-mirror (make-temp-file "nm-mirror" t))
          (nm-state--docs (make-hash-table :test #'equal)) (nm-state--dirty nil) (nm-state--subs nil)
          (nm-source--watches nil) (nm-view--live nil) (process-environment process-environment))
     (setenv "NEOMOON_TERM_SPOOL" nil)
     (make-directory (nm-service-file "host-term/requests") t)
     (cl-flet ((term (name state screen)
                 (let ((dir (expand-file-name name nm-term-mirror)))
                   (make-directory dir t)
                   (write-region state nil (expand-file-name "state.json" dir) nil 'silent)
                   (write-region screen nil (expand-file-name "screen.txt" dir) nil 'silent)))
               (requests ()
                 (mapcar #'nm-test-json (directory-files (nm-service-file "host-term/requests")
                                                         t "\\`term-.*\\.json\\'")))
               (view ()
                 (let ((buf (nm-view-open 'term "main")))
                   (unwind-protect (with-current-buffer buf (nm-view-render)
                                                        (nm-test-visible (buffer-string)))
                     (kill-buffer buf)))))
       (unwind-protect (progn ,@body)
         (nm-source-stop)
         (delete-directory nm-root t)
         (when (file-directory-p nm-term-mirror) (delete-directory nm-term-mirror t))))))

(ert-deftest nm-term-documents-follow-the-mirror ()
  (nm-term-test--with
    (nm-term-refresh)
    (should (eq (nm-get "host/term" 'shared) t))
    (should-not (nm-get "host/term" 'names))
    (term "main" nm-term-test--waiting "a\nb\nc\n")
    (nm-term-refresh)
    (should (equal (nm-get "host/term" 'names) '("main")))
    (should (equal (nm-get "host/term/main" 'pending 'text) "df -h"))
    (should (equal (nm-get "host/term/main" 'screen) "a\nb\nc"))
    (should (equal (nm-get "host/term/main" 'name) "main"))
    ;; the terminal closes: its document empties
    (delete-directory (expand-file-name "main" nm-term-mirror) t)
    (nm-term-refresh)
    (should-not (nm-get "host/term/main"))))

(ert-deftest nm-term-a-private-terminal-has-no-screen ()
  (nm-term-test--with
    (term "main" "{\"seq\":1,\"private\":true,\"pending\":null}" "secret\n")
    (nm-term-refresh)
    (should-not (nm-get "host/term/main" 'screen))
    (should (string-match-p "private: the mirror is paused" (view)))
    (should-not (string-match-p "secret" (view)))
    (should (string-match-p "private" (nm-api-call '("term" "read"))))))

(ert-deftest nm-term-view-is-read-only-and-says-where-ret-goes ()
  (nm-term-test--with
    (term "main" nm-term-test--waiting "$ ls\nfile\n")
    (nm-term-refresh)
    (let ((text (view)))
      (should (string-match-p "host terminal main  read only" text))
      (should (string-match-p "proposal (waiting): free space" text))
      (should (string-match-p "df -h" text))
      (should (string-match-p "Press RET in the host terminal" text))
      (should (string-match-p "\\$ ls\nfile" text)))
    (let ((buf (nm-view-open 'term "main")))
      (unwind-protect
          (with-current-buffer buf
            (should buffer-read-only)
            (should-not (eq (key-binding (kbd "RET")) #'nm-term-propose)))
        (kill-buffer buf)))))

(ert-deftest nm-term-says-when-the-mirror-is-not-shared ()
  (nm-term-test--with
    (delete-directory nm-term-mirror t)
    (nm-term-refresh)
    (should (string-match-p "host terminal not shared" (view)))
    (should (string-match-p "neom container restart" (view)))
    (let ((reply (nm-api-call '("term" "read"))))
      (should (string-prefix-p "err refused\n" reply))
      (should (string-match-p "host terminal not shared" reply)))
    ;; a proposal still goes out, and says it is blind
    (let ((reply (nm-api-call '("term" "propose" "text" "ls"))))
      (should (string-match-p "proposed blind" reply))
      (should (= 1 (length (requests)))))
    ;; the mount arrives later: a refresh finds it
    (make-directory nm-term-mirror)
    (term "main" nm-term-test--idle "$ \n")
    (should (string-prefix-p "ok\n" (nm-api-call '("term" "read"))))))

(ert-deftest nm-term-read-gives-exit-code-outcome-and-screen ()
  (nm-term-test--with
    (should (string-match-p "No host terminal is open" (nm-api-call '("term" "read"))))
    (term "main" nm-term-test--idle "one\ntwo\n$ false\n")
    (let ((reply (nm-api-call '("term" "read" "lines" "2"))))
      (should (string-match-p "terminal main  seq 7  exit 2  last proposal ran" reply))
      (should (string-match-p "no pending proposal" reply))
      (should (string-match-p "two\n\\$ false" reply))
      (should-not (string-match-p "one" reply)))
    (should (string-match-p "No host terminal named other"
                            (nm-api-call '("term" "read" "name" "other"))))))

(ert-deftest nm-term-propose-writes-one-request-within-the-hosts-limits ()
  (nm-term-test--with
    (term "main" nm-term-test--idle "$ \n")
    (let ((reply (nm-api-call (list "term" "propose" "text" " df -h " "why" (make-string 300 ?w)))))
      (should (string-prefix-p "ok\nproposed:" reply))
      (should (= 1 (length (requests))))
      (should (equal (alist-get 'text (car (requests))) "df -h"))
      (should (= 120 (length (alist-get 'why (car (requests)))))))
    (dolist (bad (list "a\nb" "  " (make-string 401 ?x)))
      (should (string-prefix-p "err refused\n" (nm-api-call (list "term" "propose" "text" bad)))))
    (should (string-match-p "too late"
                            (nm-api-call (list "term" "propose" "text" "ls" "asked"
                                               (number-to-string (- (floor (float-time)) 600))))))
    (should (= 1 (length (requests))))
    ;; one pending at a time
    (term "main" nm-term-test--waiting "$ \n")
    (should (string-match-p "already pending" (nm-api-call '("term" "propose" "text" "ls"))))
    (should (= 1 (length (requests))))))

(ert-deftest nm-term-propose-needs-a-spool-the-host-made ()
  (nm-term-test--with
    (delete-directory (nm-service-file "host-term") t)
    (delete-directory nm-term-mirror t)
    (should (string-match-p "No host terminal has run here"
                            (nm-api-call '("term" "propose" "text" "ls"))))
    (should-not (file-exists-p (nm-service-file "host-term")))))

(ert-deftest nm-term-run-on-host-button-under-one-line-shell-blocks ()
  (nm-term-test--with
    (nm-term--hook-fence)
    (should (string-match-p "neom doctor\n *Run on host"
                            (nm-test-visible (nm-md-render "```nu\nneom doctor\n```"))))
    (should (string-match-p "Run on host" (nm-test-visible (nm-md-render "```sh\nls -l\n```"))))
    (should-not (string-match-p "Run on host" (nm-test-visible (nm-md-render "```nu\ncd x\nls\n```"))))
    (should-not (string-match-p "Run on host" (nm-test-visible (nm-md-render "```elisp\n(+ 1 2)\n```"))))
    ;; pressing it proposes the line and runs nothing
    (term "main" nm-term-test--idle "$ \n")
    (let* ((drawn (nm-md-render "```nu\nneom doctor\n```"))
           (pos (string-match "Run on host" (substring-no-properties drawn))))
      (with-temp-buffer
        (insert drawn)
        (goto-char (+ (point-min) pos 1))
        (nm-widget-press))
      (should (equal (mapcar (lambda (r) (alist-get 'text r)) (requests)) '("neom doctor")))
      (should (equal (alist-get 'why (car (requests))) "Run on host button")))))
