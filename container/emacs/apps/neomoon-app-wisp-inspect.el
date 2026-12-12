;;; neomoon-app-wisp-inspect.el --- The wisp inspector: hover a wisp to see why it does what it does -*- lexical-binding: t -*-

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'wisp-inspect :feature 'neomoon-wisp-inspect :eager t
                    :commands '(neomoon-wisp-inspect-all))

(provide 'neomoon-app-wisp-inspect)
;;; neomoon-app-wisp-inspect.el ends here
