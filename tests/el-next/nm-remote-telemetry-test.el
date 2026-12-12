;;; nm-remote-telemetry-test.el --- The device's signals go to the gateway -*- lexical-binding: t -*-

(require 'ert)
(require 'nm-remote-telemetry)
(defvar nm-boot-version)

(defmacro nm-remote-telemetry-test--with (&rest body)
  "Run BODY with a keyed link whose sends land in `sent', newest first."
  (declare (indent 0))
  `(let ((nm-remote-link-url "https://gw.example/") (nm-remote-link-key "k") sent)
     (cl-letf (((symbol-function 'nm-remote-link-act) (lambda (a) (push a sent))))
       ,@body)))

(defun nm-remote-telemetry-test--args (action)
  "The args of the telemetry ACTION."
  (should (equal (alist-get 'kind action) "telemetry"))
  (alist-get 'args action))

(ert-deftest nm-remote-telemetry-signal-is-one-entry ()
  (nm-remote-telemetry-test--with
    (nm-remote-telemetry--signal '(:kind slow-flush :source nm-view :message "120 ms" :id "s1"))
    (nm-remote-telemetry--signal '(:kind error :source nm-shim :message "boom" :id "s2"))
    (let ((hitch (nm-remote-telemetry-test--args (cadr sent)))
          (err (nm-remote-telemetry-test--args (car sent))))
      (should (equal (alist-get 'type hitch) "hitch"))
      (should (equal (alist-get 'sig hitch) "s1"))
      (should (equal (alist-get 'type err) "error"))
      (should (equal (alist-get 'text err) "nm-remote error at nm-shim: boom")))
    (should-not (equal (alist-get 'id (car sent)) (alist-get 'id (cadr sent))))))

(ert-deftest nm-remote-telemetry-drops-the-noise ()
  (nm-remote-telemetry-test--with
    (dolist (m '("command-execute: Quit" "previous-line: Beginning of buffer"
                 "forward-char: End of line" "Non-character input-event"))
      (nm-remote-telemetry--signal `(:kind error :source x :message ,m :id "n")))
    (should-not sent)))

(ert-deftest nm-remote-telemetry-nothing-without-a-key ()
  (nm-remote-telemetry-test--with
    (let ((nm-remote-link-key nil))
      (nm-remote-telemetry-started)
      (should-not sent))
    (nm-remote-telemetry-started)
    (let ((args (nm-remote-telemetry-test--args (cadr sent))))
      (should (equal (alist-get 'type args) "startup"))
      (should-not (assq 'sig args)))))

;; the laptop's snapshot stayed at the old client's: the new one never sent one
(ert-deftest nm-remote-telemetry-status-at-start-and-on-check ()
  (nm-remote-telemetry-test--with
    (let ((nm-boot-version "v1") (nm-remote-link-push-functions nil))
      (nm-remote-telemetry-started)
      (let ((status (nm-remote-telemetry-test--args (car sent))))
        (should (equal (alist-get 'type status) "status"))
        (should (equal (alist-get 'live (json-parse-string (alist-get 'text status) :object-type 'alist))
                       "v1")))
      (should (string-match-p "nm-remote v1 started"
                              (alist-get 'text (nm-remote-telemetry-test--args (cadr sent)))))
      (setq sent nil)
      (run-hook-with-args 'nm-remote-link-push-functions "bundle" "v2")
      (should-not sent)
      (run-hook-with-args 'nm-remote-link-push-functions "check" nil)
      (should (equal (alist-get 'type (nm-remote-telemetry-test--args (car sent))) "status")))))

;;; nm-remote-telemetry-test.el ends here
