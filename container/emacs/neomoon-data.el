;;; neomoon-data.el --- Read JSON text and read or write Lisp data files the same way everywhere -*- lexical-binding: t -*-

;;; Code:

(require 'homun-obsolete)

(defun neomoon-data-json (string &optional type array)
  "Parse the JSON STRING; null and false become nil.
TYPE (default `alist') is the object type, ARRAY (default `array') the array
type."
  (json-parse-string string :object-type (or type 'alist) :array-type (or array 'array)
                     :null-object nil :false-object nil))

(defun neomoon-data-iso-time (string)
  "Epoch seconds (a float) of the ISO 8601 STRING, or nil when it is no time."
  (and (stringp string) (ignore-errors (float-time (date-to-time string)))))

(defun neomoon-data-write-atomic (file text &optional shared)
  "Write the string TEXT to FILE (UTF-8) via a temp file and a rename.
The mode is 600, or the user's default mode when SHARED.  Makes FILE's
directory; returns FILE."
  (make-directory (file-name-directory file) t)
  (let ((tmp (make-temp-file (concat file ".tmp")))
        (coding-system-for-write 'utf-8-unix))
    (write-region text nil tmp nil 'silent)
    (when shared (set-file-modes tmp (default-file-modes)))
    (rename-file tmp file t)
    file))

(defun neomoon-data-slurp (file)
  "The text of FILE, nil when it is missing or unreadable."
  (ignore-errors (with-temp-buffer (insert-file-contents file) (buffer-string))))

(defun neomoon-data-read-eld (file)
  "The Lisp object in FILE, nil when it is missing or does not read."
  (ignore-errors (with-temp-buffer (insert-file-contents file) (read (current-buffer)))))

(defun neomoon-data-write-eld (file object)
  "Write OBJECT to FILE as Lisp, making its directory."
  (make-directory (file-name-directory file) t)
  (with-temp-file file
    (let ((print-length nil) (print-level nil) (print-circle nil)) (prin1 object (current-buffer)))))

(defvar neomoon-data--id-count 0 "Ids made by this process.")
(defvar neomoon-data--id-salt nil "Three digits that tell this daemon from another on the same bus.")

(defun neomoon-data-id ()
  "A unique, all-digit id of 19 characters that sorts oldest first.
Ten digits of epoch seconds, a six-digit per-process counter and a three-digit
per-daemon salt (random, mixed with the pid), so it needs no sub-second clock
and two daemons on one bus cannot collide."
  (unless neomoon-data--id-salt
    (setq neomoon-data--id-salt (mod (+ (emacs-pid) (random 1000)) 1000)))
  (setq neomoon-data--id-count (mod (1+ neomoon-data--id-count) 1000000))
  (format "%s%06d%03d" (format-time-string "%s") neomoon-data--id-count neomoon-data--id-salt))

(provide 'neomoon-data)
;;; neomoon-data.el ends here
