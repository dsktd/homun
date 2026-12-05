;;; neomoon-app-haiku.el --- The haiku app: one fast Claude Haiku call through the haiku service -*- lexical-binding: t -*-

;; Describe and at-point are apps that ask through it; core's own ask (neomoon-ask.el) does not.

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'haiku :feature 'neomoon-haiku)

(provide 'neomoon-app-haiku)
;;; neomoon-app-haiku.el ends here
