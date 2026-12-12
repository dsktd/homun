;;; nm-doctor-test.el --- the checks become the scene doctor; the probe -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)
(require 'nm-doctor)
(require 'nm-test-util)

(defconst nm-doctor-test--answer
  (concat "{\"where\":\"editor\",\"checks\":["
          "{\"area\":\"Roles\",\"id\":\"manager.channel\",\"name\":\"manager\",\"status\":\"ok\",\"summary\":\"fine\",\"hint\":\"\"},"
          "{\"area\":\"Host\",\"id\":\"host.staged\",\"name\":\"staged image\",\"status\":\"warn\",\"summary\":\"waits\",\"hint\":\"recreate\"},"
          "{\"area\":\"Services\",\"id\":\"svc.proxy\",\"name\":\"proxy\",\"status\":\"fail\",\"summary\":\"down\",\"hint\":null}]}"))

(defmacro nm-doctor-test--with (&rest body)
  "Run BODY on a fresh replica; the checks are not run until `answer' is called.
`runs' collects (ARGV PROBE LIMIT) of each run; `answer' ends the run
with a code and an output; `text' is the scene as its view shows it,
below its title."
  (declare (indent 0))
  `(let* ((nm-root (make-temp-file "nm-doctor" t)) (nm-state--docs (make-hash-table :test #'equal))
          (nm-state--dirty nil) (nm-state--subs nil) (nm-view--live nil)
          (nm-stage--rates (make-hash-table :test #'equal))
          (nm-doctor--data nil) (nm-doctor--problem nil) (nm-doctor--running nil) (runs nil) (pending nil)
          (nm-doctor-runner (lambda (argv done limit)
                              (push (list argv (getenv "NEOMOON_DOCTOR_PROBE") limit) runs)
                              (setq pending done))))
     (cl-flet ((answer (code out) (funcall pending code out))
               (text () (string-remove-prefix "Doctor\n" (nm-stage-text (nm-stage-scene "doctor")))))
       (unwind-protect
           (cl-letf (((symbol-function 'nm-region-pin) #'ignore)
                     ((symbol-function 'nm-region-window) #'ignore))
             ,@body)
         (delete-directory nm-root t)))))

(ert-deftest nm-doctor-runs-the-checks-with-the-probe-and-draws-what-is-not-ok ()
  (nm-doctor-test--with
    (nm-doctor)
    (should (equal (text) "running the checks...\n"))
    (should (equal (alist-get 'lifetime (nm-stage-scene "doctor")) "system"))
    (pcase-let ((`((,argv ,probe ,limit)) runs))
      (should (equal argv '("neomoon-doctor" "json")))
      (should (= limit nm-doctor-timeout))
      (let ((facts (json-parse-string probe :object-type 'alist)))
        (should (= (alist-get 'pid facts) (emacs-pid)))
        (should (equal (alist-get 'tree facts) "emacs-next"))))
    ;; a second ask while one runs starts no second run
    (nm-doctor-refresh)
    (should (= 1 (length runs)))
    ;; the command exits 1 when a check fails: the answer still counts
    (answer 1 nm-doctor-test--answer)
    (should (equal (text)
                   (concat "1 ok · 1 warn · 1 fail · 0 unknown · seen from editor\n"
                           "●  Services proxy  down\n"
                           "●  Host staged image  waits\n"
                           "    recreate\n")))
    (should (equal (nm-api-call '("doctor get"))
                   (concat "ok\n1 ok · 1 warn · 1 fail · 0 unknown\n"
                           "fail svc.proxy: down\nwarn host.staged: waits -> recreate")))))

(ert-deftest nm-doctor-a-run-without-an-answer-says-so-and-keeps-the-last-one ()
  (nm-doctor-test--with
    (nm-doctor-refresh)
    (answer 0 nm-doctor-test--answer)
    (nm-doctor-refresh)
    (should (string-match-p "running again" (text)))
    (answer 'timeout "")
    (should (string-prefix-p "the checks did not run (timeout): " (text)))
    (should (alist-get 'checks nm-doctor--data))
    (nm-doctor-refresh)
    (answer 127 "neomoon-doctor: not found\nmore")
    (should (string-prefix-p "the checks did not run (127): neomoon-doctor: not found\n" (text)))))

(ert-deftest nm-doctor-a-remote-client-shows-the-served-document ()
  (nm-doctor-test--with
    (let ((nm-transport 'remote))
      (nm-state-load "doctor" '((info (state (where . "manager")))
                                (checks ("svc.proxy" (id . "svc.proxy") (area . "Services") (name . "proxy")
                                                     (status . "fail") (summary . "down"))
                                        ("a" (id . "a") (status . "ok")))))
      (nm-doctor-refresh)
      (should-not runs)
      (should (equal (text) (concat "1 ok · 0 warn · 1 fail · 0 unknown · seen from manager\n"
                                    "●  Services proxy  down\n"))))))

(ert-deftest nm-doctor-probe-is-an-api-entry ()
  (let ((facts (json-parse-string (substring (nm-api-call '("doctor probe")) 3) :object-type 'alist)))
    (should (integerp (alist-get 'uptime_s facts)))
    (should (vectorp (alist-get 'roles facts))))
  (should (assq 'nm-doctor nm-keys--rows)))

;;; nm-doctor-test.el ends here
