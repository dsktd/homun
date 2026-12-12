;;; neomoon-app-search.el --- The search app: search a transcript's whole file, and past sessions -*- lexical-binding: t -*-

;; claude-transcript-search.el (the open session, with ripgrep) and claude-transcript-past.el (every
;; past session).  Their keys and menu entries come through the transcript's key points.

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'search :feature 'claude-transcript-search :order -2
                    :commands '(claude-transcript-search)
                    :data '((transcript-keys . (("s" . claude-transcript-search)))
                            (transcript-evil-keys . (("gs" . claude-transcript-search)))
                            (transcript-leader-keys . (("s" . claude-transcript-search)))
                            (transcript-hints . ("gs search"))
                            (menu-transcript-view . (("s" "search" claude-transcript-search)))))

(neomoon-app-define 'past :feature 'claude-transcript-past :order -1
                    :commands '(claude-transcript-past)
                    :data '((transcript-evil-keys . (("g/" . claude-transcript-past)))
                            (transcript-hints . ("g/ past sessions"))
                            (menu-transcript-past . (("/" "search past sessions" claude-transcript-past)))))

(provide 'neomoon-app-search)
;;; neomoon-app-search.el ends here
