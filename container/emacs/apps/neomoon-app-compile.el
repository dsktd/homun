;;; neomoon-app-compile.el --- The compile app: compilation buffers for agents' builds, ert run and compile check -*- lexical-binding: t -*-

;; Its API entries (compile start, ert run, compile check, compile result) register when it loads,
;; so it starts with the daemon.

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'compile :feature 'neomoon-compile :eager t)

(provide 'neomoon-app-compile)
;;; neomoon-app-compile.el ends here
