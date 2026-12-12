;;; neomoon-app-rewind.el --- The rewind app: rewind a session to a message -*- lexical-binding: t -*-

;; claude-transcript-rewind.el.  Its entry also serves the raw source view (point `source-entry').

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'rewind :feature 'claude-transcript-rewind
                    :commands '(claude-transcript-rewind)
                    :hooks '((source-entry . claude-transcript-rewind--entry))
                    :data '((transcript-iface-keys . (("R" . claude-transcript-rewind)))
                            (menu-transcript-act . (("R" "rewind to here" claude-transcript-rewind)))))

(provide 'neomoon-app-rewind)
;;; neomoon-app-rewind.el ends here
