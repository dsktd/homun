;;; neomoon-dir.el --- Where Neomoon's Elisp sources are -*- lexical-binding: t -*-

;; Compiled files live in a cache directory (neomoon-elc.el), so a file cannot find its
;; siblings (widgetry/, ../homun-doctor, ...) from its own load directory.  This variable is
;; the one answer: neomoon.el loads this file from the source directory first, at startup.

;;; Code:

(require 'homun-obsolete)

(defvar neomoon-cockpit-dir
  (file-name-directory (or load-file-name buffer-file-name "/opt/homun/emacs/"))
  "The directory of Neomoon's Elisp sources (never the compiled cache).")

;; The first form any client sends is (homun-rpc), an alias of `neomoon-rpc', which neomoon-api.el
;; defines much later in the start-up: until it does, this stub answers in the API's own wire format
;; ("err KIND" and a message), so the CLI says Neomoon is still starting instead of a
;; void-function error.
(defun neomoon-rpc ()
  "Stand-in until neomoon-api.el replaces it: say Neomoon is still starting."
  "err starting\nNeomoon still starting, try again in a few seconds")

(provide 'neomoon-dir)
;;; neomoon-dir.el ends here
