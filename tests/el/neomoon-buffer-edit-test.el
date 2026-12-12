;;; neomoon-buffer-edit-test.el --- ERT for buffer edit -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)
(require 'neomoon-buffer-edit)

(defmacro neomoon-buffer-edit-test--with (text &rest body)
  "Run BODY in a file-visiting buffer holding TEXT, wisp flight stubbed."
  (declare (indent 1))
  `(let* ((file (make-temp-file "be" nil ".txt" ,text))
          (buf (find-file-noselect file))
          (neomoon-wisp-edit--spots nil) (neomoon-wisp-edit--marks nil))
     (unwind-protect
         (cl-letf (((symbol-function 'neomoon-wisp-edit--fly) #'ignore))
           ,@body)
       (with-current-buffer buf (set-buffer-modified-p nil))
       (kill-buffer buf) (delete-file file))))

(defun neomoon-buffer-edit-test--err (fn)
  "The message of the API error FN signals."
  (cadr (cdr (should-error (funcall fn) :type 'neomoon-api-error))))

(ert-deftest neomoon-buffer-edit-replaces-unsaved-one-undo ()
  (neomoon-buffer-edit-test--with "alpha beta gamma\n"
    (with-current-buffer buf (buffer-enable-undo) (setq buffer-undo-list nil))
    (neomoon-buffer-edit-apply buf "beta" "BETA!" "ag1")
    (with-current-buffer buf
      (should (equal (buffer-string) "alpha BETA! gamma\n"))
      (should (buffer-modified-p))
      (should (equal (with-temp-buffer (insert-file-contents file) (buffer-string))
                     "alpha beta gamma\n"))
      (should (assoc "ag1" neomoon-wisp-edit--spots))
      (undo-boundary)
      (let ((last-command nil)) (undo))
      (should (equal (buffer-string) "alpha beta gamma\n")))))

(ert-deftest neomoon-buffer-edit-unique-and-missing ()
  (neomoon-buffer-edit-test--with "aa bb aa\n"
    (should (string-match-p "2 times" (neomoon-buffer-edit-test--err
                                       (lambda () (neomoon-buffer-edit-apply buf "aa" "x" nil)))))
    (should (string-match-p "not found" (neomoon-buffer-edit-test--err
                                         (lambda () (neomoon-buffer-edit-apply buf "zz" "x" nil)))))
    (should (equal (with-current-buffer buf (buffer-string)) "aa bb aa\n"))))

(ert-deftest neomoon-buffer-edit-not-visited ()
  (let ((f (make-temp-file "nv")))
    (unwind-protect
        (should (string-match-p "not open" (neomoon-buffer-edit-test--err
                                            (lambda () (neomoon-buffer-edit--target f nil)))))
      (delete-file f))))

(ert-deftest neomoon-buffer-edit-one-target ()
  (should-error (neomoon-buffer-edit--target nil nil) :type 'neomoon-api-error)
  (should-error (neomoon-buffer-edit--target "/x" "y") :type 'neomoon-api-error))

(ert-deftest neomoon-buffer-edit-refuses-when-user-point-inside ()
  (neomoon-buffer-edit-test--with "alpha beta gamma\n"
    (cl-letf (((symbol-function 'get-buffer-window-list) (lambda (&rest _) '(w)))
              ((symbol-function 'window-point) (lambda (_) 9)))
      (should (string-match-p "user is editing there"
                              (neomoon-buffer-edit-test--err
                               (lambda () (neomoon-buffer-edit-apply buf "beta" "x" nil))))))
    (should (equal (with-current-buffer buf (buffer-string)) "alpha beta gamma\n"))
    (cl-letf (((symbol-function 'get-buffer-window-list) (lambda (&rest _) '(w)))
              ((symbol-function 'window-point) (lambda (_) 1)))
      (neomoon-buffer-edit-apply buf "beta" "x" nil)
      (should (equal (with-current-buffer buf (buffer-string)) "alpha x gamma\n")))))

(defun neomoon-buffer-edit-test--mark (buf beg end)
  "Put a user-text overlay on BEG..END of BUF."
  (with-current-buffer buf
    (let ((ov (make-overlay beg end)))
      (overlay-put ov 'neomoon-doc-user t)
      ov)))

(ert-deftest neomoon-buffer-edit-clears-touched-user-text ()
  (neomoon-buffer-edit-test--with "alpha beta gamma\n"
    (let ((hit (neomoon-buffer-edit-test--mark buf 7 11))
          (keep (neomoon-buffer-edit-test--mark buf 12 17)))
      (neomoon-buffer-edit-apply buf "bet" "BET" nil)
      (should-not (overlay-buffer hit))
      (should (overlay-buffer keep)))))

(ert-deftest neomoon-buffer-edit-accept-clears-without-change ()
  (neomoon-buffer-edit-test--with "alpha beta gamma\n"
    (let ((hit (neomoon-buffer-edit-test--mark buf 7 11)))
      (neomoon-buffer-edit-apply buf "beta" "beta" nil t)
      (should-not (overlay-buffer hit))
      (should (equal (with-current-buffer buf (buffer-string))
                     "alpha beta gamma\n"))
      (should-not (buffer-modified-p buf)))
    (should (string-match-p
             "no user text"
             (neomoon-buffer-edit-test--err
              (lambda () (neomoon-buffer-edit-apply buf "alpha" "alpha" nil t)))))
    (should (neomoon-buffer-edit-test--err
             (lambda () (neomoon-buffer-edit-apply buf "alpha" "alpha" nil))))))

(ert-deftest neomoon-buffer-edit-registered ()
  (should (assoc "buffer edit" neomoon-api--entries)))

(provide 'neomoon-buffer-edit-test)
;;; neomoon-buffer-edit-test.el ends here
