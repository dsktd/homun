;;; neomoon-app-wisp-chat.el --- The wisp chat app: click a wisp to talk to its agent -*- lexical-binding: t -*-

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'wisp-chat :feature 'neomoon-wisp-chat :eager t
                    :commands '(neomoon-wisp-chat-open))

(provide 'neomoon-app-wisp-chat)
;;; neomoon-app-wisp-chat.el ends here
