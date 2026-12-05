;;; neomoon-app-compose-emoji.el --- The compose-emoji app: `:name' emoji in a compose box -*- lexical-binding: t -*-

;; claude-compose-emoji.el.  A compose buffer asks the point `compose-buffer-setup' once, when
;; it is set up (no emoji picker without the app).

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'compose-emoji :feature 'claude-compose-emoji
                    :hooks '((compose-buffer-setup . claude-compose-emoji-mode)))

(provide 'neomoon-app-compose-emoji)
;;; neomoon-app-compose-emoji.el ends here
