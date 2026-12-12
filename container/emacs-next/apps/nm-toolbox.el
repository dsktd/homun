;;; nm-toolbox.el --- The tools menu's own entries: digest, report, services -*- lexical-binding: t -*-

;; The old tree's tools menu (`neomoon-tools') opened the newest daily digest,
;; the Mechanic's newest report and the service list.  Here they are three
;; rows of the tools group, so `nm-keys-tools' (SPC T) shows them.  The two
;; directories are sources ("digests", "reports": the file names, sorted), so
;; nothing here lists a directory (P1); opening the file is the user's
;; visit, as in `nm-livefix'.  The service list runs `claude-services list'
;; through `nm-proc'.

;;; Code:

(require 'nm-paths)
(require 'nm-proc)
(require 'nm-state)
(require 'nm-source)
(require 'nm-apps)

(defun nm-toolbox--digest-dir () "The daily digests." (nm-service-file "digest/"))
(defun nm-toolbox--report-dir () "The Mechanic's reports." (nm-service-file "mechanic/reports/"))

(defun nm-toolbox--digests (dir) "The digest names in DIR, oldest first."
  (directory-files dir nil "\\`[0-9-]+\\.md\\'"))
(defun nm-toolbox--reports (dir) "The report names in DIR, oldest first."
  (directory-files dir nil "\\.md\\'"))

(defun nm-toolbox--visit (doc dir what)
  "Visit the last file named in the document DOC, in DIR; else say no WHAT."
  (let ((name (car (last (nm-get doc)))))
    (if name (find-file-other-window (expand-file-name name (funcall dir)))
      (user-error "No %s" what))))

(defun nm-toolbox-digest ()
  "Open the newest daily digest."
  (interactive)
  (nm-toolbox--visit "digests" #'nm-toolbox--digest-dir "digest"))

(defun nm-toolbox-report ()
  "Open the Mechanic's newest report."
  (interactive)
  (nm-toolbox--visit "reports" #'nm-toolbox--report-dir "report"))

(defun nm-toolbox--show (code out)
  "Show OUT of `claude-services list', or why it failed by CODE."
  (with-current-buffer (get-buffer-create "*nm:services*")
    (let ((inhibit-read-only t))
      (erase-buffer)
      (insert (if (eql code 0) out (format "claude-services list: %s\n%s" code out))))
    (special-mode)
    (display-buffer (current-buffer))))

(defun nm-toolbox-services ()
  "List the container's services."
  (interactive)
  (nm-proc-run '("claude-services" "list") #'nm-toolbox--show))

(defvar nm-start-hook)
(defun nm-toolbox-start ()
  "Read and watch the two directories."
  (nm-source-watch "digests")
  (nm-source-watch "reports"))

(nm-app nm-toolbox
  :commands ((nm-toolbox-digest "g" "tools") (nm-toolbox-report "M" "tools")
             (nm-toolbox-services "e" "tools"))
  :sources (("digests" nm-toolbox--digest-dir nm-toolbox--digests)
            ("reports" nm-toolbox--report-dir nm-toolbox--reports))
  :points ((nm-start-hook . nm-toolbox-start)))

(provide 'nm-toolbox)
;;; nm-toolbox.el ends here
