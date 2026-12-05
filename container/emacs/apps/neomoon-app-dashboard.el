;;; neomoon-app-dashboard.el --- The dashboard app: the home page of sessions, usage and schedules -*- lexical-binding: t -*-

;; Loaded with the daemon.  A new frame starts on the Manager's focus or, without one, this page
;; (`claude-dashboard-initial-buffer', `claude-frame-start' and the focus kind `dashboard' are in
;; claude-focus.el and reach it through the `dashboard-buffer' point).

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'dashboard :feature 'claude-dashboard :eager t
                    :commands '(claude-dashboard)
                    :hooks '((dashboard-buffer . claude-dashboard-buffer))
                    :data '((tools-now . (("d" "Dashboard" claude-dashboard)))))

(provide 'neomoon-app-dashboard)
;;; neomoon-app-dashboard.el ends here
