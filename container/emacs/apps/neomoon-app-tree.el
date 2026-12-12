;;; neomoon-app-tree.el --- The tree app: the Tree page of the stage, the work tree of each run -*- lexical-binding: t -*-

;;; Code:

(require 'neomoon-apps)

(defun neomoon-app-tree-peek ()
  "The Tree page's buffer when it is open, without loading the app."
  (get-buffer "*stage tree*"))

(neomoon-app-define 'tree :feature 'neomoon-tree
                    :commands '(neomoon-tree-page)
                    :data '((stage-tools . ((tree "tree" neomoon-app-tree-peek neomoon-tree-page)))))

(provide 'neomoon-app-tree)
;;; neomoon-app-tree.el ends here
