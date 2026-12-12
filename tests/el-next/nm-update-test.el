;;; nm-update-test.el --- the update records become the lines of the view -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)
(require 'nm-update)
(require 'nm-test-util)

(defmacro nm-update-test--with (&rest body)
  "Run BODY on a fresh replica with an empty update directory.
`put' writes one of its files and reads the source again; `lines' is the
view's text as a list of lines."
  (declare (indent 0))
  `(let* ((nm-root (make-temp-file "nm-update" t)) (nm-state--docs (make-hash-table :test #'equal))
          (nm-state--dirty nil) (nm-state--subs nil) (nm-view--live nil) (nm-source--watches nil)
          (nm-update-zone t))
     (make-directory (nm-service-file "update") t)
     (cl-flet ((put (name text)
                 (write-region text nil (nm-service-file (concat "update/" name)) nil 'silent)
                 (nm-source-read "update"))
               (lines ()
                 (with-current-buffer (nm-view-open 'update)
                   (nm-view-render)
                   (split-string (nm-test-visible (buffer-string)) "\n"))))
       (unwind-protect (progn ,@body)
         (mapc (lambda (b) (when (buffer-live-p b) (kill-buffer b))) nm-view--live)
         (delete-directory nm-root t)))))

(ert-deftest nm-update-nothing-recorded-says-so ()
  (nm-update-test--with
    (nm-source-read "update")
    (should (equal (lines) '("No build is recorded" "No recreate is recorded"
                             "Recreate on the current image: on the host, neom container restart")))))

(ert-deftest nm-update-a-build-a-staged-image-and-the-roles ()
  (nm-update-test--with
    (put "stage-state" "building 1796277000 14/31\n")
    (should (equal (car (lines)) "Building the image · step 14/31 · since 12-03 05:50"))
    (put "stage-state" "building 1796277000 0/0\n")
    (should (equal (car (lines)) "Building the image · since 12-03 05:50"))
    (put "stage-state" "ready 1796277615 4deab9c9\n")
    (should (equal (car (lines)) "The image is built · 12-03 06:00"))
    (put "staged.json" "{\"image\":\"4deab9c9\",\"built\":1796277591,\"rev\":\"57b9e741ae7663957e8d\"}")
    (should (equal (car (lines))
                   "An image is staged · built 12-03 05:59 · rev 57b9e74 · the next recreate takes it"))
    (put "state" "done 1796167679\n")
    (put "images.json" "{\"manager\":{\"current\":{\"rev\":\"841959bdeba6\",\"time\":1796167693}},\"editor\":{\"current\":{}}}")
    (should (equal (seq-subseq (lines) 1 4)
                   '("Last recreated 12-01 23:27" "  manager    rev 841959b · since 12-01 23:28"
                     "  editor     rev – · since –")))))

(ert-deftest nm-update-a-failure-is-the-line-in-the-error-face ()
  (nm-update-test--with
    (put "stage-state" "failed 1796277615\n")
    (put "state" "failed 1796167679 mechanic rolled-back\n")
    (should (equal (seq-take (lines) 2)
                   '("The build failed 12-03 06:00: see update/stage.log"
                     "The last recreate failed 12-01 23:27 · mechanic went back to its previous image")))
    (with-current-buffer (nm-view-open 'update)
      (should (eq (get-text-property (point-min) 'face) 'nm-error))
      (should (eq (get-text-property (nm-view-pos "roll") 'face) 'nm-error)))
    (put "state" "failed 1796167679 manager unhealthy\n")
    (should (string-suffix-p "manager failed its health gate: see update/failed-manager.log" (nth 1 (lines))))))

(ert-deftest nm-update-is-an-app-with-its-source ()
  (should (assoc "update" nm-source--defs))
  (should (memq 'nm-update-start nm-start-hook))
  (should (assq 'nm-update nm-keys--rows)))

;;; nm-update-test.el ends here
