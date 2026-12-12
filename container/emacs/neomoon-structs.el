;;; neomoon-structs.el --- Notice a cl-defstruct whose shape a reload changed -*- lexical-binding: t -*-

;; A live reload (desktop) or a delta update (phone) can add a slot to a `cl-defstruct' while
;; instances made before it live on: those keep the old shape and the new accessors index past
;; their end.  A loader calls `neomoon-struct-shapes' with the files it is about to load and
;; `neomoon-struct-report' with its result after; each struct whose slot count changed runs
;; `neomoon-struct-changed-functions' with its name, and one line is logged.

;;; Code:

(require 'cl-lib)

(defvar neomoon-struct-changed-functions nil
  "Hook called with the name of each struct whose slot count a load changed.
A handler rebuilds or redraws what holds long-lived instances of it.")

(defun neomoon-struct--count (name)
  "The slot count of struct NAME now, or nil when it is not defined."
  (and (cl-find-class name) (ignore-errors (length (cl-struct-slot-info name)))))

(defun neomoon-struct-shapes (files)
  "An alist (NAME . SLOTS) of the structs the .el FILES define, as they are now."
  (let (out)
    (dolist (file files)
      (when (file-readable-p file)
        (with-temp-buffer
          (insert-file-contents file)
          (while (re-search-forward "^(cl-defstruct (?\\([^ ()\n]+\\)" nil t)
            (let ((name (intern (match-string 1))))
              (unless (assq name out) (push (cons name (neomoon-struct--count name)) out)))))))
    out))

(defun neomoon-struct-report (before)
  "Run the hook for each struct of BEFORE (from `neomoon-struct-shapes') whose slot
count differs now; log one line each.  Return the names that changed."
  (let (changed)
    (pcase-dolist (`(,name . ,was) before)
      (let ((now (neomoon-struct--count name)))
        (when (and was now (/= was now))
          (push name changed)
          (message "Struct %s changed: %d slots, was %d" name now was)
          (run-hook-with-args 'neomoon-struct-changed-functions name))))
    (nreverse changed)))

(provide 'neomoon-structs)
;;; neomoon-structs.el ends here
