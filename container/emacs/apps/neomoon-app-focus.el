;;; neomoon-app-focus.el --- The focus app: the transcript as a reading view -*- lexical-binding: t -*-

;; claude-transcript-focus.el.  The raw source view finds a message's uuid through it, the compose
;; routes see its file, the interface state folds its code blocks, and the layout's focus shape opens
;; it.  The library loads with the transcript (it binds r and gf there and registers an API entry).

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'focus :feature 'claude-transcript-focus
                    :commands '(claude-transcript-focus)
                    :hooks '((source-uuid . claude-transcript-focus--source-uuid)
                             (compose-file . claude-transcript-focus--compose-file)
                             (fold-at-point . claude-transcript-focus--fold-at-point)
                             (focus-open . claude-transcript-focus--open))
                    :data '((menu-transcript-focus . (("r" "focus view (reading)" claude-transcript-focus)))))

(when (neomoon-app-enabled-p 'focus)
  (with-eval-after-load 'claude-transcript (require 'claude-transcript-focus)))

(provide 'neomoon-app-focus)
;;; neomoon-app-focus.el ends here
