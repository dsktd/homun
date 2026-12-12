;;; neomoon-app-tracker.el --- The tracker app: the tracker board and tracker.org -*- lexical-binding: t -*-

;;; Code:

(require 'neomoon-apps)
(require 'neomoon-paths)

(declare-function claude-browse-url "claude")

(defvar neomoon-tools-issues-url "http://127.0.0.1:8080/issues/"
  "The issues service's tracker board, as the host reaches it (the Manager's 8080
proxy relay).")
(defvar neomoon-tools-tracker-file (neomoon-root-file "context/tracker.org")
  "The tracker's Org file.")

(defun neomoon-tools-open-board ()
  "Open the tracker board of the issues service in the host browser."
  (interactive)
  (claude-browse-url neomoon-tools-issues-url))

(defun neomoon-tools-open-tracker ()
  "Open tracker.org."
  (interactive)
  (find-file neomoon-tools-tracker-file))

(autoload 'neomoon-tracker-page "neomoon-tracker-page" nil t)

(neomoon-app-define 'tracker :feature 'claude-tracker :eager t
                    :data '((tools-work . (("T" "tracker.org" neomoon-tools-open-tracker)
                                           ("l" "Tracker list" neomoon-tracker-page)
                                           ("t" "Tracker board" neomoon-tools-open-board)))))

(provide 'neomoon-app-tracker)
;;; neomoon-app-tracker.el ends here
