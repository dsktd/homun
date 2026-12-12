;;; neomoon-term-test.el --- ERT for the host terminal's mirror views -*- lexical-binding: t -*-
;; bin/neom-ert tests/el/neomoon-term-test.el

(require 'ert)
(require 'neomoon-apps)
(neomoon-apps-load)
(require 'neomoon-term)

(defmacro neomoon-term-test--with-mirror (state screen &rest body)
  "Run BODY with a mirror holding terminal `main': STATE (state.json text), SCREEN."
  (declare (indent 2))
  `(let* ((neomoon-term-mirror-dir (make-temp-file "mirror" t))
          (dir (expand-file-name "main" neomoon-term-mirror-dir)))
     (unwind-protect
         (progn (make-directory dir)
                (with-temp-file (expand-file-name "state.json" dir) (insert ,state))
                (with-temp-file (expand-file-name "screen.txt" dir) (insert ,screen))
                ,@body)
       (delete-directory neomoon-term-mirror-dir t))))

(defconst neomoon-term-test--waiting
  "{\"seq\":3,\"private\":false,\"pending\":{\"why\":\"free space\",\"text\":\"df -h\",\"state\":\"waiting\"},\"exit_code\":null}")

(ert-deftest neomoon-term-item-reads-the-proposal ()
  (neomoon-term-test--with-mirror neomoon-term-test--waiting "a\nb\nc\n"
    (let ((it (car (neomoon-term-items))))
      (should (equal "main" (plist-get it :name)))
      (should (equal "df -h" (plist-get it :text)))
      (should (equal "waiting" (plist-get it :state)))
      (should (equal "a\nb\nc" (plist-get it :tail))))))

(ert-deftest neomoon-term-private-hides-the-screen ()
  (neomoon-term-test--with-mirror "{\"seq\":1,\"private\":true,\"pending\":null}" "secret\n"
    (let ((it (car (neomoon-term-items))))
      (should (plist-get it :private))
      (should (equal "" (plist-get it :tail)))
      (should (string-match-p "private" (neomoon-term--item-text it 80))))))

(ert-deftest neomoon-term-unmounted-mirror-is-empty ()
  (let ((neomoon-term-mirror-dir "/nonexistent/mirror"))
    (should-not (neomoon-term-items))
    (should-not (neomoon-term-glance-field))))

(ert-deftest neomoon-term-view-is-read-only-and-says-where-to-press-ret ()
  (neomoon-term-test--with-mirror neomoon-term-test--waiting "x\n"
    (let ((buf (get-buffer-create neomoon-term-buffer)))
      (unwind-protect
          (progn (with-current-buffer buf (neomoon-term-mode))
                 (neomoon-term-redraw)
                 (with-current-buffer buf
                   (should buffer-read-only)
                   (should (string-match-p "df -h" (buffer-string)))
                   (should (string-match-p "RET in the terminal" (buffer-string)))
                   (should-not (lookup-key neomoon-term-mode-map (kbd "RET")))))
        (kill-buffer buf)))))

(ert-deftest neomoon-term-glance-round-trips-through-json ()
  (neomoon-term-test--with-mirror neomoon-term-test--waiting "x\n"
    (let* ((json (json-serialize (neomoon-term-glance-field) :null-object :null :false-object :false))
           (glance (json-parse-string json :object-type 'plist :array-type 'array))
           (it (aref (plist-get glance :term) 0)))
      (should (equal "df -h" (plist-get it :text)))
      (should (equal :false (plist-get it :private)))
      (with-temp-buffer
        (setq claude-phone-term "main")
        (should (neomoon-term-phone-view 'term glance))
        (should (string-match-p "df -h" (buffer-string)))))))

;;; The API: term read, term propose

(require 'neomoon-api)

(defconst neomoon-term-test--idle
  "{\"seq\":7,\"private\":false,\"pending\":null,\"last_proposal\":\"ran\",\"exit_code\":2}")

(defmacro neomoon-term-test--with-spool (&rest body)
  "Run BODY with an empty spool that has requests/; `requests' lists them."
  (declare (indent 0))
  `(let ((neomoon-term-spool-dir (make-temp-file "spool" t)))
     (make-directory (expand-file-name "requests" neomoon-term-spool-dir))
     (cl-flet ((requests ()
                 (mapcar (lambda (f) (json-parse-string (with-temp-buffer (insert-file-contents f)
                                                                           (buffer-string))
                                                        :object-type 'alist))
                         (directory-files (expand-file-name "requests" neomoon-term-spool-dir)
                                          t "\\`term-.*\\.json\\'"))))
       (unwind-protect (progn ,@body) (delete-directory neomoon-term-spool-dir t)))))

(ert-deftest neomoon-term-read-gives-exit-code-outcome-and-screen ()
  (neomoon-term-test--with-mirror neomoon-term-test--idle "$ false\n$ \n"
    (let ((reply (neomoon-api-call '("term" "read" "lines" "5"))))
      (should (string-prefix-p "ok\n" reply))
      (should (string-match-p "terminal main  seq 7  exit 2  last proposal ran" reply))
      (should (string-match-p "no pending proposal" reply))
      (should (string-match-p "\\$ false" reply)))))

(ert-deftest neomoon-term-read-says-when-the-mirror-is-not-shared ()
  (let* ((neomoon-term-mirror-dir "/nonexistent/mirror")
         (reply (neomoon-api-call '("term" "read"))))
    (should (string-prefix-p "err failed\n" reply))
    (should (string-match-p "host terminal not shared" reply))
    (should (string-match-p "neom container restart" reply))))

(ert-deftest neomoon-term-read-says-when-no-terminal-is-open ()
  (let ((neomoon-term-mirror-dir (make-temp-file "mirror" t)))
    (unwind-protect
        (should (string-match-p "No host terminal is open"
                                (neomoon-api-call '("term" "read"))))
      (delete-directory neomoon-term-mirror-dir t))))

(ert-deftest neomoon-term-propose-writes-one-request-and-no-newline ()
  (neomoon-term-test--with-spool
    (neomoon-term-test--with-mirror neomoon-term-test--idle "$ \n"
      (let ((reply (neomoon-api-call (list "term" "propose" "text" " df -h "
                                           "why" (make-string 300 ?w)))))
        (should (string-prefix-p "ok\nproposed" reply))
        (let ((req (car (requests))))
          (should (= 1 (length (requests))))
          (should (equal "df -h" (alist-get 'text req)))
          (should (equal "" (alist-get 'term req)))
          (should (= 120 (length (alist-get 'why req)))))))))

(ert-deftest neomoon-term-propose-refuses-what-the-host-would ()
  (neomoon-term-test--with-spool
    (neomoon-term-test--with-mirror neomoon-term-test--idle "$ \n"
      (dolist (bad (list "a\nb" "  " (make-string 401 ?x)))
        (should (string-prefix-p "err failed\n"
                                 (neomoon-api-call (list "term" "propose" "text" bad)))))
      (should-not (requests)))
    ;; one pending at a time
    (neomoon-term-test--with-mirror neomoon-term-test--waiting "$ \n"
      (should (string-match-p "already pending"
                              (neomoon-api-call '("term" "propose" "text" "ls"))))
      (should-not (requests)))
    ;; the mirror is shared and no terminal is open
    (let ((neomoon-term-mirror-dir (make-temp-file "mirror" t)))
      (unwind-protect
          (should (string-match-p "No host terminal is open"
                                  (neomoon-api-call '("term" "propose" "text" "ls"))))
        (delete-directory neomoon-term-mirror-dir t))
      (should-not (requests)))))

(ert-deftest neomoon-term-propose-refuses-a-late-device-action ()
  (neomoon-term-test--with-spool
    (let ((neomoon-term-mirror-dir "/nonexistent/mirror")
          (now (floor (float-time))))
      (should (string-match-p "too late"
                              (neomoon-api-call (list "term" "propose" "text" "ls" "asked"
                                                      (number-to-string (- now 600))))))
      (should-not (requests))
      (should (string-prefix-p "ok\n"
                               (neomoon-api-call (list "term" "propose" "text" "ls" "asked"
                                                       (number-to-string now)))))
      (should (= 1 (length (requests)))))))

(ert-deftest neomoon-term-propose-blind-when-the-mirror-is-not-shared ()
  (neomoon-term-test--with-spool
    (let* ((neomoon-term-mirror-dir "/nonexistent/mirror")
           (reply (neomoon-api-call '("term" "propose" "text" "ls"))))
      (should (string-match-p "proposed blind" reply))
      (should (string-match-p "host terminal not shared" reply))
      (should (= 1 (length (requests)))))
    ;; no spool: no terminal ever ran, nothing is created
    (let ((neomoon-term-mirror-dir "/nonexistent/mirror")
          (neomoon-term-spool-dir "/nonexistent/spool"))
      (should (string-match-p "No host terminal has run"
                              (neomoon-api-call '("term" "propose" "text" "ls")))))))

(ert-deftest neomoon-term-app-hooks-the-phone ()
  (should (memq 'neomoon-term-phone-section (neomoon-apps-fns 'phone-work)))
  (should (memq 'neomoon-term-glance-field (neomoon-apps-fns 'glance-fields))))
